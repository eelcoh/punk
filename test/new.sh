#!/bin/sh
# `punk new` (tools/new/new.sh): checks the generated apps and a package
# with the compiler of this repository, and runs their tests. The server
# tests use PUNK_TEST_POSTGRES when set. Run from the repo root after
# `zig build` and `sh test/setup.sh`.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

cd "$work"
sh "$root/tools/new/new.sh" cli hello
out=$("$punk" hello/Hello.punk)
[ "$out" = "Hello, world!" ] || { echo "new.sh: hello says \"$out\""; exit 1; }
"$punk" test hello/Hello.punk

sh "$root/tools/new/new.sh" package my-library checkout/my-library
(
    cd checkout/my-library
    "$punk" fmt --check Greeting.punk test/PackageTest.punk
    "$punk" check --schema punk.toml | grep -q 'main.roc is up to date'
    "$punk" check --json test/PackageTest.punk
    "$punk" test test/PackageTest.punk
    grep -qF 'version = "1.0.0"' punk.toml
    grep -q "PUNK_VERSION: 'v" .github/workflows/release.yml
    grep -qF 'punk bump --check --tag "$TAG" --base "$prev"' .github/workflows/release.yml
    grep -qF 'punk bump --check --tag "$TAG" --initial' .github/workflows/release.yml
    grep -qF 'punk bundle --output-dir dist main.roc' .github/workflows/release.yml
    # A module it exposes is in punk.toml, and main.roc follows.
    sed -i.bak 's/exposes = \["Greeting"\]/exposes = ["Greeting", "Farewell"]/' punk.toml
    if "$punk" check --json test/PackageTest.punk > /dev/null 2>&1; then
        echo "new.sh: a main.roc that punk.toml no longer matches passes the check"
        exit 1
    fi
    "$punk" check --schema punk.toml > /dev/null
    grep -qF 'package [Greeting, Farewell]' main.roc
    mv punk.toml.bak punk.toml
    "$punk" check --schema punk.toml > /dev/null
    # Initial release v1.0.0 checks cleanly; v0.1.0 and mismatched tags fail.
    git -c user.name=Test -c user.email=test@example.com commit -q -m "initial"
    git tag v1.0.0
    "$punk" bump --check --tag v1.0.0 > /dev/null
    "$punk" bump --check --tag v1.0.0 --initial > /dev/null
    if "$punk" bump --check --tag v0.1.0 > /dev/null 2>&1; then
        echo "new.sh: v0.1.0 was accepted"
        exit 1
    fi
    if "$punk" bump --check --tag v2.0.0 > /dev/null 2>&1; then
        echo "new.sh: mismatched tag v2.0.0 was accepted"
        exit 1
    fi
)
cat > Consumer.punk <<'EOF'
app [main!] { Platform: platform "cli", Library: "checkout/my-library/main.roc" }

import Library.Greeting
import Platform.Stdout

main! : () => {}
main! () =
    Stdout.line! (Greeting.forName "world")
EOF
out=$("$punk" Consumer.punk)
[ "$out" = "Hello, world!" ] || { echo "new.sh: the package consumer says \"$out\""; exit 1; }

# The same package as a bundle (`punk bundle`): its modules are in it as
# .punk files, and an app gets it by URL. The bundle is put in a cache of
# its own, as the compiler would after downloading it, so no network is
# needed; the name of the bundle is its hash.
mkdir bundles
(cd checkout/my-library && "$punk" bundle --output-dir "$work/bundles" main.roc > /dev/null)
bundle=$(cd bundles && ls -- *.tar.zst)
hash=${bundle%.tar.zst}
mkdir -p xdg/roc/packages
(cd xdg/roc/packages && cp "$work/bundles/$bundle" . && "$punk" unbundle "$bundle" > /dev/null && rm "$bundle")
test -f xdg/roc/packages/"$hash"/Greeting.punk
if find xdg/roc/packages/"$hash" -name '*.roc' ! -name main.roc | grep -q .; then
    echo "new.sh: the bundle has .roc modules"
    exit 1
fi
sed "s|\"checkout/my-library/main.roc\"|\"https://example.com/$bundle\"|" Consumer.punk > ByUrl.punk
out=$(XDG_CACHE_HOME="$work/xdg" "$punk" ByUrl.punk)
[ "$out" = "Hello, world!" ] || { echo "new.sh: the consumer of the bundle says \"$out\""; exit 1; }

# Enforced semantic versioning (`punk diff` and `punk bump`, ADR 0003):
# adding an export is MINOR (1.0.0 -> 1.1.0), and a patch bump (1.0.1) is refused.
(
    cd checkout/my-library
    cat > Greeting.punk <<'EOF'
module Greeting exposing (forName, polite)

forName : Str -> Str
forName name =
    "Hello, ${name}!"

polite : Str -> Str
polite name =
    "Good day, ${name}."
EOF
    "$punk" diff v1.0.0 . | grep -q '^Magnitude: MINOR$'
    "$punk" diff "$work/bundles/$bundle" . | grep -q '^Magnitude: MINOR$'
    XDG_CACHE_HOME="$work/xdg" "$punk" diff "https://example.com/$bundle" . | grep -q '^Magnitude: MINOR$'
    sed -i.bak 's/version = "1.0.0"/version = "1.0.1"/' punk.toml && rm -f punk.toml.bak
    if "$punk" bump --check --tag v1.0.1 > /dev/null 2>&1; then
        echo "new.sh: patch version 1.0.1 was accepted for a minor API change"
        exit 1
    fi
    "$punk" bump > /dev/null
    grep -qF 'version = "1.1.0"' punk.toml
    "$punk" bump --check --tag v1.1.0 --base v1.0.0 > /dev/null
    git -c user.name=Test -c user.email=test@example.com commit -qa -m "Release 1.1.0"
    git tag v1.1.0

    # A failed release leaves its git tag behind: a breaking change tagged as
    # v1.1.1 is rejected, and with v1.1.1 still in git, `punk bump` must still
    # compute 2.0.0 from v1.1.0 rather than accepting 1.1.2 as a patch.
    cat > Greeting.punk <<'EOF'
module Greeting exposing (forName, polite)

forName : Int -> Int
forName n =
    n

polite : Str -> Str
polite name =
    "Good day, ${name}."
EOF
    sed -i.bak 's/version = "1.1.0"/version = "1.1.1"/' punk.toml && rm -f punk.toml.bak
    git -c user.name=Test -c user.email=test@example.com commit -qa -m "Broken 1.1.1"
    git tag v1.1.1
    if "$punk" bump --check --tag v1.1.1 > /dev/null 2>&1; then
        echo "new.sh: breaking change was accepted as v1.1.1"
        exit 1
    fi
    sed -i.bak 's/version = "1.1.1"/version = "1.1.2"/' punk.toml && rm -f punk.toml.bak
    if "$punk" bump --check --tag v1.1.2 > /dev/null 2>&1; then
        echo "new.sh: breaking change was accepted as v1.1.2 over failed tag v1.1.1"
        exit 1
    fi
    if "$punk" bump --check --tag v1.1.2 --base v1.1.0 > /dev/null 2>&1; then
        echo "new.sh: breaking change was accepted as v1.1.2 against --base v1.1.0"
        exit 1
    fi
    "$punk" bump > /dev/null
    grep -qF 'version = "2.0.0"' punk.toml
    "$punk" bump --check --tag v2.0.0 > /dev/null
    "$punk" bump --check --tag v2.0.0 --base v1.1.0 > /dev/null
)

sh "$root/tools/new/new.sh" server my-notes
"$punk" check my-notes/MyNotes.punk
"$punk" check --schema my-notes/MyNotes.punk | grep -q 'capabilities.json is up to date'
"$punk" test my-notes/MyNotes.punk
grep -q '^FROM rust:[0-9.]*-slim-trixie AS build$' my-notes/Dockerfile
grep -q '^ARG PUNK_VERSION=v' my-notes/Dockerfile
grep -q '^ARG PUNK_INSTALL_SHA256=[0-9a-f]\{64\}$' my-notes/Dockerfile
grep -q '"/my-notes"' my-notes/Dockerfile
test -f my-notes/.dockerignore
test -f my-notes/capabilities.json
test -f my-notes/server/src/hermit.rs
grep -qF 'owner.grant_from_capabilities(&app_role, my_notes::CAPABILITIES)?;' my-notes/server/src/main.rs
grep -qF 'owner.grant_from_capabilities(&app_role, my_notes::CAPABILITIES)?;' my-notes/server/src/hermit.rs
grep -qF 'simulation_with_capabilities' my-notes/server/tests/punk.rs
grep -qF 'release/my-notes"' my-notes/server/unikernel.sh
grep -qF 'pub const SETTINGS: &[&str] = &[];' my-notes/server/src/lib.rs
(cd my-notes/server && PUNK="$punk" cargo test)

sh "$root/tools/new/new.sh" tui counter
"$punk" check counter/Counter.punk
(cd counter/tui && PUNK="$punk" cargo test)
echo "new.sh: the apps and package of punk new check, and their tests pass"
