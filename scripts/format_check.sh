#!/usr/bin/env bash
# Fail if `mojo format -l 88` would change any Mojo file. Fix with: pixi run format
# Works without a git checkout (CI clones without .git).
set -uo pipefail
# src/incidentioss/ is Weaver-generated (docs/telemetry.md); formatting it
# would break the generate-freshness gate, so it is excluded here and in the
# pixi `format` task.
list() { find . -name '*.mojo' -not -path './build/*' -not -path './.pixi/*' -not -path './src/incidentioss/*' -print0 | sort -z; }
sums() { list | xargs -0 cksum | sort -k3; }
sums > /tmp/format_before.txt
list | xargs -0 mojo format -l 88 > /tmp/format.out 2>&1
rc=$?
if grep -aq "^error: cannot format" /tmp/format.out; then
    grep -a "^error: cannot format" /tmp/format.out
    echo "format-check: the formatter could not parse the files above"; exit 1
fi
sums > /tmp/format_after.txt
if [ "$rc" -ne 0 ] || ! diff -q /tmp/format_before.txt /tmp/format_after.txt > /dev/null; then
    echo "format-check: these files are not formatted (run: pixi run format):"
    diff /tmp/format_before.txt /tmp/format_after.txt | grep -a '^>' | awk '{print "  " $4}'
    [ "$rc" -ne 0 ] && { echo "formatter exit code $rc"; tail -5 /tmp/format.out; }
    exit 1
fi
echo "format-check: ok"
