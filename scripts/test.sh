#!/usr/bin/env bash
# Run tests/test_*.mojo with `mojo run`; each file is a self-contained program.
# Files run serially (tests use fixed local ports and /tmp paths). To parallelise
# in CI, shard across machines: RWX_PARALLEL_INDEX / RWX_PARALLEL_TOTAL deal the
# files (sorted by size, round-robin) across shards.
#   TEST_FILE_TIMEOUT   per-file timeout in seconds (default 600)
set -uo pipefail
shopt -s nullglob
mkdir -p build
ln -sfn ../src build/mojo_otel

index="${RWX_PARALLEL_INDEX:-0}"
total="${RWX_PARALLEL_TOTAL:-1}"
timeout_s="${TEST_FILE_TIMEOUT:-600}"

# Sort by size (largest first) and deal round-robin so slow files spread out.
mapfile -t files < <(ls -S tests/test_*.mojo)
mine=()
for i in "${!files[@]}"; do
    if [ $((i % total)) -eq "$index" ]; then mine+=("${files[$i]}"); fi
done

fail=0
for f in "${mine[@]}"; do
    echo "== $f"
    if ! timeout --kill-after=10 "$timeout_s" mojo run -I build -I . "$f"; then
        echo "FAILED: $f"; fail=1
    fi
done
echo "mojo-otel test suite: shard $index/$total ran ${#mine[@]} file(s), fail=$fail"
exit $fail
