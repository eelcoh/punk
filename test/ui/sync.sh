#!/bin/sh
# The Element modules live in platforms/ui/element, and Time in platforms/ui/time;
# they are copied into each UI platform (ADR 0027): the copies must match.
# So must the tui host's copy of the URL cases.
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
# The URL cases of links and images (#364): the tui host's tests read a copy
# inside its crate, since cargo acl's sandbox keeps a build inside it.
if ! cmp -s src/punk/url_cases.json platforms/tui/host/src/url_cases.json; then
    echo "platforms/tui/host/src/url_cases.json differs from src/punk/url_cases.json: copy it over" >&2
    status=1
fi
exit $status
