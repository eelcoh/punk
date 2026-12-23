#!/bin/sh
# Experimental project linker for the opt-in prebuilt server host bundle.
set -eu
compiler=$1
command=$2
entry=$3
output=$4
variant=$5

case "$(uname -s):$(uname -m)" in
    Linux:x86_64) target=x64musl; zig_target=x86_64-linux-musl ;;
    Linux:aarch64) target=arm64musl; zig_target=aarch64-linux-musl ;;
    Darwin:arm64) target=arm64mac ;;
    Darwin:x86_64)
        echo 'punk: no prebuilt server host for Intel macOS. Unset PUNK_PREBUILT_SERVER_HOSTS and use the Cargo source build. Run punk doctor to check the source toolchain.' >&2
        exit 1 ;;
    *) echo 'punk: no prebuilt server host for this platform.' >&2; exit 1 ;;
esac
bundle="$PUNK_PREBUILT_SERVER_HOSTS/$target/$variant"
archive="$bundle/$command.a"
if [ ! -f "$archive" ]; then
    echo "punk: prebuilt $variant $command archive for $target is missing: $archive" >&2
    exit 1
fi

if [ "$target" != arm64mac ]; then
    if ! command -v zig >/dev/null 2>&1; then
        echo 'punk: linking a prebuilt Linux server requires Zig on PATH. Install Zig or unset PUNK_PREBUILT_SERVER_HOSTS to use Cargo.' >&2
        exit 1
    fi
    if [ ! -f "$bundle/libunwind.a" ]; then
        echo "punk: the prebuilt $target bundle is missing libunwind.a: $bundle" >&2
        exit 1
    fi
fi

if [ "$command" = build ]; then
    mkdir -p "$(dirname "$output")"
    temp=$(mktemp -d "$(dirname "$output")/.punk-prebuilt.XXXXXX")
else
    temp=$(mktemp -d "${TMPDIR:-/tmp}/punk-prebuilt.XXXXXX")
fi
trap 'rm -rf -- "$temp"' EXIT
"$compiler" check --schema "$entry"
"$compiler" check "$entry"
"$compiler" build --target="$target" --output="$temp/app.a" "$entry"

source=$(dirname "$entry")
# The project's .punk/capabilities.json (ADR 0029); `check --schema` above
# wrote it. The project is the current directory.
emit_data() {
    if ! grep -q '[^[:space:]]' "$2"; then
        echo "punk: missing or empty app data: $2" >&2
        exit 1
    fi
    printf 'const unsigned char punk_app_%s[] = {\n' "$1"
    od -An -v -tu1 "$2" >"$temp/bytes"
    awk '{ for (i = 1; i <= NF; i++) printf "%s,", $i; print "" }' "$temp/bytes"
    printf '0};\n'
}
{
    emit_data capabilities .punk/capabilities.json
    if [ "$variant" = postgres ]; then emit_data schema "$source/schema.sql"; fi
} >"$temp/app-data.c"

if [ "$target" = arm64mac ]; then
    libs=$(cat "$bundle/$command.libs")
    set -f
    set -- $libs
    cc -c "$temp/app-data.c" -o "$temp/app-data.o"
    cc -Wl,-dead_strip -o "$temp/server" "$temp/app-data.o" "$archive" "$temp/app.a" "$@"
else
    zig cc -target "$zig_target" -c "$temp/app-data.c" -o "$temp/app-data.o"
    zig cc -target "$zig_target" -static -Wl,--gc-sections -o "$temp/server" \
        "$temp/app-data.o" -Wl,--start-group "$archive" "$temp/app.a" "$bundle/libunwind.a" -Wl,--end-group
fi

if [ "$command" = build ]; then
    mv -f "$temp/server" "$output"
    printf 'Built %s\n' "$output"
else
    "$temp/server"
fi
