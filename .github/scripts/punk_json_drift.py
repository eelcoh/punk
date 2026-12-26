#!/usr/bin/env python3
"""Check whether the published eelcoh/punk-json release matches packages/json/.

Compares the unpacked source files (`main.roc` and `*.punk`) inside the release
bundle named in `packages/json/published.txt` against `packages/json/`, and
verifies that `published.txt` matches `packages/json/punk.toml` and the latest
non-draft, non-prerelease release of `eelcoh/punk-json`.

Comparing unpacked source bytes avoids false positives when a Roc sync changes
zstd compression level or tar framing without changing the json package itself.

Exit codes:
  0  In sync
  1  Drift detected (version mismatch, newer release, or file differences)
  2  Check could not run (invalid input, network error, unpack error)
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

URL_RE = re.compile(
    r"^https://github\.com/([^/]+/[^/]+)/releases/download/"
    r"v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))/"
    r"([1-9A-HJ-NP-Za-km-z]{40,50}\.tar\.zst)$"
)
VERSION_RE = re.compile(r'^version\s*=\s*"([^"]+)"\s*$', re.MULTILINE)


def write_report(path: str | None, text: str) -> None:
    if path:
        Path(path).write_text(text, encoding="utf-8")
    print(text, end="")


def github_get(url: str, accept: str | None = None) -> bytes:
    headers = {"User-Agent": "punk-json-drift"}
    if accept:
        headers["Accept"] = accept
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read()


def collect_sources(root: Path) -> dict[str, bytes]:
    files: dict[str, bytes] = {}
    for entry in sorted(root.rglob("*")):
        if not entry.is_file():
            continue
        if entry.name == "main.roc" or entry.suffix == ".punk":
            rel = entry.relative_to(root).as_posix()
            files[rel] = entry.read_bytes()
    return files


def unpack_bundle(bundle_path: Path, dest: Path) -> None:
    zstd = subprocess.run(
        ["zstd", "-dc", str(bundle_path)],
        capture_output=True,
        check=False,
    )
    if zstd.returncode != 0:
        err = zstd.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"zstd failed: {err}")
    tar = subprocess.run(
        ["tar", "-xf", "-", "-C", str(dest)],
        input=zstd.stdout,
        capture_output=True,
        check=False,
    )
    if tar.returncode != 0:
        err = tar.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"tar failed: {err}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--published", default="packages/json/published.txt")
    parser.add_argument("--source", default="packages/json")
    parser.add_argument("--repo", default="eelcoh/punk-json")
    parser.add_argument("--report", default=None)
    parser.add_argument("--bundle", default=None, help="Local .tar.zst bundle (offline test)")
    args = parser.parse_args()

    published_path = Path(args.published)
    source_dir = Path(args.source)
    toml_path = source_dir / "punk.toml"

    try:
        published_url = published_path.read_text(encoding="utf-8").strip()
        toml_text = toml_path.read_text(encoding="utf-8")
    except OSError as exc:
        write_report(args.report, f"## punk-json drift check\n\nCould not read input files: {exc}\n")
        return 2

    match = URL_RE.match(published_url)
    if not match or match.group(1) != args.repo:
        write_report(
            args.report,
            f"## punk-json drift check\n\n"
            f"`{published_path}` is not a valid `{args.repo}` bundle URL: `{published_url}`\n",
        )
        return 1

    pub_version = match.group(2)
    pub_tag = f"v{pub_version}"
    pub_bundle = match.group(3)

    ver_match = VERSION_RE.search(toml_text)
    if not ver_match:
        write_report(args.report, f"## punk-json drift check\n\nNo `version` found in `{toml_path}`.\n")
        return 2
    toml_version = ver_match.group(1)

    issues: list[str] = []
    if pub_version != toml_version:
        issues.append(
            f"- Version mismatch: `{published_path}` names `{pub_tag}`, "
            f"but `{toml_path}` has `version = \"{toml_version}\"`."
        )

    with tempfile.TemporaryDirectory(prefix="punk-json-drift-") as tmp:
        tmp_path = Path(tmp)
        bundle_path: Path
        if args.bundle:
            bundle_path = Path(args.bundle)
            if not bundle_path.is_file():
                write_report(args.report, f"## punk-json drift check\n\nBundle not found: `{bundle_path}`\n")
                return 2
        else:
            try:
                latest_raw = github_get(
                    f"https://api.github.com/repos/{args.repo}/releases/latest",
                    accept="application/vnd.github+json",
                )
                latest = json.loads(latest_raw.decode("utf-8"))
                latest_tag = latest.get("tag_name")
                if latest_tag and latest_tag != pub_tag:
                    issues.append(
                        f"- `{published_path}` pins `{pub_tag}`, "
                        f"but the latest release of `{args.repo}` is `{latest_tag}`."
                    )
            except (urllib.error.URLError, json.JSONDecodeError, OSError) as exc:
                write_report(
                    args.report,
                    f"## punk-json drift check\n\nCould not query latest release of `{args.repo}`: {exc}\n",
                )
                return 2

            bundle_path = tmp_path / pub_bundle
            try:
                bundle_path.write_bytes(github_get(published_url))
            except (urllib.error.URLError, OSError) as exc:
                write_report(
                    args.report,
                    f"## punk-json drift check\n\nCould not download `{published_url}`: {exc}\n",
                )
                return 2

        unpack_dir = tmp_path / "unpacked"
        unpack_dir.mkdir()
        try:
            unpack_bundle(bundle_path, unpack_dir)
        except (RuntimeError, OSError) as exc:
            write_report(
                args.report,
                f"## punk-json drift check\n\nCould not unpack `{pub_bundle}`: {exc}\n",
            )
            return 2

        local_files = collect_sources(source_dir)
        bundle_files = collect_sources(unpack_dir)

        only_local = sorted(set(local_files) - set(bundle_files))
        only_bundle = sorted(set(bundle_files) - set(local_files))
        changed = sorted(
            name for name in (set(local_files) & set(bundle_files)) if local_files[name] != bundle_files[name]
        )

        if only_local:
            issues.append("- Added in `packages/json/` (missing from published bundle): " + ", ".join(f"`{f}`" for f in only_local))
        if only_bundle:
            issues.append("- Removed from `packages/json/` (still in published bundle): " + ", ".join(f"`{f}`" for f in only_bundle))
        if changed:
            issues.append("- Content differs from published bundle: " + ", ".join(f"`{f}`" for f in changed))

    if not issues:
        write_report(
            args.report,
            f"## punk-json is in sync with packages/json\n\n"
            f"`{args.repo}` `{pub_tag}` (`{pub_bundle}`) matches `{source_dir}` "
            f"({len(local_files)} files: {', '.join(f'`{f}`' for f in sorted(local_files))}).\n",
        )
        return 0

    report = (
        f"## punk-json is behind packages/json\n\n"
        f"Compared `{source_dir}` against `{args.repo}` `{pub_tag}` (`{pub_bundle}`):\n\n"
        + "\n".join(issues)
        + "\n\nSee `packages/json/README.md` (\"Publishing updates\") for the release steps.\n"
    )
    write_report(args.report, report)
    return 1


if __name__ == "__main__":
    sys.exit(main())
