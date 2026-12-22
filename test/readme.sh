#!/bin/sh
# Keeps README.md honest (#356):
#   - each code block after `<!-- readme-sample: FILE[#ANCHOR] -->` must be
#     the same as FILE, or as the lines between `ANCHOR: name` and
#     `ANCHOR_END: name` in it (the anchor lines themselves left out);
#   - every relative link in README.md points at a file or directory;
#   - the first sample's app (examples/readme) passes `punk check`, prints
#     what the README says and passes `punk test`.
# Run from the repo root after `zig build` and `sh test/setup.sh`.
set -eu

root=$(pwd)
punk=${PUNK:-$root/zig-out/bin/punk}

python3 - README.md <<'PY'
import os, re, sys

readme = sys.argv[1]
lines = open(readme, encoding="utf-8").read().split("\n")
failures = []
samples = 0


def strip(block):
    while block and block[-1].strip() == "":
        block.pop()
    while block and block[0].strip() == "":
        block.pop(0)
    return block


def region(path, anchor):
    text = open(path, encoding="utf-8").read().split("\n")
    if anchor is None:
        return strip(text)
    out, inside, found = [], False, False
    for line in text:
        if re.search(r"ANCHOR: %s$" % re.escape(anchor), line):
            inside, found = True, True
            continue
        if re.search(r"ANCHOR_END: %s$" % re.escape(anchor), line):
            inside = False
            continue
        if inside and "ANCHOR" not in line:
            out.append(line)
    if not found:
        return None
    return strip(out)


i = 0
while i < len(lines):
    m = re.fullmatch(r"<!-- readme-sample: (\S+?)(?:#(\S+))? -->", lines[i])
    if not m:
        i += 1
        continue
    samples += 1
    path, anchor = m.group(1), m.group(2)
    where = "%s:%d" % (readme, i + 1)
    j = i + 1
    if j >= len(lines) or not lines[j].startswith("```"):
        failures.append("%s: no code block right after the sample marker" % where)
        i = j
        continue
    k = j + 1
    while k < len(lines) and lines[k] != "```":
        k += 1
    block = strip(lines[j + 1:k])
    if not os.path.isfile(path):
        failures.append("%s: no file %s" % (where, path))
    else:
        want = region(path, anchor)
        if want is None:
            failures.append("%s: no anchor %s in %s" % (where, anchor, path))
        elif want != block:
            failures.append("%s: the block differs from %s%s; copy it from there" % (where, path, "#" + anchor if anchor else ""))
    i = k + 1

if samples == 0:
    failures.append("%s: no readme-sample markers found" % readme)

text = "\n".join(lines)
for target in re.findall(r"\]\(([^)\s]+)\)", text):
    if re.match(r"[a-z]+:", target) or target.startswith("#"):
        continue
    path = target.split("#", 1)[0]
    if not os.path.exists(path):
        failures.append("%s: link to %s, which does not exist" % (readme, target))

for f in failures:
    print("readme.sh: " + f, file=sys.stderr)
if failures:
    sys.exit(1)
print("readme.sh: %d samples match their files; relative links resolve" % samples)
PY

cd examples/readme
"$punk" check src/Main.punk
out=$("$punk" run)
if [ "$out" != "2, 4, 6" ]; then
    echo "readme.sh: examples/readme printed '$out', the README says '2, 4, 6'" >&2
    exit 1
fi
"$punk" test
