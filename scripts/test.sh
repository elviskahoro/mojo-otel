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
# (bash 3.2 on macOS: no mapfile, so a read loop.)
files=()
while IFS= read -r line; do files+=("$line"); done < <(ls -S tests/test_*.mojo)
# TEST_ONLY="<substr> [<substr>...]" restricts the run to matching files (before sharding).
if [ -n "${TEST_ONLY:-}" ]; then
    sel=()
    for f in ${files[@]+"${files[@]}"}; do
        for pat in $TEST_ONLY; do
            case "$f" in *"$pat"*) sel+=("$f"); break ;; esac
        done
    done
    files=(${sel[@]+"${sel[@]}"})
fi
mine=()
i=0
for f in ${files[@]+"${files[@]}"}; do
    if [ $((i % total)) -eq "$index" ]; then mine+=("$f"); fi
    i=$((i + 1))
done

# bash 3.2 (macOS) treats expanding an empty array as unbound under `set -u`, so
# every expansion of a possibly-empty array here is ${arr[@]+"${arr[@]}"}.
if [ "${#mine[@]}" -eq 0 ]; then
    echo "mojo-otel test suite: shard $index/$total has no test files (${#files[@]} selected file(s) over $total shard(s)); nothing to run, ok"
    exit 0
fi

# Collector process tests need the built binary: under `mojo run` the wrapper
# does not forward SIGTERM to the collector and its larger RSS trips the
# memory_limiter. Build it once if this shard has such a test.
need_bin=0
for f in ${mine[@]+"${mine[@]}"}; do
    # Any test that uses the built binary (directly, or through colproc.mojo).
    if grep -qE 'MOJO_OTELCOL_BIN|pyref\.colproc|pyref/colproc|pyref\.opamp_harness|opamp_compare' "$f"; then need_bin=1; fi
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
    if [ -d /proc/self ]; then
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
    else
        # macOS: `ps -E` appends each process's environment to its command.
        ps -axww -E -o pid=,command= 2>/dev/null | grep -F "MOJO_OTEL_TEST_RUN=$marker" | grep -v -e ' ps -axww' -e ' grep -F' | while read -r pid rest; do
            [ "$pid" = "$$" ] && continue
            echo "sweep: killing leftover pid $pid ($(echo "$rest" | cut -c1-100))"
            kill -KILL "$pid" 2>/dev/null
        done
    fi
}
trap sweep EXIT

fail=0
for f in ${mine[@]+"${mine[@]}"}; do
    echo "== $f"
    # own session: pid == pgid == sid, so `kill -- -pid` reaches the whole group.
    # setsid is Linux-only; python3/perl give the same on macOS.
    if command -v setsid >/dev/null 2>&1; then
        setsid mojo run -I build -I . "$f" < /dev/null &
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' mojo run -I build -I . "$f" < /dev/null &
    else
        perl -e 'use POSIX; setsid(); exec @ARGV or die' mojo run -I build -I . "$f" < /dev/null &
    fi
    gpid=$!
    # portable watchdog (no coreutils `timeout`): TERM the group at the limit, KILL 10 s later.
    # Its output goes to /dev/null so a lingering sleep never holds our stdout pipe.
    (
        n=0
        while [ "$n" -lt "$timeout_s" ]; do
            sleep 1; n=$((n + 1))
            kill -0 "$gpid" 2>/dev/null || exit 0
        done
        echo "TIMEOUT: $f after ${timeout_s}s" >&2
        kill -TERM -- "-$gpid" 2>/dev/null
        sleep 10
        kill -KILL -- "-$gpid" 2>/dev/null
    ) >/dev/null 2>&1 &
    wd=$!
    if ! wait "$gpid"; then
        echo "FAILED: $f"; fail=1
    fi
    { kill "$wd" && wait "$wd"; } 2>/dev/null
    kill -TERM -- "-$gpid" 2>/dev/null
    sleep 0.2
    kill -KILL -- "-$gpid" 2>/dev/null
    sweep
done
echo "mojo-otel test suite: shard $index/$total ran ${#mine[@]} file(s), fail=$fail"
exit $fail
