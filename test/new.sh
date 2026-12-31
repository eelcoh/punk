#!/bin/sh
# `punk new` (tools/new/new.sh): checks the generated apps and a package
# with the compiler of this repository, and runs their tests. The server
# tests use PUNK_TEST_POSTGRES when set. Run from the repo root after
# `zig build` and `sh test/setup.sh`.
set -eu

root=$(pwd)
if [ -n "${PUNK_TEST_RELEASE_ARCHIVE:-}" ]; then
    exec sh "$root/tools/release/try.sh" "$PUNK_TEST_RELEASE_ARCHIVE"
fi
sh "$root/test/host-capabilities.sh"
sh "$root/test/hermit-downloads.sh"
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

# Rust from rustup links with rust-lld on x86-64 Linux, a distribution's own Rust with GNU ld,
# which reads archives only once (#585). In the folder of an app with a Rust host: its tests
# link and pass with GNU ld too. On Linux ARM64 every link is such a link.
test_with_gnu_ld() {
    [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || return 0
    RUSTFLAGS=-Clinker-features=-lld CARGO_TARGET_DIR="$work/gnu-ld" "$punk" test
}

cd "$work"
# Roc compares the cached package's path with the filesystem's spelling.
work=$(pwd -P)
"$punk" --help | grep -q '^Usage: punk <command>'
help=$("$punk" --help)
printf '%s\n' "$help" | grep -q '^  doctor '
printf '%s\n' "$help" | grep -q '^  setup '
"$punk" new cli hello
(
    cd hello
    "$punk" doctor | grep -F 'CLI projects need only punk.' -i
    test -f punk.toml
    # The short form (ADR 0029): main, name and json are defaults.
    ! grep -q '^main = \|^name = \|^Json = ' punk.toml || { echo "new.sh: punk.toml is not in the short form"; exit 1; }
    "$punk" fmt --check src/Main.punk
    "$punk" check --json src/Main.punk
    "$punk" check --schema src/Main.punk
    test ! -f src/punk.toml
    "$punk" test
    out=$("$punk" run 2>&1)
    [ "$out" = "Hello, world!" ] || { echo "new.sh: hello says \"$out\""; exit 1; }
    [ "$("$punk" run -- 'Ada Lovelace')" = "Hello, Ada Lovelace!" ]
    [ "$("$punk" run -- --name 'Ada Lovelace')" = "Hello, Ada Lovelace!" ]
    [ "$("$punk" run -- --help)" = "Hello, --help!" ]
    "$punk" build
    out=$(./build/hello)
    [ "$out" = "Hello, world!" ] || { echo "new.sh: built hello says \"$out\""; exit 1; }
    [ "$(./build/hello 'Ada Lovelace')" = "Hello, Ada Lovelace!" ]

    cat > src/Main.punk <<'EOF'
module Main exposing (main!)

import Platform.Env as Env
import Platform.Stdout as Stdout


main! : List Str => {}
main! _ =
    case Env.get! "GREETING" of
        Just value ->
            Stdout.line! value

        Nothing ->
            Stdout.line! "missing"
EOF
    "$punk" fmt src/Main.punk
    "$punk" check --json src/Main.punk
    [ "$(GREETING=ambient "$punk" run)" = "missing" ]
    [ "$(PUNK_ENV_GREETING='Hello, Ada!' "$punk" run)" = "Hello, Ada!" ]
    "$punk" build
    [ "$(PUNK_ENV_GREETING= ./build/hello)" = "" ]
    [ "$(PUNK_ENV_GREETING='Hello, Ada!' ./build/hello)" = "Hello, Ada!" ]
)

"$punk" new text greeter
(
    cd greeter
    ! grep -q '^\[capabilities\]' punk.toml || { echo "new.sh: a text module has no [capabilities]"; exit 1; }
    "$punk" fmt --check src/Main.punk
    "$punk" check --json src/Main.punk
    "$punk" test
    "$punk" build
    for f in greeter.wasm greeter.mjs greeter.cjs; do test -f "build/$f"; done
    out=$(node --input-type=module -e '
        import { readFileSync } from "node:fs";
        import { load } from "./build/greeter.mjs";
        const app = await load(readFileSync("build/greeter.wasm"));
        console.log(app.run(" Ada "));
    ')
    [ "$out" = "Hello, Ada!" ] || { echo "new.sh: greeter says \"$out\""; exit 1; }
    ! "$punk" run 2> /dev/null || { echo "new.sh: a text module has nothing to run"; exit 1; }
)

"$punk" new browser hello-page
(
    cd hello-page
    ! grep -q '^\[capabilities\]' punk.toml || { echo "new.sh: a browser app has no [capabilities]"; exit 1; }
    "$punk" fmt --check src/Main.punk
    "$punk" check --json src/Main.punk
    "$punk" test
    "$punk" build
    for f in index.html _headers app.wasm start.mjs browser.mjs browser.css; do test -s "build/$f"; done
    grep -q "Content-Security-Policy\" content=\"default-src 'none'" build/index.html || { echo "new.sh: index.html has no policy"; exit 1; }
    grep -q "<title>hello-page</title>" build/index.html || { echo "new.sh: index.html has no title"; exit 1; }
    grep -q "frame-ancestors 'none'" build/_headers || { echo "new.sh: _headers has no frame-ancestors"; exit 1; }
    ! "$punk" run 2> /dev/null || { echo "new.sh: a browser app has nothing to run"; exit 1; }
)

sh "$root/tools/new/new.sh" package my-library checkout/my-library
(
    cd checkout/my-library
    "$punk" fmt --check src/Greeting.punk test/PackageTest.punk
    "$punk" check --schema punk.toml | grep -q 'src/main.roc is up to date'
    test ! -e main.roc
    "$punk" check --schema src/main.roc | grep -q 'src/main.roc is up to date'
    "$punk" check --json test/PackageTest.punk
    "$punk" test test/PackageTest.punk
    # Sibling helper module inside test/ must resolve from test/, not src/ (#484).
    cat > test/Vectors.punk <<'EOF'
module Vectors exposing (name)

name : Str
name =
    "punk"
EOF
    cat > test/SiblingTest.punk <<'EOF'
app [main!] { Platform: platform "cli", Library: "../src/main.roc" }

import Library.Greeting as Greeting
import Vectors


main! : List Str => {}
main! _ =
    {}


expect Greeting.forName Vectors.name == "Hello, punk!"
EOF
    "$punk" check --json test/SiblingTest.punk
    "$punk" test test/SiblingTest.punk
    rm -f test/Vectors.punk test/SiblingTest.punk
    "$punk" docs > "$work/package-api.md"
    grep -Fxq '## Greeting' "$work/package-api.md"
    grep -Fxq 'forName : Str -> Str' "$work/package-api.md"
    grep -Fxq 'A greeting for the supplied name.' "$work/package-api.md"
    "$punk" docs src/main.roc > "$work/package-header-api.md"
    sed '1d' "$work/package-api.md" > "$work/package-members.md"
    sed '1d' "$work/package-header-api.md" > "$work/package-header-members.md"
    cmp "$work/package-members.md" "$work/package-header-members.md"
    "$punk" diff . src/main.roc | grep -q '^Magnitude: PATCH (no public API changes)$'
    grep -q "PUNK_VERSION: 'v" .github/workflows/release.yml
    grep -qF 'punk bundle --output-dir dist src/main.roc' .github/workflows/release.yml
    grep -qF 'version = "1.0.0"' punk.toml
    grep -qF 'punk bump --check --tag "$TAG" --base "$prev"' .github/workflows/release.yml
    grep -qF 'punk bump --check --tag "$TAG" --initial' .github/workflows/release.yml
    # A module it exposes is in punk.toml, and main.roc follows.
    sed -i.bak 's/exposes = \["Greeting"\]/exposes = ["Greeting", "Farewell"]/' punk.toml
    if "$punk" check --json test/PackageTest.punk > /dev/null 2>&1; then
        echo "new.sh: a main.roc that punk.toml no longer matches passes the check"
        exit 1
    fi
    "$punk" check --schema punk.toml > /dev/null
    grep -qF 'package [Greeting, Farewell]' src/main.roc
    mv punk.toml.bak punk.toml
    if "$punk" bump --check --initial > "$work/stale-package-header" 2>&1; then
        echo "new.sh: bump accepted an out-of-sync src/main.roc"
        exit 1
    fi
    grep -q 'P502: src/main.roc is not what the \[package\]' "$work/stale-package-header"
    "$punk" check --schema src/Greeting.punk | grep -q 'src/main.roc: the package'
    mv src/main.roc main.roc
    if "$punk" bump --check --initial > "$work/missing-package-header" 2>&1; then
        echo "new.sh: bump accepted a missing src/main.roc"
        exit 1
    fi
    grep -q 'missing src/main.roc' "$work/missing-package-header"
    mv main.roc src/main.roc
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
app [main!] { Platform: platform "cli", Library: "checkout/my-library/src/main.roc" }

import Library.Greeting as Greeting
import Platform.Stdout as Stdout

main! : List Str => {}
main! _ =
    Stdout.line! (Greeting.forName "world")
EOF
out=$("$punk" Consumer.punk)
[ "$out" = "Hello, world!" ] || { echo "new.sh: the package consumer says \"$out\""; exit 1; }

# The same package as a bundle (`punk bundle`): its modules are in it as
# .punk files, and an app gets it by URL. The bundle is put in a cache of
# its own, as the compiler would after downloading it, so no network is
# needed; the name of the bundle is its hash.
mkdir bundles
(cd checkout/my-library && "$punk" bundle --output-dir "$work/bundles" src/main.roc > /dev/null)
bundle=$(cd bundles && ls -- *.tar.zst)
hash=${bundle%.tar.zst}
mkdir -p xdg/roc/packages
(cd xdg/roc/packages && cp "$work/bundles/$bundle" . && "$punk" unbundle "$bundle" > /dev/null && rm "$bundle")
test -f xdg/roc/packages/"$hash"/main.roc
test -f xdg/roc/packages/"$hash"/Greeting.punk
if find xdg/roc/packages/"$hash" -name '*.roc' ! -name main.roc | grep -q .; then
    echo "new.sh: the bundle has .roc modules"
    exit 1
fi
sed "s|\"checkout/my-library/src/main.roc\"|\"https://example.com/$bundle\"|" Consumer.punk > ByUrl.punk
out=$(XDG_CACHE_HOME="$work/xdg" "$punk" ByUrl.punk)
[ "$out" = "Hello, world!" ] || { echo "new.sh: the consumer of the bundle says \"$out\""; exit 1; }

# Enforced semantic versioning (`punk diff` and `punk bump`, ADR 0003):
# adding an export is MINOR (1.0.0 -> 1.1.0), and a patch bump (1.0.1) is refused.
(
    cd checkout/my-library
    cat > src/Greeting.punk <<'EOF'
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
    cat > src/Greeting.punk <<'EOF'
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

# Existing flat packages bundle without a `# punk-modules` table (ADR 0014).
if grep -q 'punk-modules' "xdg/roc/packages/$hash/main.roc"; then
    echo "new.sh: flat package main.roc unexpectedly contains punk-modules table"
    exit 1
fi

# Nested public modules in packages (ADR 0014, #150):
# - Domain.Greeting, Admin.Greeting (same leaf), A_B.Util (exercises `_u` escaping)
# - internal Domain.Helper imported inside Domain.Greeting
# - bundle/unbundle, consumer import with distinct aliases + own_alias types + default leaf
# - same-leaf collision diagnostic without `as`
# - punk docs and punk diff parity between checkout and bundle, source-dir move = PATCH, breaking type = MAJOR
mkdir -p nested-lib/src/Domain nested-lib/src/Admin nested-lib/src/A_B
cat > nested-lib/punk.toml <<'EOF'
[package]
name = "nested-lib"
version = "1.0.0"
source-dir = "src"
exposes = ["Domain.Greeting", "Admin.Greeting", "A_B.Util"]
EOF
cat > nested-lib/src/Domain/Helper.punk <<'EOF'
module Domain.Helper exposing (join)


join : Str -> Str -> Str
join prefix body =
    "${prefix}: ${body}"
EOF
cat > nested-lib/src/Domain/Greeting.punk <<'EOF'
module Domain.Greeting exposing (Greeting, make, render)

import Domain.Helper as Helper


type alias Greeting =
    { text : Str }


make : Str -> Greeting
make name =
    { text = "Hello, ${name}!" }


render : Str -> Greeting -> Str
render prefix g =
    Helper.join prefix g.text
EOF
cat > nested-lib/src/Admin/Greeting.punk <<'EOF'
module Admin.Greeting exposing (Greeting, make, render)


type alias Greeting =
    { banner : Str }


make : Str -> Greeting
make name =
    { banner = "Admin(${name})" }


render : Greeting -> Str
render g =
    g.banner
EOF
cat > nested-lib/src/A_B/Util.punk <<'EOF'
module A_B.Util exposing (wrap)


wrap : Str -> Str
wrap s =
    "[${s}]"
EOF
(
    cd nested-lib
    "$punk" check --schema punk.toml > /dev/null
    grep -qF 'package [Domain__Greeting, Admin__Greeting, A_uB__Util] {}' src/main.roc
    grep -qF 'import /Domain/Greeting as Domain__Greeting' src/main.roc
    grep -qF 'import /Admin/Greeting as Admin__Greeting' src/main.roc
    grep -qF 'import /A_B/Util as A_uB__Util' src/main.roc
    grep -qF '# punk-modules v1:' src/main.roc
    grep -qF '#   Domain.Greeting -> Domain/Greeting.punk as Domain__Greeting' src/main.roc
    grep -qF '#   Admin.Greeting -> Admin/Greeting.punk as Admin__Greeting' src/main.roc
    grep -qF '#   A_B.Util -> A_B/Util.punk as A_uB__Util' src/main.roc
)
mkdir nested-bundles
(cd nested-lib && "$punk" bundle --output-dir "$work/nested-bundles" src/main.roc > /dev/null)
nbundle=$(cd nested-bundles && ls -- *.tar.zst)
nhash=${nbundle%.tar.zst}
(cd xdg/roc/packages && cp "$work/nested-bundles/$nbundle" . && "$punk" unbundle "$nbundle" > /dev/null && rm "$nbundle")
test -f "xdg/roc/packages/$nhash/main.roc"
test -f "xdg/roc/packages/$nhash/Domain/Greeting.punk"
test -f "xdg/roc/packages/$nhash/Domain/Helper.punk"
test -f "xdg/roc/packages/$nhash/Admin/Greeting.punk"
test -f "xdg/roc/packages/$nhash/A_B/Util.punk"
if find "xdg/roc/packages/$nhash" -name '*.roc' ! -name main.roc | grep -q .; then
    echo "new.sh: nested bundle has .roc modules"
    exit 1
fi

cat > NestedConsumer.punk <<'EOF'
app [main!] { Platform: platform "cli", Library: "nested-lib/src/main.roc" }

import Library.Domain.Greeting as DG
import Library.Admin.Greeting as AG
import Library.A_B.Util as Util
import Platform.Stdout as Stdout


combine : DG.Greeting -> AG.Greeting -> Str
combine d a =
    fmt =
        DG.render "user"
    Util.wrap "${fmt d} | ${AG.render a}"


main! : List Str => {}
main! _ =
    Stdout.line! (combine (DG.make "world") (AG.make "root"))
EOF
out=$("$punk" NestedConsumer.punk)
[ "$out" = "[user: Hello, world! | Admin(root)]" ] || { echo "new.sh: nested checkout consumer says \"$out\""; exit 1; }

sed "s|\"nested-lib/src/main.roc\"|\"https://example.com/$nbundle\"|" NestedConsumer.punk > NestedByUrl.punk
out=$(XDG_CACHE_HOME="$work/xdg" "$punk" NestedByUrl.punk)
[ "$out" = "[user: Hello, world! | Admin(root)]" ] || { echo "new.sh: nested bundle consumer says \"$out\""; exit 1; }

# Same-leaf import without `as` reports a clear error naming both imports and suggesting `as`.
cat > NestedCollide.punk <<'EOF'
app [main!] { Platform: platform "cli", Library: "nested-lib/src/main.roc" }

import Library.Domain.Greeting
import Library.Admin.Greeting
import Platform.Stdout as Stdout


main! : List Str => {}
main! _ =
    Stdout.line! "unreachable"
EOF
if "$punk" check --json NestedCollide.punk > "$work/nested-collide" 2>&1; then
    echo "new.sh: same-leaf collision was accepted"
    exit 1
fi
grep -qF "both 'import Library.Domain.Greeting' and 'import Library.Admin.Greeting' bind 'Greeting'" "$work/nested-collide" || { cat "$work/nested-collide"; exit 1; }
grep -qF "as AdminGreeting" "$work/nested-collide" || { cat "$work/nested-collide"; exit 1; }

# `punk docs` reports identical qualified public module names for checkout and bundle.
"$punk" docs nested-lib/punk.toml | grep '^## ' > "$work/docs-checkout"
"$punk" docs "xdg/roc/packages/$nhash/main.roc" | grep '^## ' > "$work/docs-bundle"
diff -u "$work/docs-checkout" "$work/docs-bundle"
grep -qFx '## Domain.Greeting' "$work/docs-bundle"
grep -qFx '## Admin.Greeting' "$work/docs-bundle"
grep -qFx '## A_B.Util' "$work/docs-bundle"

# `punk diff`: checkout vs bundle = PATCH; moving source-dir = PATCH; breaking nested type = MAJOR.
"$punk" diff "$work/nested-bundles/$nbundle" nested-lib | grep -q '^Magnitude: PATCH (no public API changes)$'
cp -r nested-lib nested-moved
mv nested-moved/src nested-moved/lib
sed -i.bak 's/source-dir = "src"/source-dir = "lib"/' nested-moved/punk.toml && rm -f nested-moved/punk.toml.bak
"$punk" diff "$work/nested-bundles/$nbundle" nested-moved | grep -q '^Magnitude: PATCH (no public API changes)$'
"$punk" diff nested-lib nested-moved | grep -q '^Magnitude: PATCH (no public API changes)$'

cat > nested-moved/lib/Domain/Greeting.punk <<'EOF'
module Domain.Greeting exposing (Greeting, make, render)


type alias Greeting =
    { text : Int }


make : Str -> Greeting
make _ =
    { text = 0 }


render : Str -> Greeting -> Str
render prefix _ =
    prefix
EOF
"$punk" diff "$work/nested-bundles/$nbundle" nested-moved > "$work/nested-major"
grep -q '^Magnitude: MAJOR$' "$work/nested-major"
grep -qF 'Domain.Greeting' "$work/nested-major"

check_scaffold_lock() (
    cd "$1"
    sed -n '1p' .punk/scaffold.lock | grep -q '^version [^ ]'
    grep -q '  \.punk/host/Cargo.toml$' .punk/scaffold.lock
    grep -qF "  .punk/host/build.rs" .punk/scaffold.lock
    if grep -Eq '  (src/(schema.sql|mongo.json|capabilities.json)|\.punk/(capabilities.json|host/Cargo.lock))$' .punk/scaffold.lock; then
        echo "scaffold.lock lists a file that can be regenerated" >&2
        exit 1
    fi
    if command -v sha256sum > /dev/null 2>&1; then
        tail -n +2 .punk/scaffold.lock | sha256sum -c -
    else
        tail -n +2 .punk/scaffold.lock | shasum -a 256 -c -
    fi
)

# Exercise toolchain reporting and consent without downloading a toolchain.
mkdir "$work/doctor-bin"
cat > "$work/doctor-bin/rustup" <<'EOF'
#!/bin/sh
case "$1" in
    run) exit 1 ;;
    toolchain)
        [ "$2" = install ] || exit 99
        printf '%s\n' "$3" > "$DOCTOR_INSTALL_LOG" ;;
    *) exit 99 ;;
esac
EOF
chmod +x "$work/doctor-bin/rustup"

doctor_reports_rust() (
    cd "$1"
    export PATH="$work/doctor-bin:$PATH"
    export DOCTOR_INSTALL_LOG="$work/doctor-install.log"
    channel=$(sed -n 's/^channel = "\(.*\)"/\1/p' .punk/host/rust-toolchain.toml)
    if "$punk" doctor > "$work/doctor.out"; then
        echo "doctor did not report missing Rust in $1" >&2
        exit 1
    fi
    grep -qF "Rust $channel (pinned in .punk/host/rust-toolchain.toml)" "$work/doctor.out"
    grep -qF "rustup toolchain install $channel" "$work/doctor.out"
    if printf 'n\n' | "$punk" setup > "$work/setup.out"; then
        echo "setup should report that Rust is still missing after declining" >&2
        exit 1
    fi
    test ! -e "$DOCTOR_INSTALL_LOG"
    grep -qF 'No changes made.' "$work/setup.out"
    "$punk" setup --yes > "$work/setup.out"
    test "$(cat "$DOCTOR_INSTALL_LOG")" = "$channel"
    rm "$DOCTOR_INSTALL_LOG"
)

"$punk" new server hello-http
check_scaffold_lock hello-http
doctor_reports_rust hello-http
(
    cd hello-http
    "$punk" add db postgres --dry-run > "$work/add-postgres.diff"
    grep -qF '+[capabilities.postgres]' "$work/add-postgres.diff"
    "$punk" add db mongo --dry-run > "$work/add-mongo.diff"
    grep -qF '+[capabilities.mongo]' "$work/add-mongo.diff"
    test ! -e src/schema.sql
    test ! -e src/mongo.json
    if grep -Eq '^\[capabilities\.(postgres|mongo)\]' punk.toml; then
        echo "punk add db --dry-run edited punk.toml" >&2
        exit 1
    fi
)
(
    cd hello-http
    test ! -e server
    test -f .punk/host/Cargo.toml
    test -f .punk/capabilities.json
    test ! -e src/capabilities.json
    test ! -e src/schema.sql
    if grep -q 'punk-server-postgres' .punk/host/Cargo.toml ||
        grep -q '^\[capabilities.postgres\]' punk.toml; then
        echo "new.sh: the default server has Postgres wiring"
        exit 1
    fi
    "$punk" fmt --check src/Main.punk
    "$punk" check --schema src/Main.punk | grep -q '.punk/capabilities.json is up to date'
    test ! -e src/schema.sql
    "$punk" test
    test_with_gnu_ld

    cp "$root/test/fixtures/ServerNeeds.punk" src/Main.punk
    "$punk" test

    # Give the app a startup argument and an allowlisted environment setting.
    sed -i.bak '/^pub const SETTINGS:/s/\[\];$/["GREETING"];/' .punk/host/src/lib.rs
    cat > src/Main.punk <<'EOF'
module Main exposing (Settings, main)

import Platform.Config as Config
import Platform.Http exposing [Request, Response]


type alias Settings =
    { greeting : Str
    , args : List Str
    }


settings : Config.Decoder Settings
settings =
    Config.map2 (fn greeting args = { greeting = greeting, args = args })
        (Config.text "GREETING")
        Config.arguments


main =
    { settings = settings, handle! = handle! }


handle! : Settings -> Request => Response
handle! config _ =
    { status = 200
    , headers = []
    , body = Str.toUtf8 "${config.greeting}: ${String.join "|" config.args}"
    }


expect
    Config.decodeWithArgs settings ["Ada", "--", ""] [("GREETING", "Hello")]
        == Ok { greeting = "Hello", args = ["Ada", "--", ""] }
EOF
    "$punk" fmt src/Main.punk
    "$punk" check --json src/Main.punk
    "$punk" test src/Main.punk
    "$punk" build
    test -x build/hello-http
    python3 - "$punk" <<'PY'
import os
import socket
import subprocess
import sys
import time
import urllib.request

with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    port = listener.getsockname()[1]

env = dict(os.environ, HOST="127.0.0.1", PORT=str(port), GREETING="Hello")
url = f"http://127.0.0.1:{port}/"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
command = [sys.argv[1], "run", "--", "Ada Lovelace", "--", ""]
with subprocess.Popen(command, env=env) as server:
    try:
        deadline = time.monotonic() + 30
        while True:
            if server.poll() is not None:
                raise RuntimeError(f"server exited with {server.returncode}")
            try:
                with opener.open(url, timeout=1) as response:
                    body = response.read().decode()
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.1)
            else:
                assert body == "Hello: Ada Lovelace|--|", repr(body)
                break
    finally:
        server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
PY
)

# A host missing a hosted symbol declared in main.roc must fail at link time,
# not link silently and crash on the call (#504).
cp -R hello-http "$work/missing-host-app"
cp -R "$root/platforms/server/host" "$work/missing-server-host"
# Preserve the host's optional dependency layout and keep the optional HTTP
# adapter on the same deliberately incomplete host. Otherwise Cargo stops at
# manifest resolution before reaching the hosted-symbol link canary.
for crate in telemetry telemetry-runtime telemetry-tracing; do
    cp -R "$root/platforms/server/$crate" "$work/$crate"
done
cp -R "$root/platforms/server/http" "$work/missing-http"
sed "s|path = \"../host\"|path = \"$work/missing-server-host\"|" "$work/missing-http/Cargo.toml" > "$work/http-manifest.tmp"
mv "$work/http-manifest.tmp" "$work/missing-http/Cargo.toml"

sed -e 's/^[[:space:]]*roc_secret_sign_hmac_sha256,$//' \
    -e 's/__ambit_roc_host_roc_secret_sign_hmac_sha256/__ambit_roc_host_removed_sign_hmac_sha256/' \
    -e 's/pub extern "C" fn roc_secret_sign_hmac_sha256(/pub extern "C" fn removed_sign_hmac_sha256(/' \
    "$work/missing-server-host/src/lib.rs" > "$work/lib.rs.tmp"
mv "$work/lib.rs.tmp" "$work/missing-server-host/src/lib.rs"
! grep -q 'roc_secret_sign_hmac_sha256' "$work/missing-server-host/src/lib.rs" || {
    echo "new.sh: failed to strip roc_secret_sign_hmac_sha256 from test host" >&2
    exit 1
}
sed -e "s|$root/platforms/server/host|$work/missing-server-host|" \
    -e "s|$root/platforms/server/http|$work/missing-http|" "$work/missing-host-app/.punk/host/Cargo.toml" > "$work/Cargo.toml.tmp"
mv "$work/Cargo.toml.tmp" "$work/missing-host-app/.punk/host/Cargo.toml"
(
    cd "$work/missing-host-app"
    if missing_out=$("$punk" build 2>&1); then
        echo "new.sh: build succeeded even though roc_secret_sign_hmac_sha256 is missing" >&2
        exit 1
    fi
    printf '%s\n' "$missing_out" | grep -q 'roc_secret_sign_hmac_sha256' || {
        echo "new.sh: link failure did not name roc_secret_sign_hmac_sha256:" >&2
        printf '%s\n' "$missing_out" >&2
        exit 1
    }
    printf '%s\n' "$missing_out" | grep -q 'is older than the compiler' || {
        echo "new.sh: link failure did not explain that the host is older than the compiler:" >&2
        printf '%s\n' "$missing_out" >&2
        exit 1
    }
)

"$punk" new server add-db-http
(
    cd add-db-http
    cp src/Main.punk "$work/add-db-main"
    if "$punk" add db postgres </dev/null > "$work/add-db-no-confirm" 2>&1; then
        echo "punk add db applied without confirmation" >&2
        exit 1
    fi
    test ! -e src/schema.sql
    # Fail a late replacement after several host files have changed.
    cp -R .punk "$work/add-db-original"
    cp punk.toml "$work/add-db-manifest"
    mkdir "$work/add-db-failure-bin"
    real_mv=$(command -v mv)
    export real_mv
    cat > "$work/add-db-failure-bin/mv" <<'EOF'
#!/bin/sh
for arg; do destination=$arg; done
[ "$destination" != src/schema.sql ] || exit 1
exec "$real_mv" "$@"
EOF
    chmod +x "$work/add-db-failure-bin/mv"
    if PATH="$work/add-db-failure-bin:$PATH" "$punk" add db postgres --yes > "$work/add-db-rollback" 2>&1; then
        echo "punk add db ignored the write failure" >&2
        exit 1
    fi
    grep -q 'could not apply src/schema.sql' "$work/add-db-rollback"
    diff -r "$work/add-db-original" .punk
    cmp "$work/add-db-manifest" punk.toml
    test ! -e src/schema.sql

    "$punk" build
    test -f .punk/host/Cargo.lock
    printf '{}\n' > .punk/capabilities.json
    "$punk" add db postgres --yes > "$work/add-db-apply"
    grep -q '^name = "punk-server-postgres"$' .punk/host/Cargo.lock
    grep -q '"platform": "server"' .punk/capabilities.json
    cmp src/Main.punk "$work/add-db-main"
    grep -q '^\[capabilities.postgres\]' punk.toml
    test -f src/schema.sql
    "$punk" test
)
check_scaffold_lock add-db-http

"$punk" new server add-db-mongo
(
    cd add-db-mongo
    cp src/Main.punk "$work/add-db-mongo-main"
    "$punk" add db mongo --yes > "$work/add-db-mongo-apply"
    grep -q '^\[capabilities.mongo\]' punk.toml
    test -f src/mongo.json
    test ! -e .punk/host/unikernel.sh
    cmp "$work/add-db-mongo-main" src/Main.punk
    "$punk" test
)
check_scaffold_lock add-db-mongo

# A project name starting with pg- gives test schemas outside Postgres's reserved
# pg_ namespace (#265).
"$punk" new server --db postgres pg-smoke
(cd pg-smoke && "$punk" test)

# A table of two words (#571): the migration, the grants and the queries agree
# on its name in the database, and the app's own role can use it.
(
    cd pg-smoke
    echo 'matchResults = ["read", "insert", "delete"]' > "$work/two-words"
    sed -i.bak "/^\[capabilities\.postgres\]/r $work/two-words" punk.toml
    rm -f punk.toml.bak
    cat > src/Main.punk <<'EOF'
module Main exposing (Settings, main)

import Platform.Config as Config
import Platform.Db as Db
import Platform.Http as Http exposing [Request, Response]
import Platform.Postgres as Postgres
import Platform.Row as Row
import Platform.Sim as Sim exposing [Simulation]
import Platform.Sql as Sql


main =
    { settings = Config.succeed {}, handle! = handle! }


type alias Settings =
    {}


type alias MatchResult =
    { matchId : Str, homeGoals : Int }


table matchResults : MatchResult
    key matchId
    read everyone
    insert everyone
    update nobody
    delete everyone


handle! : Settings -> Request => Response
handle! _ req =
    case (Http.method req, Http.segments req) of
        (Post, ["results", id]) ->
            added =
                Db.run! (Db.insert { matchId = id, homeGoals = 3 } matchResults)

            Http.json (if Result.isOk added then 201 else 503) ""

        (Get, ["results"]) ->
            goals (Db.run! (matchResults |> Db.map .homeGoals |> Db.all))

        (Get, ["sql"]) ->
            Sql.query "SELECT home_goals FROM match_results" []
                |> Postgres.rows! (Row.field "home_goals" Row.int)
                |> goals

        (Delete, ["results", id]) ->
            removed =
                matchResults
                    |> Db.filter (fn row = row.matchId == id)
                    |> Db.delete
                    |> Db.run!

            Http.json (if removed == Ok 1 then 204 else 503) ""

        _ ->
            Http.problem 404 "not found"


goals : Result (List Int) _ -> Response
goals found =
    case found of
        Ok all ->
            Http.json 200 (String.join "," (List.map String.fromInt all))

        Err _ ->
            Http.problem 503 "storage unavailable"


testSettings : List (Str, Str)
testSettings =
    []


expect! "a table of two words is written, read and emptied"
    Sim.equal! (201, "") (send! Post "/results/a")
    Sim.equal! (200, "3") (send! Get "/results")
    Sim.equal! (200, "3") (send! Get "/sql")
    Sim.equal! (204, "") (send! Delete "/results/a")
    Sim.equal! (200, "") (send! Get "/results")


send! method path =
    answer =
        Sim.request! (Http.request method path)

    ( answer.status
    , Str.fromUtf8 answer.body |> Result.withDefault "(not UTF-8)"
    )


simulations : List Simulation
simulations =
    []
EOF
    "$punk" fmt src/Main.punk
    "$punk" check --schema src/Main.punk
    grep -q '^CREATE TABLE match_results (' src/schema.sql
    grep -qF '"match_results": ["read", "insert", "delete"]' .punk/capabilities.json
    "$punk" test
)

"$punk" new server --db postgres my-notes
check_scaffold_lock my-notes
doctor_reports_rust my-notes
"$punk" fmt --check my-notes/src/Main.punk
"$punk" check my-notes/src/Main.punk
"$punk" check --schema my-notes/src/Main.punk | grep -q '.punk/capabilities.json is up to date'
"$punk" test my-notes/src/Main.punk
rust_channel=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$root/platforms/server/host/rust-toolchain.toml")
grep -q "^FROM rust:$rust_channel-slim-trixie@sha256:[0-9a-f]\{64\} AS build\$" my-notes/Dockerfile
grep -q '^FROM gcr\.io/distroless/static-debian12:nonroot@sha256:[0-9a-f]\{64\}$' my-notes/Dockerfile
if grep '^FROM ' my-notes/Dockerfile | grep -qv '@sha256:[0-9a-f]\{64\}'; then
    echo "new.sh: my-notes/Dockerfile has an unpinned FROM line" >&2
    exit 1
fi
grep -q '^ARG PUNK_VERSION=v' my-notes/Dockerfile
grep -q '^ARG PUNK_INSTALL_SHA256=[0-9a-f]\{64\}$' my-notes/Dockerfile
grep -q '"/my-notes"' my-notes/Dockerfile
test -f my-notes/.dockerignore
test -f my-notes/src/schema.sql
test -f my-notes/.punk/capabilities.json
(
    cd my-notes
    test ! -e server
    test -f .punk/host/Cargo.toml
    grep -q '^\[capabilities.postgres\]' punk.toml
    grep -qF 'owner.grant_from_capabilities(&app_role, my_notes::CAPABILITIES)?;' .punk/host/src/main.rs
    grep -qF 'owner.grant_from_capabilities(&app_role, my_notes::CAPABILITIES)?;' .punk/host/src/hermit.rs
    grep -qF 'simulation_with_capabilities' .punk/host/tests/punk.rs
    grep -qF 'release/my-notes"' .punk/host/unikernel.sh
    grep -qF 'my_notes_app@10.0.2.2/my-notes' .punk/host/unikernel.sh
    grep -qF 'HERMIT_LOG_LEVEL_FILTER:-Warn' .punk/host/unikernel.sh
    grep -qF 'LOADER_LOG="$loader_log"' .punk/host/unikernel.sh
    grep -qF 'pub const SETTINGS: &[&str] = &[];' .punk/host/src/lib.rs
    "$punk" test
    "$punk" build
    test -x build/my-notes
)

"$punk" new server --db mongo my-links
check_scaffold_lock my-links
"$punk" fmt --check my-links/src/Main.punk
"$punk" check my-links/src/Main.punk
"$punk" check --schema my-links/src/Main.punk | grep -q '.punk/capabilities.json is up to date'
"$punk" test my-links/src/Main.punk
grep -q "^FROM rust:$rust_channel-slim-trixie@sha256:[0-9a-f]\{64\} AS build\$" my-links/Dockerfile
grep -q '^FROM gcr\.io/distroless/static-debian12:nonroot@sha256:[0-9a-f]\{64\}$' my-links/Dockerfile
grep -q '"/my-links"' my-links/Dockerfile
test -f my-links/.dockerignore
test -f my-links/src/mongo.json
test -f my-links/.punk/capabilities.json
(
    cd my-links
    test ! -e server
    test ! -e .punk/host/unikernel.sh
    test -f .punk/host/Cargo.toml
    grep -q '^\[capabilities.mongo\]' punk.toml
    grep -qF '.allow_from_capabilities(my_links::CAPABILITIES)?;' .punk/host/src/main.rs
    grep -qF 'database_with_capabilities' .punk/host/tests/punk.rs
    grep -qF 'pub const SETTINGS: &[&str] = &[];' .punk/host/src/lib.rs
    "$punk" test
    "$punk" build
    test -x build/my-links

    # Collection index, unique index, and validator declared in an imported module (#497).
    sed -i.bak 's/^collections = \[\]$/collections = ["links"]/' punk.toml
    rm -f punk.toml.bak
    cat > src/Store.punk <<'EOF'
module Store exposing (links)

import Platform.Doc as Doc
import Platform.Mongo as Mongo


type alias Link =
    { id : Str, code : Str, url : Str }


linkDecoder : Doc.Decoder Link
linkDecoder =
    Doc.map3 (fn id code url = { id, code, url })
        (Doc.field "_id" Doc.text)
        (Doc.field "code" Doc.text)
        (Doc.field "url" Doc.text)


links : Mongo.Collection
links =
    Mongo.collection "links"
        |> Mongo.validate linkDecoder
        |> Mongo.index ["url"]
        |> Mongo.unique ["code"]
EOF
    cat > src/Main.punk <<'EOF'
module Main exposing (Settings, main)

import Json.Encode as E
import Platform.Bson as Bson
import Platform.Config as Config
import Platform.Http as Http exposing [Request, Response]
import Platform.Mongo as Mongo
import Platform.Sim as Sim exposing [Simulation]
import Store


main =
    { settings = Config.succeed {}, handle! = handle! }


type alias Settings =
    {}


handle! : Settings -> Request => Response
handle! _ req =
    case (Http.method req, Http.segments req) of
        (Post, ["valid"]) ->
            insertCode!
                (Bson.object
                    [ ("_id", Bson.text "a")
                    , ("code", Bson.text "abc")
                    , ("url", Bson.text "https://a.test")
                    ]
                )

        (Post, ["dup"]) ->
            insertCode!
                (Bson.object
                    [ ("_id", Bson.text "b")
                    , ("code", Bson.text "abc")
                    , ("url", Bson.text "https://b.test")
                    ]
                )

        (Post, ["invalid"]) ->
            insertCode!
                (Bson.object
                    [ ("_id", Bson.text "c")
                    , ("code", Bson.text "def")
                    , ("url", Bson.int 5)
                    ]
                )

        _ ->
            Http.problem 404 "not found"


insertCode! : Bson.Value => Response
insertCode! doc =
    case Mongo.insert! doc Store.links of
        Ok _ ->
            Http.json 201 (E.encode 0 (E.string "ok"))

        Err (MongoErr e) ->
            Http.json 409 (E.encode 0 (E.string e.code))

        Err (DocErr e) ->
            Http.problem 500 e


testSettings : List (Str, Str)
testSettings =
    []


expect! "module collection index and validator are applied"
    first =
        Sim.request! (Http.request Post "/valid")

    second =
        Sim.request! (Http.request Post "/dup")

    third =
        Sim.request! (Http.request Post "/invalid")

    Sim.equal! (201, "\"ok\"") (first.status, bodyText first)
    Sim.equal! (409, "\"11000\"") (second.status, bodyText second)
    Sim.equal! (409, "\"121\"") (third.status, bodyText third)


bodyText : Response -> Str
bodyText response =
    Str.fromUtf8 response.body
        |> Result.withDefault "(not UTF-8)"


simulations : List Simulation
simulations =
    []
EOF
    "$punk" fmt src/Store.punk src/Main.punk
    "$punk" check --schema src/Main.punk
    grep -q '"name": "links"' src/mongo.json
    grep -q '{ "keys": \["url"\], "unique": false }' src/mongo.json
    grep -q '{ "keys": \["code"\], "unique": true }' src/mongo.json
    grep -q '"title": "punk"' src/mongo.json
    "$punk" check src/Main.punk
    "$punk" test
    "$punk" build

    # Declaring the same collection in a second module fails P304 naming both places.
    cat > src/Store2.punk <<'EOF'
module Store2 exposing (more)

import Platform.Mongo as Mongo


more : Mongo.Collection
more =
    Mongo.collection "links"
        |> Mongo.index ["created"]
EOF
    awk 'NR == 4 { print "import Store2" } { print }' src/Main.punk > src/Main.punk.tmp
    mv src/Main.punk.tmp src/Main.punk
    if dup_out=$("$punk" check --schema src/Main.punk 2>&1); then
        echo "expected P304 for duplicate collection across Store and Store2" >&2
        exit 1
    fi
    printf '%s\n' "$dup_out" | grep -q 'P304'
    printf '%s\n' "$dup_out" | grep -q 'Store.links'
    printf '%s\n' "$dup_out" | grep -q 'Store2.more'
)

"$punk" new tui counter
(
    cd counter
    test -f .punk/host/Cargo.toml
    test ! -e tui
    "$punk" fmt --check src/Main.punk
    "$punk" check --json src/Main.punk
    CARGO_TARGET_DIR="$work/tui target" "$punk" test
    CARGO_TARGET_DIR="$work/tui target" "$punk" build
    test -x build/counter
    test_with_gnu_ld

    # A prohibited effect should point to the source before Cargo starts.
    sed -i.bak '
/^import Platform\.Tui/a\
import Platform.File as File
s/({ count = 0, paused = False }, Cmd.none)/({ count = 0, paused = False }, File.read "example.txt" (fn _ = Tick 0))/
' src/Main.punk
    for command in check run build; do
        set -- "$command"
        if [ "$command" = check ]; then set -- check src/Main.punk; fi
        code=0
        "$punk" "$@" > "$work/diagnostic" 2>&1 || code=$?
        if [ "$code" -ne 1 ] ||
            ! grep -Eq ' src/Main\.punk:[0-9]+:[0-9]+' "$work/diagnostic" ||
            ! grep -Fq 'P501: File.read' "$work/diagnostic" ||
            grep -qiE 'internal compiler error|panicked|cargo:|failed to run custom build command' "$work/diagnostic"; then
            cat "$work/diagnostic" >&2
            echo "new.sh: expected a punk capability error from $command" >&2
            exit 1
        fi
    done
)
python3 "$root/test/logging.py"
python3 "$root/test/telemetry-startup.py"
python3 "$root/test/telemetry-queries.py"
python3 "$root/test/telemetry-mongo.py"
python3 "$root/test/telemetry-outbound.py"
python3 "$root/test/telemetry-verification.py"
echo "new.sh: the apps and package of punk new check, and their tests pass"
