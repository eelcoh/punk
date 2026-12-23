#!/bin/sh
# Writes text.cjs, the CommonJS form of text.mjs (the same loader for VS Code
# extensions and older Node scripts). Run from this folder after changing
# text.mjs; test/text-module.sh checks that the two agree.
set -eu
{
    printf '%s\n' '// GENERATED from text.mjs by cjs.sh: change text.mjs, then run sh cjs.sh.'
    sed -e 's/^export //' \
        -e 's|^//     import { load } from "./hello.mjs";|//     const { load } = require("./hello.cjs");|' text.mjs
    printf '\n%s\n' 'module.exports = { ABI, PunkError, instantiate, load };'
} > text.cjs
