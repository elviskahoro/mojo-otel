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

# Collector process tests need the built binary: under `mojo run` the wrapper
# does not forward SIGTERM to the collector and its larger RSS trips the
# memory_limiter. Build it once if this shard has such a test.
need_bin=0
for f in "${mine[@]}"; do
    case "$f" in tests/test_collector_serve.mojo|tests/test_collector_interop.mojo|tests/test_collector_clickstack.mojo|tests/test_collector_cli.mojo|tests/test_collector_ottl.mojo|tests/test_collector_otlphttp.mojo|tests/test_fuzz_collector.mojo) need_bin=1 ;; esac
done
if [ "$need_bin" = 1 ] && [ -z "${MOJO_OTELCOL_BIN:-}" ]; then
    echo "== building build/mojo-otelcol"
    mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o build/mojo-otelcol && export MOJO_OTELCOL_BIN="$PWD/build/mojo-otelcol"
fi

# Background processes: many tests start collectors, python servers and
# workers with `&`. One that survives its test (the test failed before its
# cleanup, or crashed) holds the task's stdout pipe open, and CI then waits for
# the task timeout after the last line. So every test file runs in its own
# session (process group) that is killed when the file ends, and every process
# that inherited this run's marker (even a daemonized one) is swept after each
# file and at exit. `modular-crashpad-handler` is one such process: `mojo run`
# starts it, and a collector left running keeps its socket (fd 250) open, so
# the handler never exits.
marker="tui-test-$$-$RANDOM"
export MOJO_OTEL_TEST_RUN="$marker"

sweep() {
    # kill every process (other than this shell) carrying our marker
    local p pid
    for p in /proc/[0-9]*; do
        pid="${p#/proc/}"
        [ "$pid" = "$$" ] && continue
        [ "$pid" = "$BASHPID" ] && continue
        [ -r "$p/environ" ] || continue
        if tr '\0' '\n' < "$p/environ" 2>/dev/null | grep -qx "MOJO_OTEL_TEST_RUN=$marker"; then
            echo "sweep: killing leftover pid $pid ($(tr '\0' ' ' < "$p/cmdline" 2>/dev/null | cut -c1-100))"
            kill -KILL "$pid" 2>/dev/null
        fi
    done
}
trap sweep EXIT

fail=0
for f in "${mine[@]}"; do
    echo "== $f"
    # own session: pid == pgid == sid, so `kill -- -pid` reaches the whole group
    setsid timeout --kill-after=10 "$timeout_s" mojo run -I build -I . "$f" < /dev/null &
    gpid=$!
    if ! wait "$gpid"; then
        echo "FAILED: $f"; fail=1
    fi
    kill -TERM -- "-$gpid" 2>/dev/null
    sleep 0.2
    kill -KILL -- "-$gpid" 2>/dev/null
    sweep
done
echo "mojo-otel test suite: shard $index/$total ran ${#mine[@]} file(s), fail=$fail"
exit $fail
