#!/bin/sh
# Exercise roc/cli.zig's oldHost against the actual host template: changing
# how build.rs locates the record must not move new apps back to its old path.
set -eu
root=$(pwd)
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
work=$(cd "$work" && pwd -P)
app="$work/app"
"$punk" new server host-layout "$app" > "$work/out" 2>&1

fail() { echo "host-capabilities.sh: $*" >&2; cat "$work/out" >&2; exit 1; }
write_record() {
    "$punk" check --schema "$app/src/Main.punk" > "$work/out" 2>&1 || fail 'check --schema failed'
}
expect_new() {
    write_record
    test -f "$app/.punk/capabilities.json" || fail 'new host lost its .punk/ record'
    test ! -f "$app/src/capabilities.json" || fail 'new host wrote the legacy record'
    if grep -q 'reads capabilities.json from its old place' "$work/out"; then
        fail 'new host was classified as old'
    fi
}

# Read the template itself, not a copied string that can drift from it. Its
# unexpanded Rust placeholders do not matter to oldHost's path detection.
cp "$root/tools/new/build.rs" "$app/.punk/host/build.rs"
expect_new

# Hosts from v0.1.12 still use the host-relative path to the modern record.
printf '%s\n' 'let capabilities = manifest.join("../capabilities.json");' > "$app/.punk/host/build.rs"
expect_new

# Truly pre-ADR0029 hosts keep the compatibility path until their script is
# updated; replacing it with today's template migrates the record back.
printf '%s\n' 'let capabilities = source_dir.join("capabilities.json");' > "$app/.punk/host/build.rs"
write_record
test -f "$app/src/capabilities.json" || fail 'legacy host no longer keeps its old record'
grep -q 'reads capabilities.json from its old place' "$work/out" || fail 'legacy host warning missing'
cp "$root/tools/new/build.rs" "$app/.punk/host/build.rs"
expect_new

echo 'host-capabilities.sh: current template, v0.1.12 and legacy migration passed'
