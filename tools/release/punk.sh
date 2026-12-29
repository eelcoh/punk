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
run_project() {
    if [ -n "${PUNK_PREBUILT_SERVER_HOSTS:-}" ] && [ "$1" != run ] &&
        [ "$("$prefix/libexec/punk-project" "$compiler" platform-name)" = server ]; then
        exec "$prefix/libexec/punk-project" "$compiler" "$@"
    fi
    host=.punk/host
    if [ -f "$host/.cargo/punk-vendor-version" ] && [ ! -e "$host/vendor" ]; then
        version=$(cat "$host/.cargo/punk-vendor-version")
        case "$version" in
            '' | . | .. | *[!a-zA-Z0-9._-]*) echo "punk: invalid host vendor version" >&2; exit 1 ;;
        esac
        release=$prefix
        if [ "$(cat "$prefix/VERSION" 2>/dev/null || true)" != "$version" ]; then
            release="$(cd "$prefix/.." && pwd -P)/$version"
        fi
        vendor="$release/share/punk/vendor"
        if [ ! -f "$vendor/sources.toml.in" ]; then
            echo "punk: install release $version to restore the offline host dependencies" >&2
            exit 1
        fi
        # Publish an absolute symlink to the versioned install, outside git.
        # Retry safely if another project command created it first.
        if [ -L "$host/vendor" ] && [ ! -e "$host/vendor" ]; then
            rm "$host/vendor"
        fi
        ln -s "$(cd "$vendor" && pwd -P)" "$host/vendor" || [ -d "$host/vendor" ]
    fi
    exec "$prefix/libexec/punk-project" "$compiler" "$@"
}
# Whether the arguments of `check` or `fmt` are options only, in a folder with
# a punk.toml: then the command is for its project, or for every member of its
# workspace (ADR 0032).
whole_project() {
    [ -f punk.toml ] || return 1
    for arg in "$@"; do
        case "$arg" in
            -h | --help | --stdin | --path | --main=*) return 1 ;;
            -*) ;;
            *) return 1 ;;
        esac
    done
}
# Resolve directory and file symlinks so Roc sees one canonical spelling for
# the entry file and its sibling modules (e.g. macOS /var -> /private/var, #505).
real_path() {
    p=$1
    n=0
    while [ -L "$p" ] && [ "$n" -lt 40 ]; do
        link=$(readlink "$p")
        case "$link" in
            /*) p=$link ;;
            *) p=$(dirname "$p")/$link ;;
        esac
        n=$((n + 1))
    done
    case "$p" in
        /*) d=$(dirname "$p") ;;
        *) d=$(dirname "./$p") ;;
    esac
    if [ -d "$d" ]; then
        (cd "$d" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "$(basename "$p")") || printf '%s\n' "$1"
    else
        printf '%s\n' "$1"
    fi
}
case "${1:-}" in
    -h | --help | help)
        if [ "$#" -eq 1 ]; then
            cat <<'EOF'
punk-lang command-line tools

Usage: punk <command> [arguments]
       punk FILE.punk [arguments]

Commands:
  new        Create an app, a package or a workspace
  doctor     Check the tools for this project
  setup      Install missing project tools after confirmation
  run        Run the project app or a .punk file
  build      Build the project app or a .punk file
  check      Check a project or a file, or update its schema and capabilities
  test       Test a project or a .punk file
  fmt        Format a project or .punk files
  fix        Apply the fixes punk check can make by itself
  repl       Evaluate punk expressions interactively
  review     Summarize an app's capabilities and data policies
  docs       Write Markdown documentation for a package
  diff       Compare the public API of two package versions
  bump       Set or verify a package's semantic version
  bundle     Package a library for distribution
  version    Show the punk-lang version

Toolchains:
  CLI apps, text modules and packages need punk only.
  Server and TUI apps also need the Rust toolchain pinned by the host.
  Hermit builds additionally need Hermit Rust std and QEMU. Container builds need Docker.
  Compiler contributors need Zig 0.17.1 and Rust for host tests.
  Host-only contributors can set PUNK to an installed release and use Rust.

At the root of a workspace, check, build, test, fmt and fix without a file
go through every member. Use punk <command> --help for command options.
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
            1:) run_project run ;;
            *:--)
                shift 2
                run_project run "$@" ;;
            2:-h | 2:--help)
                cat <<'EOF'
Usage: punk run [-- ARGS...]    Run the app from punk.toml
       punk run FILE.punk [ARGS...]
EOF
                exit 0 ;;
            *:*.punk)
                shift
                f=$(real_path "$1")
                shift
                exec "$compiler" run "$f" "$@" ;;
        esac ;;
    host-features | host-name)
        exec "$prefix/libexec/punk-project" "$compiler" "$1" ;;
    build)
        case "$#:${2:-}" in
            1:) run_project build ;;
            2:--opt=*) run_project build "$2" ;;
            2:-h | 2:--help)
                cat <<'EOF'
Usage: punk build               Build the app into build/<app-name>; at the root
                                of a workspace, every app, after its libraries
       punk build --opt=size    Build a text module for size (or --opt=speed)
       punk build [--output=PATH] FILE.punk
EOF
                exit 0 ;;
            *)
                replaced=no
                for arg do
                    shift
                    case "$replaced:$arg" in
                        no:*.punk) set -- "$@" "$(real_path "$arg")"; replaced=yes ;;
                        *) set -- "$@" "$arg" ;;
                    esac
                done ;;
        esac ;;
    test)
        if [ "$#" -eq 1 ]; then
            run_project test
        fi
        replaced=no
        for arg do
            shift
            case "$replaced:$arg" in
                no:*.punk) set -- "$@" "$(real_path "$arg")"; replaced=yes ;;
                *) set -- "$@" "$arg" ;;
            esac
        done ;;
    version | --version)
        if [ -f "$prefix/VERSION" ]; then
            echo "punk-lang $(cat "$prefix/VERSION")"
            exit 0
        fi ;;
    check)
        # Warnings that must not fail a build are for `punk check` only (P602, P603).
        export PUNK_COMMAND=check
        # Where the app uses each capability (ADR 0029 section 7). For a
        # module, `punk-project uses` reports its app, as main-of finds it.
        for arg in "$@"; do
            if [ "$arg" = --uses ]; then
                shift
                for arg do
                    shift
                    [ "$arg" = --uses ] || set -- "$@" "$arg"
                done
                exec "$prefix/libexec/punk-project" "$compiler" uses "$@"
            fi
        done
        shift
        if whole_project "$@"; then
            exec "$prefix/libexec/punk-project" "$compiler" check "$@"
        fi
        set -- check "$@"
        # A module of an app is checked through its app, in the app's
        # context (#342, ADR 0029): the app's check covers the module too.
        schema=no
        json=no
        file=
        for arg in "$@"; do
            case "$arg" in
                --schema) schema=yes ;;
                --json) json=yes ;;
                *.punk) file=$arg ;;
            esac
        done
        if [ -n "$file" ]; then
            real_file=$(real_path "$file")
            target=$real_file
            if [ "$schema" = no ] && [ -x "$prefix/libexec/punk-project" ]; then
                main=$("$prefix/libexec/punk-project" "$compiler" main-of "$file" 2>/dev/null) || main=$file
                real_main=$(real_path "$main")
                if [ -n "$main" ] && [ "$real_main" != "$real_file" ]; then
                    if [ "$json" = no ]; then
                        echo "punk: $file is a module of the app $main; checking the app, with $file in it" >&2
                    fi
                    target=$real_main
                fi
            fi
            if [ "$target" != "$file" ]; then
                for arg do
                    shift
                    if [ "$arg" = "$file" ]; then set -- "$@" "$target"; else set -- "$@" "$arg"; fi
                done
            fi
        fi ;;
    repl)
        # The punk REPL (ADR 0033); its engine is `libexec/punk repl --json`.
        shift
        exec "$prefix/libexec/punk-project" "$compiler" repl "$@" ;;
    fix)
        shift
        # It applies the fixes of `punk check`, warnings too.
        export PUNK_COMMAND=check
        exec "$prefix/libexec/punk-project" "$compiler" fix "$@" ;;
    review)
        exec "$prefix/libexec/punk-review" "$@" ;;
    diff | bump)
        exec "$prefix/libexec/punk-pkg" "$@" ;;
    docs)
        shift
        exec "$prefix/libexec/punk-docs" "$@" ;;
    fmt)
        shift
        if whole_project "$@"; then
            exec "$prefix/libexec/punk-project" "$compiler" fmt "$@"
        fi
        set -- fmt "$@"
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
case "${1:-}" in
    # After a crash of the compiler this still shows the type errors (#615).
    check | build | test)
        if [ -x "$prefix/libexec/punk-project" ]; then
            exec "$prefix/libexec/punk-project" "$compiler" compile "$@"
        fi ;;
esac
exec "$compiler" "$@"
