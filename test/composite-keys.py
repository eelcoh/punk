#!/usr/bin/env python3
"""Check full-key record errors through Roc, including variables and nominal types."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


punk = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/punk").resolve())
fixture = Path("examples/memberships")
schema_fixture = Path("platforms/server/postgres/tests/fixtures/composite-schema.sql")
assert schema_fixture.read_bytes() == (fixture / "src/schema.sql").read_bytes(), "composite schema fixture differs from example"
source = (fixture / "src/Main.punk").read_text()
prefix = source[:source.index("find :")]
handler = """
handle! : Settings -> Request => Response
handle! _ _ =
    { status = 200, headers = [], body = [] }
"""
cases = [
    ("missing field", "{ group : Str }", "key", "", "P403"),
    ("extra field", "{ group : Str, member : MemberId, extra : Int }", "key", "", "P403"),
    ("wrong nominal type", "{ group : Str, member : Str }", "key", "", "P403"),
    ("different nominal type", "{ group : Str, member : OtherId }", "key",
     "type OtherId = OtherId Str\n", "P403"),
    ("unknown value", "{ group : Str, member : MemberId }", "absent", "", "P708"),
    ("valid reordered record", "{ member : MemberId, group : Str }", "key", "", None),
]
with tempfile.TemporaryDirectory(prefix="punk-composite-keys-") as temporary:
    app = Path(temporary)
    shutil.copytree(fixture / "src", app / "src")
    shutil.copy(fixture / "punk.toml", app)
    entry = app / "src/Main.punk"
    for name, key_type, argument, definitions, expected in cases:
        entry.write_text(
            prefix + definitions + "\nfind : " + key_type
            + " -> Db.Query (Maybe Membership)\nfind key =\n"
            + "    memberships |> Db.byKey " + argument + " |> Db.first\n" + handler
        )
        # Publishing the query manifest does not substitute for the authoritative
        # type check. Even invalid variable records reach Roc after collection.
        subprocess.run([punk, "check", "--schema", entry], capture_output=True)
        checked = subprocess.run([punk, "check", "--json", entry], capture_output=True)
        result = json.loads(checked.stdout)
        codes = [problem["code"] for problem in result["problems"]]
        if expected is None:
            assert checked.returncode == 0 and not codes, (name, result)
        else:
            assert checked.returncode != 0 and expected in codes, (name, result)
        print(f"ok   composite keys: {name}")

# Migration fixtures are compiler output, not handwritten approximations of its DDL.
for name, changed_file, before, after, directive, fixture_name in [
    ("rekey", "Store.punk", "key group member", "key group",
     "migrate memberships\n    fn old = { group = old.group, member = old.member, note = old.note }\n",
     "composite-key-change.sql"),
    ("enum tags", "Domain.punk", "| South", "| South\n    | East",
     "migrate grants\n    fn old = { group = old.group, member = old.member, region = old.region, note = old.note }\n",
     "composite-enum-change.sql"),
]:
    with tempfile.TemporaryDirectory(prefix="punk-composite-migration-") as temporary:
        app = Path(temporary)
        shutil.copytree(fixture / "src", app / "src")
        shutil.copy(fixture / "punk.toml", app)
        changed = app / "src" / changed_file
        changed.write_text(changed.read_text().replace(before, after, 1))
        store = app / "src/Store.punk"
        store.write_text(store.read_text() + "\n" + directive)
        entry = app / "src/Main.punk"
        # The changed identity need not fit the old API; this check publishes only DDL.
        entry.write_text(prefix + handler)
        published = subprocess.run([punk, "check", "--schema", entry], capture_output=True)
        assert published.returncode == 0, (name, published.stdout, published.stderr)
        expected = Path("platforms/server/postgres/tests/fixtures") / fixture_name
        assert (app / "src/schema.sql").read_bytes() == expected.read_bytes(), name
        assert (app / "src/migrations/0003.punk").is_file(), name
        print(f"ok   composite keys: generated {name} migration fixture")

# The generated closed-record check must not assume a platform type's
# import spelling. Field types are checked by the real parameter encoders.
with tempfile.TemporaryDirectory(prefix="punk-composite-uuid-") as temporary:
    app = Path(temporary)
    (app / "src").mkdir()
    (app / "punk.toml").write_text(
        '[app]\nplatform = "server"\n[capabilities]\n'
        '[capabilities.postgres]\nentries = ["read"]\n'
    )
    program = """module Main exposing (Settings, main)
import Platform.Config as Config
import Platform.Http as Http exposing [Request, Response]
import Platform.Db as Db
import Platform.Uuid as Id
main = { settings = Config.succeed {}, handle! = handle! }
type alias Settings = {}
type alias Row = { owner : Id.Uuid, slot : Int }
table entries : Row
    key owner slot
    read everyone
    insert nobody
    update nobody
    delete nobody
lookup : { owner : OWNER, slot : Int } -> Db.Query (Maybe Row)
lookup key = entries |> Db.byKey key |> Db.first
handle! : Settings -> Request => Response
handle! _ _ = { status = 200, headers = [], body = [] }
"""
    entry = app / "src/Main.punk"
    for owner_type, expected in [("Id.Uuid", None), ("Str", "P403")]:
        entry.write_text(program.replace("OWNER", owner_type))
        subprocess.run([punk, "check", "--schema", entry], capture_output=True)
        checked = subprocess.run([punk, "check", "--json", entry], capture_output=True)
        result = json.loads(checked.stdout)
        codes = [problem["code"] for problem in result["problems"]]
        if expected is None:
            assert checked.returncode == 0 and not codes, result
        else:
            assert expected in codes, result
        print(f"ok   composite keys: aliased Uuid with {owner_type} record")
