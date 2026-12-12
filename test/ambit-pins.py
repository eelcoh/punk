"""Check the ambit pin in platform and scaffold manifests and release metadata."""

import re
import sys
import tomllib
from pathlib import Path


AMBIT_URL = "https://github.com/eelcoh/ambit"


def dependency_pins(table):
    """Find git dependency specifications, including platform-specific tables."""
    git = table.get("git")
    if isinstance(git, str) and git.removesuffix(".git") == AMBIT_URL:
        yield table.get("rev")
    for value in table.values():
        if isinstance(value, dict):
            yield from dependency_pins(value)


def main(release_rev):
    pins = {"release share/punk/new/ambit-rev": [release_rev]}
    for base, pattern in (("platforms", "Cargo.toml"), ("tools/new", "Cargo.toml.in")):
        for path in sorted(Path(base).rglob(pattern)):
            if {"vendor", "target"}.intersection(path.parts):
                continue
            source = path.read_text(encoding="utf-8")
            if base == "tools/new":
                source = source.replace("@ambit@", f'git = "{AMBIT_URL}", rev = "{release_rev}"')
                source = re.sub(r"@punk:([^@]+)@", r'path = "\1"', source)
                source = source.replace("@app@", "example-app").replace("@crate@", "example_app")
            try:
                revisions = list(dependency_pins(tomllib.loads(source)))
            except tomllib.TOMLDecodeError as error:
                sys.exit(f"ambit pins: {path}: {error}")
            if revisions:
                pins[str(path)] = revisions

    if not re.fullmatch(r"[a-f0-9]{40}", release_rev) or any(
        revision != release_rev for revisions in pins.values() for revision in revisions
    ):
        print("ambit pins: expected the same full commit in every manifest", file=sys.stderr)
        for path, revisions in pins.items():
            values = ", ".join(sorted({str(rev or "(missing rev)") for rev in revisions}))
            print(f"  {path}: {values}", file=sys.stderr)
        return 1
    print(f"ambit pins: all manifests and release metadata use {release_rev}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
