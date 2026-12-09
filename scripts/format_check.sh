#!/usr/bin/env bash
# Fail if `mojo format -l 88` would change any tracked Mojo file. Fix with: pixi run format
set -uo pipefail
before=$(git ls-files -z '*.mojo' | xargs -0 cat | cksum)
git ls-files -z '*.mojo' | xargs -0 mojo format -l 88 > /tmp/format.out 2>&1
rc=$?
if grep -aq "^error: cannot format" /tmp/format.out; then
    grep -a "^error: cannot format" /tmp/format.out
    echo "format-check: the formatter could not parse the files above"; exit 1
fi
after=$(git ls-files -z '*.mojo' | xargs -0 cat | cksum)
if [ "$before" != "$after" ] || [ "$rc" -ne 0 ]; then
    echo "format-check: these files are not formatted (run: pixi run format):"
    git diff --name-only -- '*.mojo'
    exit 1
fi
echo "format-check: ok"
