#!/bin/sh
# The Element modules live in platforms/ui/element, and Time in platforms/ui/time;
# they are copied into each UI platform (ADR 0027): the copies must match.
set -eu
cd "$(dirname "$0")/../.."
status=0
for f in platforms/ui/element/*.roc platforms/ui/time/*.roc; do
    for platform in platforms/tui platforms/browser; do
        if ! cmp -s "$f" "$platform/$(basename "$f")"; then
            echo "$platform/$(basename "$f") differs from $f: copy it over" >&2
            status=1
        fi
    done
done
exit $status
