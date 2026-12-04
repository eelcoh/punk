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
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp -R examples/hello "$work/hello"
(
    cd "$work/hello"
    "$punk" fmt --check src/Main.punk
    "$punk" run > "$work/example.out"
    "$punk" build
    ./build/hello > "$work/native.out"
)
sed '$d' test/golden/expected/hello.out > "$work/expected.out"
cmp "$work/expected.out" "$work/example.out"
cmp "$work/example.out" "$work/native.out"

grep '^curl .*\/install\.sh | sh$' README.md > "$work/install.txt"
test "$(wc -l < "$work/install.txt" | tr -d '[:space:]')" = 1
grep -Fqx -f "$work/install.txt" docs/tutorial/src/install.md

"$punk" fmt --check docs/site/src/Main.punk
"$punk" test docs/site/src/Main.punk
"$punk" run --opt=interpreter docs/site/src/Main.punk \
    docs/site/index.html examples/hello/src/Main.punk "$work/example.out" "$work/install.txt" \
    > "$work/index.html"
if [ ! -s "$work/index.html" ] || grep -qE '\{\{(EXAMPLE_SOURCE|EXAMPLE_OUTPUT|INSTALL_COMMAND)\}\}' "$work/index.html"; then
    echo "The homepage was not rendered." >&2
    exit 1
fi

"${MDBOOK:-mdbook}" build docs/tutorial
book=docs/tutorial/book
cp "$work/index.html" "$book/index.html"
cp docs/site/site.css docs/site/copy-install.js src/punk/llms.txt "$book/"
cmp src/punk/llms.txt "$book/llms.txt"
python3 docs/site/check_links.py "$book"
