#!/usr/bin/env bash
# Run every Mojo test file in tests/. Each test_*.mojo file is a self-contained
# TestSuite module executed with `mojo run`; an empty tests/ directory is a
# valid (empty) suite that exits 0.
set -euo pipefail

shopt -s nullglob

# Mojo source lives in src/; expose it as the `tui` package via build/tui so imports stay
# `from tui import ...` (D14).
mkdir -p build
ln -sfn ../src build/tui

# W3.4 suspend harness (task W3.4, RT-061): SIGTSTP stops the whole
# process group, so the suspend sequence must run in an isolated child.
# tests/test_w34_suspend.mojo spawns this binary with
# POSIX_SPAWN_SETPGROUP, observes the stop with waitpid(WUNTRACED), and
# resumes it with SIGCONT.
# Sharding and parallelism (CI speed-up):
#   TUI_TEST_PART   all (default) | mojo (test_*.mojo only) | extras (pty,
#                   process-golden and charmtone checks only)
#   RWX_PARALLEL_INDEX / RWX_PARALLEL_TOTAL  run slice INDEX of TOTAL of the
#                   test files (files sorted by size, dealt round-robin, so
#                   the slow big files spread across shards)
#   TUI_TEST_JOBS   concurrent test files within this process (default:
#                   nproc); each file's output is buffered and printed whole.
part="${TUI_TEST_PART:-all}"
shard_index="${RWX_PARALLEL_INDEX:-0}"
shard_total="${RWX_PARALLEL_TOTAL:-1}"
jobs="${TUI_TEST_JOBS:-$(nproc 2>/dev/null || echo 2)}"
# A hung test file must fail in bounded time instead of eating the whole CI
# task timeout (a file that deadlocks in test_w31_program did exactly that).
file_timeout="${TUI_TEST_FILE_TIMEOUT:-300}"

ran=0
if [[ ${part} != "extras" ]]; then
	# W3.4 suspend harness (task W3.4, RT-061): SIGTSTP stops the whole
	# process group, so the suspend sequence must run in an isolated child.
	# tests/test_w34_suspend.mojo spawns this binary with
	# POSIX_SPAWN_SETPGROUP, observes the stop with waitpid(WUNTRACED), and
	# resumes it with SIGCONT.
	echo "==> mojo build -I build cmd/w34suspend/main.mojo -o build/w34suspend"
	mojo build -I build cmd/w34suspend/main.mojo -o build/w34suspend

	mapfile -t all_files < <(ls -S tests/test_*.mojo 2>/dev/null || true)
	my_files=()
	for i in "${!all_files[@]}"; do
		if [[ $((i % shard_total)) -eq ${shard_index} ]]; then
			my_files+=("${all_files[${i}]}")
		fi
	done
	ran=${#my_files[@]}
	echo "shard ${shard_index}/${shard_total}: ${ran} test file(s), ${jobs} job(s)"

	logdir="$(mktemp -d)"
	# xargs/background jobs replace stdin with /dev/null, which several tests
	# (program, exec) depend on; keep the caller's stdin on fd 3 and hand it
	# back to each test.
	exec 3<&0
	export file_timeout
	run_one() {
		local f="$1" log
		log="$2/$(basename "$1").log"
		local t0=${SECONDS}
		(
			echo "==> mojo run -I build -I . ${f}"
			timeout --kill-after=10 "${file_timeout}" mojo run -I build -I . "${f}" <&3
			rc=$?
			if [[ ${rc} -eq 124 ]]; then
				echo "TIMEOUT: ${f} exceeded ${file_timeout}s"
			fi
			exit "${rc}"
		) >"${log}" 2>&1 && rc=0 || rc=$?
		cat "${log}"
		# Per-file duration report (#378); informational only, never changes rc.
		local dt=$((SECONDS - t0)) slow=""
		if ((dt * 100 >= file_timeout * 60)); then
			slow=" SLOW: above 60% of the ${file_timeout}s timeout"
		fi
		echo "TIME: ${f} ${dt}s (rc=${rc})${slow}"
		return "${rc}"
	}
	export -f run_one
	if [[ ${#my_files[@]} -gt 0 ]]; then
		# shellcheck disable=SC2016
		printf '%s\0' "${my_files[@]}" |
			xargs -0 -n1 -P "${jobs}" -I{} bash -c 'run_one "$1" "$2"' _ {} "${logdir}"
	fi
fi

if [[ ${part} == "mojo" ]]; then
	echo "tui test suite: ${ran} file(s) run"
	exit 0
fi

# W1.1 pty lifecycle scenarios (raw/restore on a real controlling
# terminal, suspend/resume): a Python driver spawns the mojo child on a
# fresh pty per scenario (scripts/test-pty.py explains why these cannot
# run headlessly in-process).
if command -v python3 >/dev/null 2>&1 && [[ -f scripts/test-pty.py ]]; then
	ran=$((ran + 1))
	echo "==> python3 scripts/test-pty.py"
	python3 scripts/test-pty.py
fi

echo "tui test suite: ${ran} file(s) run"

# charmtone CLI (task W2.1): build and byte-compare css/scss/vim stdout against
# the committed goldens (decision D16; TONE-060, TONE-061). The palette guide
# (TONE-062) is deferred to elviskahoro/tui#74, blocked on tui.style.
echo "==> mojo build -I build cmd/charmtone/main.mojo -o build/charmtone"
mojo build -I build cmd/charmtone/main.mojo -o build/charmtone
for format in css scss vim; do
	echo "==> build/charmtone ${format} | cmp tests/goldens/tone/cli/${format}.golden"
	build/charmtone "${format}" | cmp - "tests/goldens/tone/cli/${format}.golden"
done
echo "charmtone golden checks: 3 format(s) compared"

# pflag process golden checks (task W5.9): FLG-134 (ExitOnError) and FLG-135
# (PanicOnError) exit inside FlagSet.parse, so they run as a subprocess through
# cmd/pflagproc against tests/goldens/pflag/process/*.json — exit code, stdout
# and stderr compared byte for byte. exit_custom_usage_* need a storable usage
# callback (W5.8 adaptation #1, returns with W5.10) and global_* need the
# process-global set (W5.11): both deferred, see
# docs/decisions/w5-9-pflag-parser.md.
echo "==> mojo build -I build cmd/pflagproc/main.mojo -o build/pflagproc"
mojo build -I build cmd/pflagproc/main.mojo -o build/pflagproc
python3 scripts/run_w59_process_goldens.py build/pflagproc
echo "pflag process golden checks: 8 file(s) compared"

# log fatal golden checks (LOG-013, LOG-175): Fatal exits the process, so each
# scenario runs as a subprocess through cmd/logproc against
# tests/goldens/log/fatal/*.json (stdout and exit code).
echo "==> mojo build -I build cmd/logproc/main.mojo -o build/logproc"
mojo build -I build cmd/logproc/main.mojo -o build/logproc
python3 scripts/run_log_process_goldens.py build/logproc
echo "log fatal golden checks: 5 scenario(s) compared"

# cobra process golden checks (task W5.12): the default-writers exec
# golden (deprecation notice to process stderr, run output to process
# stdout) and the COB-416 process-argv fallback run as subprocesses
# through cmd/cobraproc against
# tests/goldens/cobra/exec/deprecated/deprecated_cmd_default_writers.json
# — stdout and stderr compared byte for byte. The writers-set exec
# corpus (149 rows) and find corpus (49 rows) run in-process in
# tests/test_w512_cobra_core.mojo; rows needing W5.10 value kinds
# (exec/simple), W5.13-W5.15 behaviour, or DEVIATION hand assertions
# are listed in docs/decisions/w5-12-cobra-core.md.
echo "==> mojo build -I build cmd/cobraproc/main.mojo -o build/cobraproc"
mojo build -I build cmd/cobraproc/main.mojo -o build/cobraproc
python3 scripts/run_w512_process_goldens.py build/cobraproc
echo "cobra process golden checks: 2 mode(s) compared"

# CLI-025: fang build info from -D CHARM_VERSION / -D CHARM_COMMIT; the plain
# run of the same file (above) covers the no-define fallback.
echo "==> python3 scripts/run_cli025_defines.py"
python3 scripts/run_cli025_defines.py

# W3.5 panic/cleanup (RT-082, D7): the atexit tty-restore hook cannot be
# observed from inside a Mojo test process (a test cannot inspect termios
# after its own exit), so cmd/teaexit runs as a real subprocess under a
# fresh pty and scripts/run_w35_pty_checks.py asserts the hook restored
# the terminal (mirrors the W5.9 subprocess-golden pattern above).
echo "==> mojo build -I build cmd/teaexit/main.mojo -o build/teaexit"
mojo build -I build cmd/teaexit/main.mojo -o build/teaexit
python3 scripts/run_w35_pty_checks.py build/teaexit

# huh form run on a real tty: cmd/huhrun under a pty, driven by keystrokes
# (complete, then ctrl+c abort); the terminal must be restored both times.
echo "==> mojo build -I build cmd/huhrun/main.mojo -o build/huhrun"
mojo build -I build cmd/huhrun/main.mojo -o build/huhrun
python3 scripts/run_huh_pty_checks.py build/huhrun
