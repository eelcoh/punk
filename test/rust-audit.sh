#!/bin/sh
# Self-test of the Rust dependency scan (.github/scripts/rust_audit.py, #353):
# a vulnerable registry crate, a vulnerable vendored crate and an expired
# exception must fail it; a clean tree and a current exception must pass.
#
# Needs CARGO_AUDIT (cargo-audit binary) and RUSTSEC_DB (advisory-db checkout).
# Uses RUSTSEC-2023-0001 (tokio < 1.18.4), which won't leave the database.
set -eu

: "${CARGO_AUDIT:?set CARGO_AUDIT to the cargo-audit binary}"
: "${RUSTSEC_DB:?set RUSTSEC_DB to an advisory-db checkout}"
script=$(cd "$(dirname "$0")/.." && pwd)/.github/scripts/rust_audit.py
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

repo() {
    rm -rf "$work/repo"
    mkdir -p "$work/repo"
    git -C "$work/repo" init -q
}

lock() { # path tokio-version [path-dependency]
    mkdir -p "$(dirname "$work/repo/$1")"
    {
        printf 'version = 4\n\n[[package]]\nname = "app"\nversion = "0.1.0"\ndependencies = ["tokio"]\n\n'
        printf '[[package]]\nname = "tokio"\nversion = "%s"\n' "$2"
        if [ "${3:-}" != path ]; then
            printf 'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
        fi
    } > "$work/repo/$1"
}

exceptions() { # review-by lockfile-glob
    mkdir -p "$work/repo/.github"
    cat > "$work/repo/.github/rust-audit-exceptions.toml" <<EOF
[[exception]]
id = "RUSTSEC-2023-0001"
lockfiles = ["$2"]
reason = "test"
review_by = $1
EOF
}

expect() { # status description
    want=$1
    shift
    set +e
    python3 "$script" --root "$work/repo" --db "$RUSTSEC_DB" --cargo-audit "$CARGO_AUDIT" \
        --today 2026-12-22 ${extra:-} > "$work/out" 2>&1
    got=$?
    set -e
    if [ "$got" != "$want" ]; then
        cat "$work/out"
        echo "rust-audit.sh: $*: exit $got, expected $want" >&2
        exit 1
    fi
    echo "ok: $*"
}

repo
lock Cargo.lock 1.18.5
expect 0 "clean lock file passes"

repo
lock Cargo.lock 1.18.5
lock sub/deep/Cargo.lock 1.18.0
expect 1 "vulnerable registry crate in a nested lock file fails"
grep -q 'RUSTSEC-2023-0001.*sub/deep/Cargo.lock' "$work/out"

repo
lock tools/new/x/Cargo.lock.in 1.18.0
expect 1 "vulnerable crate in a Cargo.lock.in template fails"

repo
lock Cargo.lock 1.18.0 path
expect 0 "a path dependency alone is invisible to cargo audit"
mkdir -p "$work/repo/hermit/vendor/tokio"
printf '[package]\nname = "tokio"\nversion = "1.18.0"\n' > "$work/repo/hermit/vendor/tokio/Cargo.toml"
expect 1 "vulnerable vendored crate fails by its upstream name"
grep -q 'RUSTSEC-2023-0001.*vendored' "$work/out"

repo
lock sub/Cargo.lock 1.18.0
exceptions 2027-01-01 'sub/*'
expect 0 "current exception for the lock file passes"
exceptions 2027-01-01 'other/Cargo.lock'
expect 1 "exception scoped to another lock file doesn't apply"
exceptions 2026-12-21 'sub/*'
expect 1 "expired exception fails"
grep -q 'expired' "$work/out"

repo
lock Cargo.lock 1.18.5
cat > "$work/hermit.json" <<'JSON'
[{"ghsa_id": "GHSA-test-0000-0000", "summary": "Kernel bug"}, {"ghsa_id": "GHSA-test-0000-0000", "summary": "Same, listed twice"}]
JSON
extra="--github-advisories-file $work/hermit.json"
expect 1 "published Hermit advisory on GitHub fails"
grep -q 'GHSA-test-0000-0000' "$work/out"
mkdir -p "$work/repo/.github"
printf '[[exception]]\nid = "GHSA-test-0000-0000"\nreason = "test"\nreview_by = 2027-01-01\n' > "$work/repo/.github/rust-audit-exceptions.toml"
expect 0 "excepted Hermit advisory passes"
