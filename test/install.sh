#!/bin/sh
# Installer compatibility checks without downloads or changes to the user's
# installation. Fake only the platform probes; install a minimal local archive.
set -eu
root=$(pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
mkdir -p "$work/probes" "$work/archive/punk-test/bin"
printf '#!/bin/sh\nexit 0\n' > "$work/archive/punk-test/bin/punk"
chmod +x "$work/archive/punk-test/bin/punk"
echo v0.0.0-test > "$work/archive/punk-test/VERSION"
tar -czf "$work/release.tar.gz" -C "$work/archive" punk-test
cat > "$work/probes/uname" <<'EOF'
#!/bin/sh
case "$1" in -s) echo "${TEST_OS:-Linux}" ;; -m) echo "${TEST_ARCH:-x86_64}" ;; esac
EOF
cat > "$work/probes/getconf" <<'EOF'
#!/bin/sh
[ -n "${TEST_GLIBC:-}" ] || exit 1
printf '%s\n' "$TEST_GLIBC"
EOF
cat > "$work/probes/ldd" <<'EOF'
#!/bin/sh
printf '%s\n' "${TEST_LDD:-musl libc (x86_64)}"
EOF
cat > "$work/probes/curl" <<'EOF'
#!/bin/sh
echo 'unexpected network request' >&2
exit 99
EOF
chmod +x "$work/probes/"*
export PATH="$work/probes:$PATH"
export PUNK_HOME="$work/installed" PUNK_BIN_DIR="$work/bin"
export PUNK_ARCHIVE="$work/release.tar.gz"
for TEST_ARCH in x86_64 aarch64; do
    export TEST_ARCH
    for TEST_GLIBC in 'glibc 2.36' 'glibc 2.39' 'glibc 2.100' 'glibc 3.0'; do
        export TEST_GLIBC
        sh "$root/install.sh" > "$work/log" 2>&1
        test -x "$PUNK_BIN_DIR/punk"
    done
    # Missing getconf falls back to GNU ldd's version line.
    TEST_GLIBC='' TEST_LDD='ldd (Debian GLIBC 2.36-9) 2.36' sh "$root/install.sh" > "$work/log" 2>&1
    before=$(readlink "$PUNK_HOME/current")
    echo preserved > "$PUNK_HOME/current/marker"
    for TEST_GLIBC in 'glibc 2.35' 'glibc 2.9' 'glibc 1.99' '' 'glibc broken'; do
        export TEST_GLIBC
        # No local archive: failure must precede downloading as well.
        if PUNK_ARCHIVE='' sh "$root/install.sh" > "$work/log" 2>&1; then
            echo "install.sh accepted unsupported libc: $TEST_GLIBC" >&2
            exit 1
        fi
        grep -Fq 'require glibc 2.36 or newer' "$work/log"
        if grep -q 'unexpected network request' "$work/log"; then
            cat "$work/log" >&2
            exit 1
        fi
        test "$(readlink "$PUNK_HOME/current")" = "$before"
        test "$(cat "$PUNK_HOME/current/marker")" = preserved
    done
done
# The glibc check does not apply on macOS.
TEST_OS=Darwin TEST_ARCH=arm64 TEST_GLIBC='' sh "$root/install.sh" > "$work/log" 2>&1
test -x "$PUNK_BIN_DIR/punk"
echo 'install.sh: compatibility checks pass'
