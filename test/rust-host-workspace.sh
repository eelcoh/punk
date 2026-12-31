#!/bin/sh
# ADR 0032 / #559: an existing Rust host outside the punk app, with both
# entry points and fail-closed workspace/host validation. No database or port.
set -eu
root=$(pwd)
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
work=$(cd "$work" && pwd -P)
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$work/target}"
export PUNK="$punk"

fail() { echo "rust-host-workspace.sh: $*" >&2; exit 1; }
expect_failure() {
    needle=$1
    shift
    if "$@" > "$work/out" 2>&1; then fail "expected failure: $*"; fi
    grep -qF "$needle" "$work/out" || fail "expected '$needle': $(cat "$work/out")"
}

mkdir -p "$work/pool/apps" "$work/pool/rust/.cargo"
ws="$work/pool"
app="$ws/apps/ui"
printf '[workspace]\npunk = "dev"\nmembers = []\n' > "$ws/punk.toml"
"$punk" new tui ui "$app"
# Keep the real generated Rust host, so the test exercises linking and command
# generation rather than substituting a Cargo or compiler stub.
mv "$app/.punk/host" "$ws/rust/ui-host"
cp "$ws/rust/ui-host/rust-toolchain.toml" "$ws/rust/rust-toolchain.toml"
if [ -f "$ws/rust/ui-host/Cargo.lock" ]; then
    mv "$ws/rust/ui-host/Cargo.lock" "$ws/rust/Cargo.lock"
fi
printf '[workspace]\nmembers = ["ui-host"]\nresolver = "3"\n' > "$ws/rust/Cargo.toml"
printf '[workspace]\npunk = "dev"\nmembers = ["apps/ui"]\n' > "$ws/punk.toml"
printf '[app]\nplatform = "tui"\nhost = "ui-host"\n[capabilities]\nclock = true\n' > "$app/punk.toml"
# Cargo resolves relative=true from the directory above .cargo, independent of
# the shell's working directory. punk build passes the same root explicitly.
cat > "$ws/rust/.cargo/config.toml" <<'CONFIG'
[env]
PUNK_APP_DIR = { value = "../apps/ui", relative = true }
CONFIG

(cd "$app" && "$punk" build)
test -x "$app/build/ui" || fail 'punk build did not copy the host executable'
(cd "$ws/rust" && cargo build --manifest-path ui-host/Cargo.toml)

# A changed entry in the member manifest is honored by both entry points.
mv "$app/src/Main.punk" "$app/src/Ui.punk"
sed 's/module Main/module Ui/' "$app/src/Ui.punk" > "$work/source"
mv "$work/source" "$app/src/Ui.punk"
sed '/platform = "tui"/a main = "src/Ui.punk"' "$app/punk.toml" > "$work/member"
mv "$work/member" "$app/punk.toml"
(cd "$ws/rust" && cargo build --manifest-path ui-host/Cargo.toml)

# A member-relative host and an internal symlink select that same crate.
sed 's/host = "ui-host"/host = "..\/..\/rust\/alias"/' "$app/punk.toml" > "$work/member"
mv "$work/member" "$app/punk.toml"
ln -s ui-host "$ws/rust/alias"
(cd "$app" && "$punk" build)

# The pin is checked from both entry points, including a cached Cargo build
# whose only changed input is the workspace manifest.
sed 's/"dev"/"v99.99.99"/' "$ws/punk.toml" > "$work/pin"
mv "$work/pin" "$ws/punk.toml"
(cd "$app" && expect_failure P802 "$punk" build)
(cd "$ws/rust" && expect_failure P802 cargo build --manifest-path ui-host/Cargo.toml)
printf '[workspace]\npunk = "dev"\nmembers = ["apps/ui"]\n' > "$ws/punk.toml"

for host in missing ../../rust/outside; do
    printf '[app]\nplatform = "tui"\nhost = "%s"\n' "$host" > "$app/punk.toml"
    if [ "$host" = missing ]; then
        needle='missing its crate Cargo.toml'
    else
        mkdir -p "$work/outside"
        printf '[package]\nname = "outside"\nversion = "0.1.0"\n' > "$work/outside/Cargo.toml"
        ln -s "$work/outside" "$ws/rust/outside"
        needle='escapes the workspace root'
    fi
    (cd "$app" && expect_failure "$needle" "$punk" build)
done

echo 'rust-host-workspace.sh: mixed workspace and Cargo entry points passed'
