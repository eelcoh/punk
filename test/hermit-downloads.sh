#!/bin/sh
# Check the Hermit launcher pins and exercise mismatches without QEMU or network.
set -eu

template=tools/new/server/unikernel.sh
pins() { sed -n '/^# Hermit download pins/,/^# End Hermit download pins/p' "$1"; }
default_rust() {
    # Current launchers accept an optional channel argument; older copies
    # contain a literal. Compare the default without executing the launcher.
    sed -n -e 's/^rust=\${2:-\([^}]*\)}$/\1/p' -e 's/^rust=\([0-9][0-9.]*\)$/\1/p' "$1"
}
same_rust() {
    if [ "$2" != "$3" ]; then
        echo "hermit-downloads.sh: $1: expected Rust '$3', found '$2'" >&2
        exit 1
    fi
}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pins "$template" > "$work/pins"
test -s "$work/pins"
rust=$(sed -n 's/^channel = "\([^"]*\)"$/\1/p' platforms/server/host/rust-toolchain.toml)
same_rust "$template download pins" "$(sed -n 's/^std_rust=//p' "$work/pins")" "$rust"
check_no_unverified_curl() {
    if sed '/^# Hermit download pins/,/^# End Hermit download pins/d' "$1" |
        grep -En '(^|[^[:alnum:]_])curl([^[:alnum:]_]|$)'; then
        echo "hermit-downloads.sh: unverified curl in $1" >&2
        exit 1
    fi
}
check_no_unverified_curl "$template"
find examples -type f -path '*/.punk/host/unikernel.sh' > "$work/launchers"
test -s "$work/launchers"
while IFS= read -r script; do
    pins "$script" > "$work/example-pins"
    diff -u "$work/pins" "$work/example-pins"
    same_rust "$script default channel" "$(default_rust "$script")" "$(sed -n 's/^std_rust=//p' "$script")"
    check_no_unverified_curl "$script"
done < "$work/launchers"

mkdir -p "$work/bin" "$work/src"
touch "$work/src/lib.rs"
sed -e "s/@rust@/$rust/g" -e '/^@unikernel-env@$/d' "$template" > "$work/template.sh"
cat > "$work/bin/rustup" <<'STUB'
#!/bin/sh
case "$*" in
    'toolchain list') echo "$FIXTURE_RUST-test" ;;
    "run $FIXTURE_RUST rustc --print sysroot") echo "$FIXTURE/sysroot" ;;
    "target list --toolchain $FIXTURE_RUST --installed") echo x86_64-unknown-none ;;
    "run $FIXTURE_RUST rustc -vV") echo 'host: test' ;;
    *) exit 99 ;;
esac
STUB
cat > "$work/bin/curl" <<'STUB'
#!/bin/sh
printf '%s\n' 'modified archive' > "$3"
STUB
cat > "$work/bin/tar" <<'STUB'
#!/bin/sh
touch "$FIXTURE/unexpected"
exit 99
STUB
cp "$work/bin/tar" "$work/bin/cargo"
cp "$work/bin/tar" "$work/bin/qemu-system-x86_64"
chmod +x "$work/bin/"*
mkdir -p "$work/sysroot/lib/rustlib/test/bin"
cp "$work/bin/tar" "$work/sysroot/lib/rustlib/test/bin/llvm-objcopy"

reject_modified() {
    if (
        unset CARGO_TARGET_DIR HERMIT_SKIP_BUILD HERMIT_LOG_LEVEL_FILTER
        MONGO_URL=mongodb://127.0.0.1 FIXTURE="$work" FIXTURE_RUST="$rust" PATH="$work/bin:$PATH" sh "$2"
    ) > "$work/log" 2>&1; then
        echo "hermit-downloads.sh: accepted modified $1 archive" >&2
        exit 1
    fi
    grep -F "SHA-256 mismatch for https://github.com/hermit-os/$1/" "$work/log"
    test ! -e "$work/unexpected"
}
check_launch() {
    reject_modified rust-std-hermit "$1"
    mkdir -p "$work/sysroot/lib/rustlib/x86_64-unknown-hermit"
    reject_modified loader "$1"
    rmdir "$work/sysroot/lib/rustlib/x86_64-unknown-hermit"
}
check_launch "$work/template.sh"
while IFS= read -r script; do
    cp "$script" "$work/unikernel.sh"
    check_launch "$work/unikernel.sh"
done < "$work/launchers"
