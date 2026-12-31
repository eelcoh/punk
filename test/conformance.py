#!/usr/bin/env python3
"""Conformance check of punk's name resolution (ADR 0029, section 9).

Every example and test project is checked again, changed in a way that
must not change what its names mean:

- aliases: every import gets an alias of its own (`import Platform.Stdout
  as StdoutQ`), and every name written through the old alias is written
  through the new one. A rewrite that looks a module up by the name it is
  imported as, instead of by the module, fails here.

- split: the main module keeps only what the platform wants (its exposed
  names); everything else moves to a module `MainRest` beside it, which the
  main module imports. A rule that treats the main module as special fails
  here (#339, #343).

`punk check --json` must give the changed project the same problem codes as
the original (none, for all but a few test fixtures). A project in
test/conformance-known.txt is known to differ in a variant, with the code
it gets and the issue that fixes it; it must still get that code, so that
the line is taken out once the issue is fixed. A crash is never known.
Usage: python3 -I test/conformance.py PUNK [PROJECT_DIR...]
"""

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

IMPORT = re.compile(r"^import\s+(\S+)(?:\s+as\s+([A-Z][A-Za-z0-9_]*))?(.*)$")


def projects():
    dirs = []
    for toml in sorted(Path(".").glob("**/punk.toml")):
        parts = toml.parts
        if any(p in ("target", "zig-out", ".zig-cache", ".punk", "node_modules") or p.startswith(".conformance") for p in parts):
            continue
        # The templates of `punk new` have placeholders: test/new.sh checks
        # the apps made from them.
        if parts[:2] == ("tools", "new"):
            continue
        dirs.append(toml.parent)
    return dirs


def realias(src):
    """`src` with every import given an alias of its own, and the names
    written through an import's old name written through the new alias."""
    lines = src.split("\n")
    renames = []  # (old prefix, new prefix), longest first
    # A module that is a type (`Platform.Element`, `Json.Value`) is that
    # type by the name it is imported as, as in Roc: `Element msg`. With a
    # new alias, the type is written by the new alias too, unless an
    # exposing list brings in a type of the old name, or the file has one of
    # its own (`Shop.Price` with a type `Price` that imports `Api.Price`).
    types = []
    own = set(re.findall(r"^type\s+(?:alias\s+)?([A-Z]\w*)", src, re.M))
    for n, line in enumerate(lines):
        m = IMPORT.match(line)
        if not m:
            continue
        path, alias, rest = m.group(1), m.group(2), m.group(3)
        module = path.split(".", 1)[1] if path[0].islower() else path
        last = module.rsplit(".", 1)[-1]
        new = (alias or last) + "Q"
        lines[n] = f"import {path} as {new}{rest}"
        exposed = re.findall(r"[A-Z][A-Za-z0-9_]*", rest.split("exposing", 1)[1]) if "exposing" in rest else []
        if (alias or last) not in exposed and (alias or last) not in own:
            types.append((alias or last, new))
        if alias:
            renames.append((alias, new))
        else:
            # Without `as`, the file names the module by its whole name (its
            # last part alone is the error P602).
            renames.append((module if path[0].isupper() else path, new))
            if last != module:
                renames.append((last, new))
    renames.sort(key=lambda r: -len(r[0]))
    out = []
    for line in lines:
        if IMPORT.match(line) or line.startswith("module ") or line.startswith("app "):
            out.append(line)
            continue
        for old, new in renames:
            line = re.sub(r"(?<![\w.])" + re.escape(old) + r"\.(?=[A-Za-z])", new + ".", line)
        for old, new in types:
            line = re.sub(r"(?<![\w.])" + re.escape(old) + r"(?![\w.])", new, line)
        out.append(line)
    return "\n".join(out)


def split(src):
    """The main module `src` as two. The main module keeps its header, the
    definitions of the values it exposes, and the imports those use; it
    imports everything else from `MainRest` with `exposing (..)`. The types
    it exposes move to `MainRest` too: the main module exposes them as
    imported (ADR 0029 section 1)."""
    lines = src.split("\n")
    n = 0
    while n < len(lines) and not lines[n].startswith("import "):
        n += 1
    header = "\n".join(lines[:n]).rstrip()
    imports = []
    while n < len(lines) and (lines[n].startswith("import ") or lines[n].strip() == ""):
        if lines[n].startswith("import "):
            imports.append(lines[n])
        n += 1
    body = lines[n:]
    exposed = re.search(r"exposing\s*\((.*?)\)", header, re.S).group(1)
    names = [x.strip() for x in exposed.split(",") if x.strip()]
    values = {x for x in names if not x[0].isupper()}

    # Top-level chunks: a line at column 1 that is not blank starts one.
    chunks = []
    for line in body:
        if line and not line[0].isspace() and not (chunks and line.startswith("-}")):
            chunks.append([line])
        elif chunks:
            chunks[-1].append(line)
        else:
            chunks.append([line])
    kept, rest = [], []
    for chunk in chunks:
        first = re.match(r"[a-z][A-Za-z0-9_!]*", chunk[0])
        # An `expect!` test runs the app, so it stays in the main module (P104).
        stays = (first and first.group(0) in values) or chunk[0].startswith("expect!")
        (kept if stays else rest).append("\n".join(chunk).rstrip())

    def used_imports(text):
        out = []
        for imp in imports:
            m = IMPORT.match(imp)
            # Without `as` a module is called by its whole name (P602), and
            # the type of a module such as Json.Value by the last part.
            names = [m.group(2)] if m.group(2) else [m.group(1), m.group(1).rsplit(".", 1)[-1]]
            exposing = m.group(3).split("exposing", 1)[1] if "exposing" in m.group(3) else ""
            words = names + re.findall(r"[A-Za-z_][A-Za-z0-9_!]*", exposing)
            if any(re.search(r"(?<![\w.])" + re.escape(w) + r"(?![\w])", text) for w in words):
                out.append(imp)
        return out

    # What MainRest defines, all of it exposed to the main module. An
    # exposed value needs an annotation (P201): a project with a top-level
    # value without one can't be split this way.
    values_out, types_out, unannotated = [], [], []
    annotated = set()
    for c in rest:
        m = re.match(r"([a-z][A-Za-z0-9_!]*)\s*:", c)
        if m:
            annotated.add(m.group(1))
    for c in rest:
        if m := re.match(r"type\s+alias\s+([A-Z]\w*)", c):
            types_out.append(m.group(1))
        elif m := re.match(r"type\s+([A-Z]\w*)", c):
            types_out.append(m.group(1) + "(..)")
        elif m := re.match(r"table\s+([a-z]\w*)", c):
            values_out.append(m.group(1))
        elif re.match(r"expect!?\s", c):
            continue  # a test: it stays in MainRest and is not exposed
        elif m := re.match(r"([a-z][A-Za-z0-9_!]*)[^:\n]*=", c):
            if m.group(1) not in values_out:
                values_out.append(m.group(1))
                if m.group(1) not in annotated:
                    unannotated.append(m.group(1))
    if unannotated:
        return None, ", ".join(unannotated)
    exposing = ", ".join(types_out + values_out)
    kept_text = "\n\n\n".join(kept)
    rest_text = "\n\n\n".join(c for c in rest if c.strip())
    main = header + "\n\n" + "\n".join(used_imports(kept_text) + [f"import MainRest exposing ({exposing})"]) + "\n\n\n" + kept_text + "\n"
    rest_src = f"module MainRest exposing ({exposing})\n\n" + "\n".join(used_imports(rest_text)) + "\n\n\n" + rest_text + "\n"
    return main, rest_src


def main_file(project):
    lines = (project / "punk.toml").read_text().splitlines()
    for line in lines:
        m = re.match(r'^main\s*=\s*"(.*)"', line)
        if m:
            return m.group(1)
    # An [app] without one has src/Main.punk (ADR 0029).
    return "src/Main.punk" if "[app]" in lines else None


def check(punk, project):
    """`punk check --json` on the project: the sorted problem codes, or None
    when the compiler crashed; and its output."""
    main = main_file(project)
    run = subprocess.run([punk, "check", "--json", str(project / main)], capture_output=True, text=True, timeout=600)
    out = run.stdout + run.stderr
    try:
        doc = json.loads(run.stdout)
    except ValueError:
        return None, out
    return sorted(p["code"] for p in doc.get("problems", [])), out


def variant(project, name, change):
    """A copy of `project` next to it (so relative paths still work),
    changed by `change(copy)`."""
    copy = project.parent / f".conformance-{project.name}-{name}"
    if copy.exists():
        shutil.rmtree(copy)
    shutil.copytree(project, copy, ignore=shutil.ignore_patterns("target", "zig-out", ".zig-cache"))
    change(copy)
    return copy


def realias_all(copy):
    for f in copy.glob("**/*.punk"):
        if not f.is_file() or ".punk" in f.relative_to(copy).parts[:-1]:
            continue
        f.write_text(realias(f.read_text()))


def split_main(copy):
    main = copy / main_file(copy)
    rest = main.with_name("MainRest.punk")
    main_src, rest_src = split(main.read_text())
    if main_src is None:
        raise Unsplittable(rest_src)
    main.write_text(main_src)
    rest.write_text(rest_src)


class Unsplittable(Exception):
    """The main module has top-level values without an annotation."""


VARIANTS = [("aliases", realias_all), ("split", split_main)]


def known():
    """{(project, variant): (code, issue)} from test/conformance-known.txt."""
    out = {}
    for line in Path("test/conformance-known.txt").read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        project, name, code, issue = line.split()
        out[(project, name)] = (code, issue)
    return out


def main():
    punk = sys.argv[1]
    dirs = [Path(d) for d in sys.argv[2:]] or projects()
    expected = known()
    passed = failed = skipped = 0
    for project in dirs:
        if not main_file(project):
            print(f"skip {project}: a library, no [app] main")
            skipped += 1
            continue
        original, out = check(punk, project)
        if original is None:
            print(f"FAIL {project}: the compiler crashed on the original")
            print("\n".join("     " + l for l in out.splitlines()[:30]))
            failed += 1
            continue
        for name, change in VARIANTS:
            try:
                copy = variant(project, name, change)
            except Unsplittable as e:
                shutil.rmtree(project.parent / f".conformance-{project.name}-{name}")
                print(f"skip {name} {project}: no annotation on {e}")
                skipped += 1
                continue
            try:
                codes, out = check(punk, copy)
            finally:
                shutil.rmtree(copy)
            want = expected.get((str(project), name))
            if codes is None:
                # Known to differ is not known to crash.
                print(f"FAIL {name} {project}: the compiler crashed")
                print("\n".join("     " + l for l in out.splitlines()[:30]))
                failed += 1
            elif want is None and codes == original:
                print(f"ok   {name} {project}")
                passed += 1
            elif want is not None and codes != original and want[0] in codes:
                print(f"ok   {name} {project} gets {want[0]}, as known until {want[1]}")
                passed += 1
            elif want is not None:
                print(f"FAIL {name} {project} gets {codes or 'no problems'}, not the known {want[0]}: update test/conformance-known.txt ({want[1]})")
                failed += 1
            else:
                print(f"FAIL {name} {project}: {codes} instead of {original}")
                print("\n".join("     " + l for l in out.splitlines()[-40:]))
                failed += 1
    print(f"\n{passed} passed, {failed} failed, {skipped} skipped")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
