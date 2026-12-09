"""Helpers to run the collector binary (or `mojo run`) as a process in tests."""

from tests.pyref.harness import sh, sleep_ms


def use_binary() -> Bool:
    """The built binary is used when MOJO_OTELCOL_BIN is set (sandbox/CI)."""
    return sh('test -n "$MOJO_OTELCOL_BIN"') == 0


def _closefds() -> String:
    """Bash snippet for a background child: it must not inherit the parent's
    extra fds (the `mojo run` crashpad socket is fd 250: a collector that outlives
    the test keeps `modular-crashpad-handler`, and with it the task's stdout
    pipe, alive). Runs in the child only; needs bash (fds > 9 in redirections)."""
    return (
        'for fd in $(ls /dev/fd/ 2>/dev/null); do if [ $fd -gt 2 ]; then eval "exec'
        ' $fd>&-"; fi; done 2>/dev/null; '
    )


def collector_cmd(cfg: String, log: String, pid: String) -> String:
    if use_binary():
        return (
            "bash -c '"
            + _closefds()
            + "exec $MOJO_OTELCOL_BIN --config "
            + cfg
            + " --stats' > "
            + log
            + " 2>&1 & echo $! > "
            + pid
        )
    return (
        "pixi run mojo run -I build -I . cmd/mojo-otelcol/main.mojo --config "
        + cfg
        + " --stats > "
        + log
        + " 2>&1 & echo $! > "
        + pid
    )


def signal_collector(cfg: String, pid: String, sig: String) -> Int:
    """Signal by pid (`pgrep -f` finds the wrapper and the JIT process when the
    binary is not used)."""
    if use_binary():
        return sh("kill -" + sig + " $(cat " + pid + ")")
    return sh("kill -" + sig + " $(pgrep -f 'main.mojo --config " + cfg + "')")


def collector_alive(cfg: String, pid: String) -> Bool:
    if use_binary():
        return sh("kill -0 $(cat " + pid + ") 2>/dev/null") == 0
    return sh("pgrep -f 'main.mojo --config " + cfg + "' > /dev/null") == 0


def wait_health(port: Int) -> Bool:
    for _i in range(300):
        if (
            sh(
                "curl -s -o /dev/null -w '%{http_code}' --noproxy '*' http://127.0.0.1:"
                + String(port)
                + "/ | grep -q 200"
            )
            == 0
        ):
            return True
        sleep_ms(1000)
    return False
