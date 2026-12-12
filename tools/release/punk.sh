#!/bin/sh
# The `punk` command (bin/punk). It dispatches buffer formatting and release
# commands. The compiler in libexec/punk handles the other commands.
set -eu
self=$0
# Through links such as ~/.local/bin/punk to <prefix>/bin/punk.
while [ -L "$self" ]; do
    link=$(readlink "$self")
    case "$link" in
        /*) self=$link ;;
        *) self=$(dirname "$self")/$link ;;
    esac
done
prefix=$(cd "$(dirname "$self")/.." && pwd)
compiler=$prefix/libexec/punk
case "${1:-}" in
    -h | --help | help)
        if [ "$#" -eq 1 ]; then
            cat <<'EOF'
punk-lang command-line tools

Usage: punk <command> [arguments]
       punk FILE.punk [arguments]

Commands:
  new        Create an app or a package
  doctor     Check the tools for this project
  setup      Install missing project tools after confirmation
  run        Run the project app or a .punk file
  build      Build the project app or a .punk file
  check      Check a file or update its schema and capabilities
  test       Test a project or a .punk file
  fmt        Format .punk files
  review     Summarize an app's capabilities and data policies
  docs       Write Markdown documentation for a package
  diff       Compare the public API of two package versions
  bump       Set or verify a package's semantic version
  bundle     Package a library for distribution
  version    Show the punk-lang version

Toolchains:
  CLI apps and packages need punk only.
  Server and TUI apps also need the Rust toolchain pinned by the host.
  Hermit builds additionally need Hermit Rust std and QEMU. Container builds need Docker.
  Compiler contributors need Zig 0.17.1 and Rust for host tests.
  Host-only contributors can set PUNK to an installed release and use Rust.

Use punk <command> --help for command options.
EOF
            exit 0
        fi ;;
    new)
        if [ -f "$prefix/share/punk/new/new.sh" ]; then
            shift
            exec sh "$prefix/share/punk/new/new.sh" "$@"
        fi
        if [ -f "$prefix/../build.zig" ] && [ -f "$prefix/../tools/new/new.sh" ]; then
            shift
            exec sh "$prefix/../tools/new/new.sh" "$@"
        fi ;;
    doctor | setup)
        toolchain=$prefix/share/punk/new/toolchain.sh
        if [ ! -f "$toolchain" ]; then toolchain=$prefix/../tools/new/toolchain.sh; fi
        exec sh "$toolchain" "$prefix/libexec/punk-project" "$compiler" "$@" ;;
    add)
        shift
        if [ -f "$prefix/share/punk/new/add-db.sh" ]; then
            exec sh "$prefix/share/punk/new/add-db.sh" "$prefix/libexec/punk-project" "$compiler" "$@"
        fi
        if [ -f "$prefix/../tools/new/add-db.sh" ]; then
            exec sh "$prefix/../tools/new/add-db.sh" "$prefix/libexec/punk-project" "$compiler" "$@"
        fi ;;
    run)
        case "$#:${2:-}" in
            1:) exec "$prefix/libexec/punk-project" "$compiler" run ;;
            *:--)
                shift 2
                exec "$prefix/libexec/punk-project" "$compiler" run "$@" ;;
            2:-h | 2:--help)
                cat <<'EOF'
Usage: punk run [-- ARGS...]    Run the app from punk.toml
       punk run FILE.punk [ARGS...]
EOF
                exit 0 ;;
        esac ;;
    build)
        case "$#:${2:-}" in
            1:) exec "$prefix/libexec/punk-project" "$compiler" build ;;
            2:-h | 2:--help)
                cat <<'EOF'
Usage: punk build               Build the app into build/<app-name>
       punk build [--output=PATH] FILE.punk
EOF
                exit 0 ;;
        esac ;;
    test)
        if [ "$#" -eq 1 ]; then
            exec "$prefix/libexec/punk-project" "$compiler" test
        fi ;;
    version | --version)
        if [ -f "$prefix/VERSION" ]; then
            echo "punk-lang $(cat "$prefix/VERSION")"
            exit 0
        fi ;;
    review)
        exec "$prefix/libexec/punk-review" "$@" ;;
    diff | bump)
        exec "$prefix/libexec/punk-pkg" "$@" ;;
    docs)
        shift
        exec "$prefix/libexec/punk-docs" "$@" ;;
    fmt)
        for arg in "$@"; do
            case "$arg" in
                --path) exec "$prefix/libexec/punk-fmt" "$@" ;;
                --) break ;;
            esac
        done
        if [ "$#" -eq 2 ] && { [ "$2" = --help ] || [ "$2" = -h ]; }; then
            "$compiler" "$@"
            printf '\nFormat a punk buffer with its import context:\n  punk fmt --stdin --path FILE.punk\n'
            exit 0
        fi ;;
esac
exec "$compiler" "$@"
