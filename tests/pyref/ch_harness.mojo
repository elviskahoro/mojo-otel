"""ClickHouse test harness: start/stop a real single-binary server."""

from std.os import getenv
from tests.pyref.harness import check, sh, sleep_ms

comptime CH_HTTP = 18123
comptime CH_TCP = 19000
comptime CH_DIR = "/tmp/mo_ch"


def start_clickhouse() raises:
    """Download (once) and start `clickhouse server` on 18123/19000 with a
    fresh temp data dir; waits until it answers."""
    check(sh("bash scripts/fetch_clickhouse.sh") == 0, "fetch clickhouse")
    if (
        getenv("CH_REUSE") == "1"
        and sh("curl -sf 'http://127.0.0.1:" + String(CH_HTTP) + "/ping' >/dev/null")
        == 0
    ):
        return  # developer convenience: keep using a running server
    _ = sh("pkill -x clickhouse; sleep 1")
    _ = sh("rm -rf " + CH_DIR + " && mkdir -p " + CH_DIR + "/data")
    # Run from CH_DIR (ClickHouse writes access/ and preprocessed_configs/ into its
    # working directory, which must not be the repo root); `exec` in a subshell
    # keeps $! equal to the server's own pid.
    var cmd = (
        '( CH_BIN="$PWD/build/clickhouse/clickhouse"; cd '
        + CH_DIR
        + ' && exec "$CH_BIN" server -- --path='
        + CH_DIR
        + "/data/"
        + " --http_port="
        + String(CH_HTTP)
        + " --tcp_port="
        + String(CH_TCP)
        + " --listen_host=127.0.0.1 --logger.console=0 --logger.log="
        + CH_DIR
        + "/ch.log --logger.errorlog="
        + CH_DIR
        + "/err.log"
        + " ) > "
        + CH_DIR
        + "/out.log 2>&1 & echo $! > "
        + CH_DIR
        + "/pid"
    )
    _ = sh(cmd)
    var up = False
    for _i in range(600):
        if (
            sh("curl -sf 'http://127.0.0.1:" + String(CH_HTTP) + "/ping' >/dev/null")
            == 0
        ):
            up = True
            break
        sleep_ms(100)
    check(up, "clickhouse did not start; see " + CH_DIR + "/out.log")


def stop_clickhouse():
    if getenv("CH_REUSE") == "1":
        return
    _ = sh("kill $(cat " + CH_DIR + "/pid) 2>/dev/null")
    sleep_ms(500)
