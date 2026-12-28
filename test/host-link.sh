#!/bin/sh
# Every build.rs that links a punk app (libapp.a) into a Rust host does it as the
# template of `punk new` does (tools/new/build.rs), so a fix in the template also
# reaches the examples and the test hosts (#585). Run from the repo root.
set -eu

# The lines from the first `cargo:rustc-link-lib` of the app to the end of the `if` after it,
# without comments: those may say more about one host.
link_block() {
    sed -n '/cargo:rustc-link-lib=static=app/,/^    }/p' "$1" | grep -v '^ *//'
}

template=tools/new/build.rs
want=$(link_block "$template")
printf '%s\n' "$want" | grep -qF 'cargo:rustc-link-arg={}' || {
    echo "host-link.sh: $template doesn't link the app the way this check knows; change both" >&2
    exit 1
}
count=0
for file in $(git grep -l 'cargo:rustc-link-lib=static=app' -- '*build.rs'); do
    # Its library is linked into another program, which needs another rule: see its comment.
    [ "$file" != examples/embed/ui/.punk/host/build.rs ] || continue
    if [ "$(link_block "$file")" != "$want" ]; then
        echo "host-link.sh: $file links the app differently from $template:" >&2
        link_block "$file" >&2
        exit 1
    fi
    count=$((count + 1))
done
[ "$count" -ge 20 ] || { echo "host-link.sh: only $count hosts found; is this the punk repository?" >&2; exit 1; }
echo "ok   $count hosts link the app as $template does"
