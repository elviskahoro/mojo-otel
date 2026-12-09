"""OPAMP-301..: the opamp extension and SIGHUP with `service.workers: 2`: the
supervisor runs the agent and applies a new config by a rolling restart of the
workers (one at a time), rolling back when a worker cannot start it. Needs the
built binary (MOJO_OTELCOL_BIN). Ports 15046-15052."""

from std.sys import CompilationTarget
from tests.pyref.harness import check, file_exists, read_text, sh
from tests.pyref.opamp_harness import (
    col_log,
    col_signal,
    col_start,
    col_stop,
    collector_cfg,
    qok,
    qshow,
    qwait,
    remote_rx,
    serves,
    srv_start,
    srv_stop,
    wait_http,
    wait_http_gone,
    wait_log,
    wait_not_serves,
    wait_serves,
    write,
)

comptime APPLIED = "RemoteConfigStatuses_APPLIED"
comptime FAILED = "RemoteConfigStatuses_FAILED"


def count_workers(tag: String) -> Int:
    """Number of live worker processes of the collector with this tag's pid file."""
    _ = sh(
        "ps -eo ppid,args | awk -v p=$(cat /tmp/opamp_col_"
        + tag
        + ".pid) '$1 == p && /--worker-id/ {n++} END {print n+0}' > /tmp/opamp_workers_"
        + tag
        + ".n"
    )
    try:
        return Int(atol(read_text("/tmp/opamp_workers_" + tag + ".n").strip()))
    except:
        return -1


def worker_pids(tag: String) -> String:
    _ = sh(
        "ps -eo pid,ppid,args | awk -v p=$(cat /tmp/opamp_col_"
        + tag
        + ".pid) '$2 == p && /--worker-id/ {printf \"%s \", $1}' > /tmp/opamp_workers_"
        + tag
        + ".p"
    )
    try:
        return read_text("/tmp/opamp_workers_" + tag + ".p")
    except:
        return ""


def test_301_rolling_restart() raises:
    """OPAMP-301: remote config with workers=2: validated by the supervisor, workers restarted one by one, APPLIED reported.
    """
    var state = "/tmp/opamp_state_301"
    _ = sh("rm -rf " + state)
    var cfg = "/tmp/opamp_301.yaml"
    var remote = "/tmp/opamp_301.remote.yaml"
    _ = sh("rm -f " + remote)
    write(
        cfg,
        collector_cfg("ws://127.0.0.1:15046/v1/opamp", 15047, state, "", "", True, 2),
    )
    var log = srv_start("301", 15046, "--config-file " + remote)
    col_start(cfg, "301")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15047), "up: " + col_log("301"))
    check(
        qok(
            log,
            (
                'attr(msgs[0], "service.name") == "mojo-otelcol" and body(msgs[0]) is'
                " not None"
            ),
        ),
        "supervisor reports",
    )
    check(count_workers("301") == 2, "two workers")
    var before = worker_pids("301")
    write(remote, remote_rx("w", 15048))
    check(
        qwait(log, 'last_status.get("status") == "' + APPLIED + '"', 60),
        "APPLIED: " + col_log("301") + qshow(log, "statuses"),
    )
    check(wait_serves(15048) and serves(15047), "new and old receivers serve")
    check(count_workers("301") == 2, "still two workers")
    var after = worker_pids("301")
    check(before != after, "workers were replaced: " + before + " -> " + after)
    check(
        qok(log, '"otlp/w" in [body(m) for m in msgs if "effective_config" in m][-1]'),
        "effective config updated",
    )
    check(
        qok(
            log,
            (
                '"receiver:otlp/w" in [m for m in msgs if "health" in'
                ' m][-1]["health"]["component_health_map"]["pipeline:logs"]["component_health_map"]'
            ),
        ),
        "health updated",
    )
    # invalid: rejected by the supervisor before any worker is touched
    var pids_ok = worker_pids("301")
    write(remote, "service:\n  pipelines:\n    logs:\n      receivers: [nope]\n")
    check(
        qwait(
            log,
            'last_status.get("status") == "'
            + FAILED
            + '" and "nope" in last_status.get("error_message", "")',
        ),
        "invalid config FAILED: " + qshow(log, "last_status"),
    )
    check(worker_pids("301") == pids_ok, "workers untouched by a rejected config")
    check(serves(15047) and serves(15048), "still serving")
    # restart: the persisted remote config is used by the workers
    col_stop(cfg, "301")
    srv_stop(log)
    check(wait_not_serves(15048), "stopped")
    col_start(cfg, "301")
    check(
        wait_serves(15048, 40) and serves(15047),
        "persisted remote config applied at startup with workers: " + col_log("301"),
    )
    col_stop(cfg, "301")


def test_302_rollback() raises:
    """OPAMP-302: a worker that cannot bind the new port makes the roll fail: FAILED reported, old config running in every worker.
    """
    var state = "/tmp/opamp_state_302"
    _ = sh("rm -rf " + state)
    var cfg = "/tmp/opamp_302.yaml"
    var remote = "/tmp/opamp_302.remote.yaml"
    _ = sh("rm -f " + remote)
    write(
        cfg,
        collector_cfg("ws://127.0.0.1:15049/v1/opamp", 15050, state, "", "", True, 2),
    )
    _ = sh(
        "python3 -m http.server 15051 --bind 127.0.0.1 > /tmp/opamp_302.occupant.log"
        " 2>&1 & echo $! > /tmp/opamp_302.occupant.pid"
    )
    check(wait_http(15051), "occupant listening")
    var log = srv_start("302", 15049, "--config-file " + remote)
    col_start(cfg, "302")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15050), "up: " + col_log("302"))
    write(remote, remote_rx("busy", 15051))
    check(
        qwait(log, 'last_status.get("status") == "' + FAILED + '"', 60),
        "FAILED: " + col_log("302") + qshow(log, "statuses"),
    )
    check(wait_serves(15050), "old config serving after the failed roll")
    check(
        count_workers("302") == 2,
        "two workers after the rollback: " + String(count_workers("302")),
    )
    check(not file_exists(state + "/remote_config.yaml"), "failed config not persisted")
    check(("rolling restart failed" in col_log("302")), "logged")
    _ = sh("kill $(cat /tmp/opamp_302.occupant.pid) 2>/dev/null")
    col_stop(cfg, "302")
    srv_stop(log)


def test_303_sighup() raises:
    """OPAMP-303: SIGHUP to the supervisor reloads the file with a rolling restart; a broken file is refused.
    """
    var state = "/tmp/opamp_state_303"
    _ = sh("rm -rf " + state)
    var cfg = "/tmp/opamp_303.yaml"
    var base = collector_cfg(
        "ws://127.0.0.1:15052/v1/opamp", 15053, state, "", "", True, 2
    )
    write(cfg, base)
    var log = srv_start("303", 15052)
    col_start(cfg, "303")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15053), "up: " + col_log("303"))
    var edited = base.replace(
        "exporters:\n",
        (
            "  otlp/file:\n    protocols:\n      http:\n        endpoint:"
            " 127.0.0.1:15054\nexporters:\n"
        ),
    )
    edited += "    logs/b:\n      receivers: [otlp/file]\n      exporters: [nop]\n"
    write(cfg, edited)
    check(col_signal(cfg, "303", "HUP") == 0, "SIGHUP")
    check(wait_serves(15054, 40), "reloaded: " + col_log("303"))
    check(
        qwait(
            log, '"otlp/file" in [body(m) for m in msgs if "effective_config" in m][-1]'
        ),
        "new effective config reported",
    )
    write(cfg, "receivers: {}\nservice: {}\n")
    check(col_signal(cfg, "303", "HUP") == 0, "SIGHUP")
    check(
        wait_log("303", "keeping the running configuration", 40),
        "refusal logged: " + col_log("303"),
    )
    check(serves(15053) and serves(15054), "broken file refused")
    check(
        ("keeping the running configuration" in col_log("303")),
        "logged: " + col_log("303"),
    )
    col_stop(cfg, "303")
    srv_stop(log)


def main() raises:
    comptime if CompilationTarget.is_macos():
        print(
            "SKIP: --workers is Linux-only (SO_REUSEPORT does not load-balance on"
            " macOS)"
        )
        return
    if sh('test -n "$MOJO_OTELCOL_BIN"') != 0:
        print(
            "test_opamp_workers: skipped (needs MOJO_OTELCOL_BIN: workers need the"
            " built binary)"
        )
        return
    test_301_rolling_restart()
    test_302_rollback()
    test_303_sighup()
    print("test_opamp_workers: all passed")
