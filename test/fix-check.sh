#!/bin/sh
# Every project in this repository is written for this release (#507):
# `punk fix --check` passes in each directory with a punk.toml that names an
# app (`[app]`) or a package (`[package]`), so the examples, packages
# and templates that agents copy carry no construct of an older release.
# The workspace template has no release pin until `punk new workspace` fills
# it in: test/new-workspace.sh runs `punk fix --check` on what that makes.
set -eu
cd "$(dirname "$0")/.."
punk=${PUNK:-zig-out/bin/punk}
case "$punk" in /*) ;; */*) punk=$(pwd)/$punk ;; esac
checked=0
failed=0
for manifest in $(git ls-files '*punk.toml'); do
    case $manifest in tools/new/workspace/*) continue ;; esac
    dir=$(dirname "$manifest")
    grep -Eq '^\[(app|package)\]' "$manifest" || continue
    if ! out=$(cd "$dir" && "$punk" fix --check 2>&1); then
        echo "fix-check: $dir" >&2
        echo "$out" >&2
        failed=$((failed + 1))
    fi
    checked=$((checked + 1))
done
if [ "$checked" -lt 40 ]; then
    echo "fix-check: only $checked projects found; is this the punk repository?" >&2
    exit 1
fi
[ "$failed" -eq 0 ] || exit 1
echo "ok   punk fix --check: $checked projects up to date"
