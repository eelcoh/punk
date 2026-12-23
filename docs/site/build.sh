#!/bin/sh
# Build the landing page and the tutorial into docs/tutorial/book.
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd -P)
cd "$root"

punk=$(command -v "${PUNK:-punk}") || {
    echo "Install punk-lang v0.1.7 or later, or set PUNK to the compiler." >&2
    exit 1
}
punk=$(cd "$(dirname "$punk")" && pwd -P)/$(basename "$punk")
if [ "${PUNK_SKIP_BROWSER:-0}" != "1" ]; then
    node docs/tutorial/browser/check.mjs "${PUNK_PARITY:-$punk}"
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp -R examples/hello "$work/hello"
cp -R docs/site "$work/site"
example="$work/hello/src/Main.punk"
renderer="$work/site/src/Main.punk"

# Adapt the two entry points for the published compiler until it accepts
# arguments in main!. The page displays the same source that we ran.
use_published_entry() {
    sed '
/^import Platform\.Stdout/i\
import Platform.Arg as Arg
s/^main! : List Str => {}$/main! : () => {}/
/^main! args =$/c\
main! () =\
    args =\
        Arg.list! ()
' "$1" > "$1.old"
    mv "$1.old" "$1"
    "$punk" fmt "$1" > /dev/null
}

# The homepage shows a command that the installed release can run.
case $("$punk" run --help) in
    *'[-- ARGS...]'*) set -- -- --name Ada ;;
    *)
        use_published_entry "$example"
        use_published_entry "$renderer"
        set -- --opt=interpreter src/Main.punk --name Ada
        ;;
esac
named_command="punk run $*"
(
    cd "$work/hello"
    "$punk" fmt --check src/Main.punk
    "$punk" run > "$work/example.out"
    "$punk" run "$@" > "$work/named.out"
    "$punk" build
    ./build/hello > "$work/native.out"
    ./build/hello --name Ada > "$work/native-named.out"
)
sed '$d' test/golden/expected/hello.out > "$work/expected.out"
sed '$d' test/golden/expected/hello-name.out > "$work/expected-named.out"
cmp "$work/expected.out" "$work/example.out"
cmp "$work/example.out" "$work/native.out"
cmp "$work/expected-named.out" "$work/named.out"
cmp "$work/named.out" "$work/native-named.out"

grep '^curl .*\/install\.sh | sh$' README.md > "$work/install.txt"
test "$(wc -l < "$work/install.txt" | tr -d '[:space:]')" = 1
grep -Fqx -f "$work/install.txt" docs/tutorial/src/install.md

"$punk" fmt --check "$renderer"
"$punk" test "$renderer"
"$punk" run --opt=interpreter "$renderer" \
    docs/site/index.html "$example" "$work/example.out" "$work/install.txt" \
    "$named_command" "$work/named.out" \
    > "$work/index.html"
if [ ! -s "$work/index.html" ] || grep -qE '\{\{(EXAMPLE_SOURCE|EXAMPLE_OUTPUT|NAMED_COMMAND|NAMED_OUTPUT|INSTALL_COMMAND)\}\}' "$work/index.html"; then
    echo "The homepage was not rendered." >&2
    exit 1
fi

"${MDBOOK:-mdbook}" build docs/tutorial
book=docs/tutorial/book
# Register Punk before mdBook highlights its language-tagged blocks.
printf '\n' >> "$book/highlight.js"
cat docs/site/punk-highlight.js >> "$book/highlight.js"
if [ "${PUNK_SKIP_BROWSER:-0}" != "1" ]; then
    sh docs/tutorial/browser/install.sh "$book"
fi
cp "$work/index.html" "$book/index.html"
cp docs/site/site.css docs/site/site.js src/punk/llms.txt "$book/"
cmp src/punk/llms.txt "$book/llms.txt"
python3 docs/site/check_links.py "$book"
