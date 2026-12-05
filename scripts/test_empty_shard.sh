#!/usr/bin/env bash
# Regression test (issue #42): with TEST_ONLY matching one file and 4 shards, shards
# 1..3 get no files. On bash 3.2 (macOS) scripts/test.sh used to die with
# "mine[@]: unbound variable"; an empty shard must now exit 0 with a clear message.
# Also covers a TEST_ONLY that matches nothing. Runs no Mojo (only empty shards).
set -u
cd "$(dirname "$0")/.."
bad=0
check() {  # check <label> <expected-substring> <env assignments...>
    local label="$1" want="$2"; shift 2
    local out rc
    out=$(env "$@" bash scripts/test.sh 2>&1); rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q "$want"; then
        echo "FAIL: $label (rc=$rc)"; printf '%s\n' "$out" | tail -5; bad=1
    else
        echo "ok: $label"
    fi
}
for i in 1 2 3; do
    check "TEST_ONLY=test_http1, shard $i/4 is empty" "has no test files" \
        TEST_ONLY=test_http1 RWX_PARALLEL_INDEX=$i RWX_PARALLEL_TOTAL=4
done
check "TEST_ONLY matches nothing" "has no test files" \
    TEST_ONLY=no_such_test_file_xyz RWX_PARALLEL_INDEX=0 RWX_PARALLEL_TOTAL=1
exit $bad
