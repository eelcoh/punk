#!/bin/sh
# `punk check` on a module of an app checks the app, in the app's context
# (#342, ADR 0029): a sibling that imports Platform.* has no false errors,
# and a real error in it is reported with its own file.
# Run from the repo root after `zig build`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R examples/catalog "$work/app"
rm -rf "$work/app/.punk"
cd "$work/app"

fail() {
    echo "check-module.sh: $*" >&2
    exit 1
}

"$punk" check src/View.punk > "$work/out" 2> "$work/err" || fail "a clean module failed: $(cat "$work/out" "$work/err")"
grep -q "is a module of the app src/Main.punk" "$work/err" || fail "no note that the app is checked: $(cat "$work/err")"
(cd src && "$punk" check View.punk > /dev/null 2>&1) || fail "a clean module failed from its own folder"
"$punk" check src/Main.punk > /dev/null 2> "$work/err" || fail "the main module failed"
if grep -q "is a module of the app" "$work/err"; then fail "the main module is checked as itself"; fi
"$punk" check --json src/Main.punk > "$work/json" 2> "$work/err" || fail "json check on main failed: $(cat "$work/json" "$work/err")"
grep -q '"file": "src/Main.punk"' "$work/json" || fail "main file JSON path is not relative: $(cat "$work/json")"

sed 's/Element.width Element.fill/Element.widthh Element.fill/' src/View.punk > "$work/View.punk"
cmp -s src/View.punk "$work/View.punk" && fail "could not break src/View.punk"
cp "$work/View.punk" src/View.punk
if "$punk" check --json src/View.punk > "$work/json" 2> "$work/err"; then fail "a broken module passed"; fi
grep -q '"file": "src/View.punk"' "$work/json" || fail "the problem is not reported in src/View.punk: $(cat "$work/json")"
grep -q 'widthh' "$work/json" || fail "the problem is not the broken name: $(cat "$work/json")"
# Absolute paths through a symlinked directory (#505): macOS /var and /tmp sit
# behind symlinks, and Roc checks directory-entry spelling against the root path.
# Reset the broken edit above first so we check a clean project through the link.
cp "$root/examples/catalog/src/View.punk" src/View.punk
ln -s "$work/app" "$work/link"
mkdir -p "$work/elsewhere"
(
    cd "$work/elsewhere"
    "$punk" check "$work/link/src/Main.punk" > "$work/out" 2> "$work/err" || fail "main through symlink failed: $(cat "$work/out" "$work/err")"
    if grep -q "import path case mismatch" "$work/err"; then fail "symlink caused import path case mismatch: $(cat "$work/err")"; fi
    if grep -q "is a module of the app" "$work/err"; then fail "main through symlink treated as submodule: $(cat "$work/err")"; fi
    "$punk" check "$work/link/src/View.punk" > "$work/out" 2> "$work/err" || fail "module through symlink failed: $(cat "$work/out" "$work/err")"
    grep -q "is a module of the app .*Main.punk" "$work/err" || fail "no note for module through symlink: $(cat "$work/err")"
    "$punk" check --json "$work/link/src/Main.punk" > "$work/json" 2> "$work/err" || fail "json check through symlink failed: $(cat "$work/json" "$work/err")"
    grep -q '"errors": 0' "$work/json" || fail "unexpected errors checking through symlink: $(cat "$work/json")"
)
# URL packages must use the same canonical spelling as local source roots
# (#524), including a fresh cache whose directories do not exist yet.
cp -R "$root/examples/tutorial/notes-users" "$work/url-app"
mkdir -p "$work/home"
ln -s "$work/home" "$work/home-link"
(
    unset XDG_CACHE_HOME
    export HOME="$work/home-link"
    for cache_state in cold warm; do
        "$punk" check --json "$work/url-app/src/Main.punk" > "$work/json" 2> "$work/err" || fail "URL package with linked HOME ($cache_state cache) failed: $(cat "$work/json" "$work/err")"
        grep -q '"errors": 0' "$work/json" || fail "unexpected URL package errors: $(cat "$work/json")"
    done
    # An explicit cache location may itself be reached through a link too.
    ln -s "$work/home/.cache" "$work/cache-link"
    export XDG_CACHE_HOME="$work/cache-link"
    "$punk" check --json "$work/url-app/src/Main.punk" > "$work/json" 2> "$work/err" || fail "URL package with linked XDG_CACHE_HOME failed: $(cat "$work/json" "$work/err")"
)
echo "check-module.sh: a module is checked through its app"
