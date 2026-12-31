#!/bin/sh
# `punk new workspace` (ADR 0032, #557): makes a workspace of a server, a web
# page and their contract, then checks, builds and tests it from the root and
# from each member. Run from the repo root after `zig build` and
# `sh test/setup.sh`; the server's host needs Rust.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
work=$(cd "$work" && pwd -P)
# The server is built more than once: share what doesn't change.
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$work/target}"

fail() {
    echo "new-workspace.sh: $*" >&2
    exit 1
}

cd "$work"
"$punk" new workspace pool > out
grep -qF 'apps/server, apps/browser and libs/contract' out || fail "unexpected answer: $(cat out)"
cd pool

# The tree of the ADR, and nothing of an app that belongs to the repository.
for path in punk.toml README.md AGENTS.md .gitignore .dockerignore .claude/skills/punk-workspace/SKILL.md \
    apps/server/punk.toml apps/server/Dockerfile apps/server/src/Main.punk apps/server/src/Predictions.punk apps/server/src/Scores.punk \
    apps/server/.punk/capabilities.json apps/server/.punk/host/Cargo.toml \
    apps/browser/punk.toml apps/browser/src/Main.punk \
    libs/contract/punk.toml libs/contract/src/Prediction.punk \
    infra/.gitkeep tools/.gitkeep tests/.gitkeep; do
    test -f "$path" || fail "$path is missing"
done
for path in .dockerignore AGENTS.md README.md .claude .gitignore; do
    test ! -e "apps/server/$path" || fail "apps/server/$path belongs at the root"
done
grep -qx 'punk = "dev"' punk.toml || fail "the release of punk is not in punk.toml"
! grep -rn '@[a-z_-]*@' punk.toml README.md AGENTS.md apps/*/punk.toml apps/server/Dockerfile apps/server/.punk/capabilities.json || fail "a name was not filled in"
grep -qx 'WORKDIR /workspace' apps/server/Dockerfile || fail "workspace server Dockerfile missing WORKDIR /workspace"
grep -qx 'COPY libs/contract ./libs/contract' apps/server/Dockerfile || fail "workspace server Dockerfile missing COPY libs/contract"
grep -qx 'COPY apps/server ./apps/server' apps/server/Dockerfile || fail "workspace server Dockerfile missing COPY apps/server"
! grep -Eq 'apps/browser|infra/|tools/' apps/server/Dockerfile || fail "workspace server Dockerfile should not copy sibling apps or infra/tools"

# From the root. The record that comes with it is what the compiler writes.
"$punk" fmt --check
"$punk" fix --check
"$punk" check
cp apps/server/.punk/capabilities.json "$work/record"
"$punk" check --schema
cmp "$work/record" apps/server/.punk/capabilities.json
"$punk" test > "$work/out" 2>&1 || fail "punk test: $(cat "$work/out")"
grep -q '^test punk \.\.\. ok' "$work/out" || fail "punk test did not run the server's simulations: $(cat "$work/out")"
"$punk" build
test -x apps/server/build/server || fail "no server"
test -s apps/browser/build/app.wasm || fail "no web page"
test ! -e libs/contract/build || fail "a library has no program"
test ! -e libs/contract/src/main.roc || fail "the library's header was written"

# From each member.
for member in apps/server apps/browser libs/contract; do
    for command in "fmt --check" "fix --check" check test build; do
        # shellcheck disable=SC2086
        (cd "$member" && "$punk" $command) > "$work/out" 2>&1 || fail "punk $command in $member: $(cat "$work/out")"
    done
done

# Without Rust, the server says what it needs, and the other members still run.
mkdir "$work/no-rust"
for tool in sh dirname sed cat uname readlink basename grep awk tr; do
    ln -s "$(command -v "$tool")" "$work/no-rust/$tool"
done
for command in test build; do
    ! PATH="$work/no-rust" "$punk" $command > "$work/out" 2>&1 || fail "punk $command passed without cargo"
    grep -qF "cargo is not on PATH, and punk needs it to $command" "$work/out" || fail "punk $command without cargo: $(cat "$work/out")"
    grep -q '^── apps/browser$' "$work/out" || fail "punk $command stopped at the server: $(cat "$work/out")"
    grep -qx "punk $command failed in apps/server" "$work/out" || fail "punk $command without cargo, another member failed: $(cat "$work/out")"
done

# A change in the contract: the old record stops the build, and with the new
# one the server is built again, although nothing in its own folder changed.
grep -aq matchId apps/server/build/server || fail "the server doesn't have the contract's JSON"
sed 's/"matchId"/"theMatch"/' libs/contract/src/Prediction.punk > "$work/Prediction.punk"
cp "$work/Prediction.punk" libs/contract/src/Prediction.punk
! "$punk" build > "$work/out" 2>&1 || fail "punk build took a stale record"
grep -q 'P806: .*libs/contract' "$work/out" || fail "no P806: $(cat "$work/out")"
"$punk" check --schema
"$punk" build
grep -aq theMatch apps/server/build/server || fail "the server was not built again"
# The fixed JSON of the contract's test is there for this.
! "$punk" test > "$work/out" 2>&1 || fail "the contract's fixture passed a renamed field"
grep -q 'punk test failed in libs/contract' "$work/out" || fail "the contract didn't fail: $(cat "$work/out")"

# An app more, as the README says.
"$punk" new cli report apps/report > /dev/null
sed 's|"apps/browser"\]|"apps/browser", "apps/report"]|' punk.toml > "$work/manifest"
cp "$work/manifest" punk.toml
"$punk" check > "$work/out" 2>&1 || fail "with apps/report: $(cat "$work/out")"
grep -q '^── apps/report$' "$work/out" || fail "apps/report was not checked"

# A second server added inside the workspace gets a workspace-context Dockerfile
# and uses the root .dockerignore instead of making one inside its own folder.
"$punk" new server api apps/api > /dev/null
test -f apps/api/Dockerfile || fail "apps/api/Dockerfile is missing"
test ! -e apps/api/.dockerignore || fail "apps/api/.dockerignore belongs at the workspace root"
! grep -n '@[a-z_-]*@' apps/api/Dockerfile || fail "apps/api/Dockerfile has an unfilled placeholder"
grep -qx 'WORKDIR /workspace' apps/api/Dockerfile || fail "apps/api/Dockerfile missing WORKDIR /workspace"
grep -qx 'COPY apps/api ./apps/api' apps/api/Dockerfile || fail "apps/api/Dockerfile missing COPY apps/api"
grep -qx 'ENTRYPOINT \["/api"\]' apps/api/Dockerfile || fail "apps/api/Dockerfile missing ENTRYPOINT [\"/api\"]"

# Transitive local library dependencies are resolved by punk-project workspace-libs,
# excluding unused libraries.
mkdir -p libs/base/src libs/unused/src
printf '[package]\nsource-dir = "src"\nexposes = ["Base"]\n' > libs/base/punk.toml
printf 'module Base exposing (label)\n\nlabel : Str\nlabel =\n    "base"\n' > libs/base/src/Base.punk
printf '[package]\nsource-dir = "src"\nexposes = ["Unused"]\n' > libs/unused/punk.toml
printf 'module Unused exposing (x)\n\nx : Int\nx =\n    1\n' > libs/unused/src/Unused.punk
printf 'Base = "base"\n' >> libs/contract/punk.toml
libs_out=$("$root/zig-out/libexec/punk-project" "$root/zig-out/libexec/punk" workspace-libs apps/server)
expected_libs=$(printf 'libs/base\nlibs/contract')
[ "$libs_out" = "$expected_libs" ] || fail "unexpected workspace-libs for apps/server: $libs_out"

echo "new-workspace.sh: ok"

# The mixed Rust layout uses its own temporary workspace.
(cd "$root" && sh test/rust-host-workspace.sh)
