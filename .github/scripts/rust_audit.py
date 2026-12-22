#!/usr/bin/env python3
"""Check every committed Rust lock file against the RustSec advisory database.

Used by .github/workflows/rust-audit.yml (issue #353, docs/security.md T8).

- Lock files (`Cargo.lock`, and the `Cargo.lock.in` templates of `punk new`)
  are discovered with `git ls-files`, so a new one can't be forgotten.
- `cargo audit` skips path dependencies. Crates vendored under a `vendor/`
  directory are therefore also checked by their upstream crates.io name and
  version, through a synthetic lock file.
- Exceptions live in one committed TOML file. Each names an advisory, the
  reason, a review date and optionally the lock files it applies to. An
  expired exception fails the run.
- Vulnerabilities fail the run. Unsound and unmaintained warnings are listed
  in the report only.

Exit status: 0 clean, 1 findings or expired/invalid exceptions, 2 usage or
tool error.
"""

from __future__ import annotations

import argparse
import datetime as dt
import fnmatch
import json
import os
import subprocess
import sys
import tempfile
import tomllib
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
VENDORED = "(vendored crates, by upstream name)"
HERMIT_GITHUB = "(Hermit advisories on GitHub)"
# The vendored Hermit kernel is checked by name in RustSec like the other
# vendored crates. Its project may also publish advisories only on GitHub, so
# these are read too: the global advisory database for the two crates, and
# the repositories' own published advisories.
HERMIT_ADVISORY_URLS = (
    "https://api.github.com/advisories?ecosystem=rust&affects=hermit-kernel&per_page=100",
    "https://api.github.com/advisories?ecosystem=rust&affects=hermit&per_page=100",
    "https://api.github.com/repos/hermit-os/kernel/security-advisories?state=published&per_page=100",
    "https://api.github.com/repos/hermit-os/hermit-rs/security-advisories?state=published&per_page=100",
)
LOCK_PATTERNS = ("*Cargo.lock", "*Cargo.lock.in")


@dataclass
class Exception_:
    id: str
    reason: str
    review_by: dt.date
    lockfiles: list[str] = field(default_factory=list)
    used: bool = False

    def covers(self, advisory: str, lockfile: str) -> bool:
        if advisory != self.id:
            return False
        if not self.lockfiles:
            return True
        return any(fnmatch.fnmatchcase(lockfile, p) for p in self.lockfiles)


@dataclass
class Finding:
    lockfile: str
    id: str
    package: str
    version: str
    title: str
    patched: list[str]
    kind: str  # "vulnerability", or a warning kind such as "unsound"


def fail(message: str) -> None:
    print(f"rust_audit: {message}", file=sys.stderr)
    sys.exit(2)


def load_exceptions(path: Path) -> tuple[list[Exception_], list[str]]:
    if not path.exists():
        return [], []
    data = tomllib.loads(path.read_text())
    problems = []
    result = []
    for i, entry in enumerate(data.get("exception", [])):
        where = f"{path}: exception {i + 1}"
        id_ = entry.get("id")
        reason = entry.get("reason", "").strip()
        review_by = entry.get("review_by")
        lockfiles = entry.get("lockfiles", [])
        if not isinstance(id_, str) or not id_:
            problems.append(f"{where}: missing `id`")
            continue
        if not reason:
            problems.append(f"{where} ({id_}): missing `reason`")
        if not isinstance(review_by, dt.date) or isinstance(review_by, dt.datetime):
            problems.append(f"{where} ({id_}): `review_by` must be a TOML date (YYYY-MM-DD)")
            continue
        if not isinstance(lockfiles, list) or not all(isinstance(p, str) for p in lockfiles):
            problems.append(f"{where} ({id_}): `lockfiles` must be a list of paths or globs")
            continue
        unknown = set(entry) - {"id", "reason", "review_by", "lockfiles", "issue"}
        if unknown:
            problems.append(f"{where} ({id_}): unknown keys {sorted(unknown)}")
        result.append(Exception_(id_, reason, review_by, lockfiles))
    return result, problems


def git_files(root: Path, patterns: tuple[str, ...]) -> list[str]:
    out = subprocess.run(
        ["git", "-C", str(root), "ls-files", "--cached", "--others", "--exclude-standard", "--", *patterns],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return sorted({line for line in out.splitlines() if line})


def vendored_crates(root: Path) -> list[tuple[str, str, str]]:
    """(name, version, path) of each crate in a `vendor/` directory."""
    crates = []
    for manifest in git_files(root, ("*/vendor/*Cargo.toml",)):
        parts = Path(manifest).parts
        if "vendor" not in parts:
            continue
        try:
            package = tomllib.loads((root / manifest).read_text()).get("package", {})
        except tomllib.TOMLDecodeError as error:
            fail(f"{manifest}: {error}")
        name, version = package.get("name"), package.get("version")
        if isinstance(name, str) and isinstance(version, str):
            crates.append((name, version, manifest))
        elif package:
            # No version (an internal, unpublished crate such as the kernel's
            # hermit-builtins): RustSec can't know it by name.
            print(f"rust_audit: note: {manifest} has no version; not checked by name", file=sys.stderr)
    return crates


def synthetic_lock(crates: list[tuple[str, str, str]]) -> str:
    lines = ["version = 4", ""]
    for name, version, _ in sorted(set((n, v, "") for n, v, _ in crates)):
        lines += [
            "[[package]]",
            f'name = "{name}"',
            f'version = "{version}"',
            f'source = "{CRATES_IO}"',
            "",
        ]
    return "\n".join(lines)


def audit(cargo_audit: str, db: str, lock_text: str, label: str) -> list[Finding]:
    with tempfile.TemporaryDirectory() as tmp:
        lock = Path(tmp) / "Cargo.lock"
        lock.write_text(lock_text)
        run = subprocess.run(
            [cargo_audit, "audit", "--no-fetch", "--no-yanked", "--db", db, "--file", str(lock), "--json"],
            capture_output=True,
            text=True,
        )
    try:
        report = json.loads(run.stdout)
    except json.JSONDecodeError:
        fail(f"cargo audit failed on {label} (exit {run.returncode}):\n{run.stderr.strip()}")
    findings = []
    for v in report.get("vulnerabilities", {}).get("list", []):
        findings.append(finding(label, v, "vulnerability"))
    for kind, warnings in (report.get("warnings") or {}).items():
        for w in warnings:
            if w.get("advisory"):
                findings.append(finding(label, w, kind))
    return findings


def github_advisories(fixture: str | None) -> list[Finding]:
    """Published Hermit advisories from GitHub, as findings to be excepted."""
    if fixture:
        entries = json.loads(Path(fixture).read_text())
    else:
        entries = []
        headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
        if os.environ.get("GITHUB_TOKEN"):
            headers["Authorization"] = f"Bearer {os.environ['GITHUB_TOKEN']}"
        for url in HERMIT_ADVISORY_URLS:
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30) as response:
                    entries += json.load(response)
            except Exception as error:  # noqa: BLE001 - any failure means "not checked"
                fail(f"could not read Hermit advisories from {url}: {error}")
    seen = {}
    for entry in entries:
        id_ = entry.get("ghsa_id")
        if id_ and id_ not in seen:
            seen[id_] = Finding(
                lockfile=HERMIT_GITHUB,
                id=id_,
                package="hermit-os",
                version="(vendored hermit-rs)",
                title=entry.get("summary", ""),
                patched=[],
                kind="vulnerability",
            )
    return list(seen.values())


def finding(label: str, entry: dict, kind: str) -> Finding:
    advisory = entry["advisory"]
    versions = entry.get("versions") or {}
    return Finding(
        lockfile=label,
        id=advisory["id"],
        package=entry["package"]["name"],
        version=entry["package"]["version"],
        title=advisory.get("title", ""),
        patched=versions.get("patched", []),
        kind=kind,
    )


def markdown(lockfiles, vendored, failing, excepted, warnings, problems, today, hermit="") -> str:
    out = [f"## Rust dependency advisories ({today.isoformat()})", ""]
    out.append(
        f"Scanned {len(lockfiles)} lock files and {len(vendored)} vendored crates "
        "against the RustSec advisory database."
        + (f" Hermit's GitHub advisories: {hermit}." if hermit else "")
    )
    out.append("")
    if problems:
        out += ["### Exception file problems", ""] + [f"- {p}" for p in problems] + [""]
    if failing:
        out += ["### Vulnerabilities", "", "| Advisory | Crate | Lock file | Fixed in | Title |", "|---|---|---|---|---|"]
        out += [row(f) for f in failing] + [""]
    else:
        out += ["No vulnerabilities without an exception.", ""]
    if excepted:
        out += ["### Excepted (see `.github/rust-audit-exceptions.toml`)", "", "| Advisory | Crate | Lock file | Review by |", "|---|---|---|---|"]
        out += [f"| {f.id} | {f.package} {f.version} | `{f.lockfile}` | {e.review_by} |" for f, e in excepted] + [""]
    if warnings:
        out += ["### Warnings (not failing)", "", "| Kind | Advisory | Crate | Lock files |", "|---|---|---|---|"]
        grouped: dict[tuple, list[str]] = {}
        for w in warnings:
            grouped.setdefault((w.kind, w.id, w.package, w.version), []).append(w.lockfile)
        for (kind, id_, package, version), files in sorted(grouped.items()):
            shown = ", ".join(f"`{f}`" for f in sorted(set(files))[:3])
            more = len(set(files)) - 3
            out.append(f"| {kind} | {id_} | {package} {version} | {shown}{f' and {more} more' if more > 0 else ''} |")
        out.append("")
    return "\n".join(out)


def row(f: Finding) -> str:
    fixed = ", ".join(f"`{p}`" for p in f.patched) or "see advisory"
    title = f.title.replace("|", "\\|")
    url = f"https://github.com/advisories/{f.id}" if f.id.startswith("GHSA-") else f"https://rustsec.org/advisories/{f.id}"
    return f"| [{f.id}]({url}) | {f.package} {f.version} | `{f.lockfile}` | {fixed} | {title} |"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=".", help="repository to scan")
    parser.add_argument("--db", required=True, help="checkout of rustsec/advisory-db")
    parser.add_argument("--cargo-audit", default="cargo-audit", help="cargo-audit binary")
    parser.add_argument("--exceptions", help="exception file (default: <root>/.github/rust-audit-exceptions.toml)")
    parser.add_argument("--today", help="date for expiry checks (YYYY-MM-DD), for tests")
    parser.add_argument("--github-advisories", action="store_true", help="also read Hermit advisories from GitHub")
    parser.add_argument("--github-advisories-file", help="read those advisories from a JSON file instead, for tests")
    parser.add_argument("--report", help="write a Markdown report here")
    args = parser.parse_args()

    root = Path(args.root).resolve()
    today = dt.date.fromisoformat(args.today) if args.today else dt.datetime.now(dt.timezone.utc).date()
    exceptions_path = Path(args.exceptions) if args.exceptions else root / ".github/rust-audit-exceptions.toml"
    exceptions, problems = load_exceptions(exceptions_path)
    for e in exceptions:
        if e.review_by < today:
            problems.append(f"{e.id}: exception expired on {e.review_by}; review it, then move the date or remove it")

    lockfiles = git_files(root, LOCK_PATTERNS)
    if not lockfiles:
        fail(f"no Cargo.lock files found under {root}")
    vendored = vendored_crates(root)

    findings: list[Finding] = []
    for lockfile in lockfiles:
        findings += audit(args.cargo_audit, args.db, (root / lockfile).read_text(), lockfile)
    if vendored:
        findings += audit(args.cargo_audit, args.db, synthetic_lock(vendored), VENDORED)
    if args.github_advisories or args.github_advisories_file:
        findings += github_advisories(args.github_advisories_file)

    failing, excepted, warnings = [], [], []
    for f in findings:
        if f.kind != "vulnerability":
            warnings.append(f)
            continue
        match = next((e for e in exceptions if e.covers(f.id, f.lockfile)), None)
        if match:
            match.used = True
            excepted.append((f, match))
        else:
            failing.append(f)
    for e in exceptions:
        if not e.used:
            print(f"rust_audit: note: exception {e.id} matched nothing; consider removing it", file=sys.stderr)

    hermit = ""
    if args.github_advisories or args.github_advisories_file:
        count = sum(1 for f in findings if f.lockfile == HERMIT_GITHUB)
        hermit = f"{count} published" if count else "none published"
    report = markdown(lockfiles, vendored, failing, excepted, warnings, problems, today, hermit)
    print(report)
    if args.report:
        Path(args.report).write_text(report + "\n")
    sys.exit(1 if failing or problems else 0)


if __name__ == "__main__":
    main()
