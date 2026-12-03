#!/usr/bin/env bash
# Run every tests/test_*.mojo with `mojo run`; each is a self-contained suite.
set -euo pipefail
shopt -s nullglob
mkdir -p build
ln -sfn ../src build/mojo_otel
fail=0
for f in tests/test_*.mojo; do
    echo "== $f"
    if ! timeout "${TEST_FILE_TIMEOUT:-300}" mojo run -I build -I . "$f"; then
        echo "FAILED: $f"; fail=1
    fi
done
exit $fail
