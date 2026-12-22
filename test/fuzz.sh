#!/bin/sh
# Fuzzing (roadmap K1 and K4), from the repo root, after `zig build` and
# `sh test/setup.sh`:
#
#     sh test/fuzz.sh
#
# - src/punk/fuzz.zig mutates the .punk files of the examples and packages
#   (and test/fuzz/found, the cases fuzzing found before) and checks that the
#   translator, `punk check --schema` and `punk fmt` never crash or hang,
#   that fmt is idempotent and keeps the meaning, and that the fix of an
#   error in `punk check --json` applies and removes that error.
# - test/fuzz/fuzz_json.py runs JSON texts through the json package
#   (test/fuzz/json/Fuzz.punk) and compares with Python's json module.
# - test/fuzz/query_ir.rs checks the Postgres query IR parser and renderer
#   with the parity corpus and mutations of each query.
#
# FUZZ_ITERATIONS (default 3000) sets the number of cases of each, FUZZ_SEED
# (default 1) which ones: a failure prints its seed and case, and
# `zig run src/punk/fuzz.zig -- --seed S --case K FILES...` shows it. A
# case that found a bug goes into test/fuzz/found.
set -eu
iterations=${FUZZ_ITERATIONS:-3000}
seed=${FUZZ_SEED:-1}
zig test src/punk/fuzz.zig
# shellcheck disable=SC2046
zig run -OReleaseSafe src/punk/fuzz.zig -- --iterations "$iterations" --seed "$seed" \
    $(find examples packages test/fuzz/found -type f -name '*.punk' | sort)
zig test src/punk/fuzz_sql.zig
zig run -OReleaseSafe src/punk/fuzz_sql.zig -- --iterations "$iterations" --seed "$seed"
python3 -I test/fuzz/fuzz_json.py --cases "$iterations" --seed "$seed"
fuzz_dir=$(mktemp -d)
trap 'rm -rf "$fuzz_dir"' EXIT
rustc --edition 2024 -O --test test/fuzz/query_ir.rs -o "$fuzz_dir/query-ir-fuzz"
FUZZ_ITERATIONS="$iterations" FUZZ_SEED="$seed" "$fuzz_dir/query-ir-fuzz"
