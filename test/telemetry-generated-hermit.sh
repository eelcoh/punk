#!/bin/sh
# Uses the pinned loader and secret helper already built by hermit-telemetry.sh.
set -eu
root=$(pwd)
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
"$punk" new server telemetry-generated "$work/app"
printf '\n[telemetry]\notlp = true\n' >> "$work/app/punk.toml"
(
    cd "$work/app"
    "$punk" fmt src/Main.punk
    "$punk" check --schema src/Main.punk
    "$punk" check --json src/Main.punk
    export PUNK_APP_NAME="$("$punk" host-name)"
    features=$("$punk" host-features)
    test "$features" = otel
    cd .punk/host
    PUNK="$punk" HERMIT_LOG_LEVEL_FILTER=Warn cargo build --locked --release --target x86_64-unknown-hermit --features "$features"
)
python3 "$root/test/telemetry-generated-hermit.py" "$HERMIT_LOADER" "$CARGO_TARGET_DIR/x86_64-unknown-hermit/release/telemetry-generated" "$PUNK_SECRETS"
