"""Helpers for the OpAMP end-to-end tests: start/stop tests/pyref/opamp_server.py,
query its log, write collector configs, probe receiver ports."""

from tests.pyref.harness import check, file_exists, read_text, sh, sleep_ms
from tests.pyref.colproc import collector_alive, collector_cmd, signal_collector


def srv_start(
    tag: String, port: Int, extra: String = "", fresh: Bool = True
) raises -> String:
    """Start the reference OpAMP server; returns the log path."""
    var log = "/tmp/opamp_" + tag + ".jsonl"
    if fresh:
        _ = sh("rm -f " + log + " " + log + ".fullstate")
    _ = sh("rm -f " + log + ".ready")
    _ = sh(
        "python3 tests/pyref/opamp_server.py --port "
        + String(port)
        + " --log "
        + log
        + " --max-secs 280 "
        + extra
        + " > "
        + log
        + ".out 2>&1 &"
    )
    for _i in range(100):
        if file_exists(log + ".ready"):
            return log
        sleep_ms(100)
    raise Error("opamp server " + tag + " did not start: " + read_text(log + ".out"))


def srv_stop(log: String):
    _ = sh("kill $(cat " + log + ".ready) 2>/dev/null; rm -f " + log + ".ready")
    sleep_ms(300)


def qwait(log: String, cond: String, secs: Int = 30) -> Bool:
    """Wait until the python expression `cond` over the log holds (see opamp_log.py)."""
    return (
        sh(
            "python3 tests/pyref/opamp_log.py "
            + log
            + " wait '"
            + cond
            + "' "
            + String(secs)
        )
        == 0
    )


def qok(log: String, expr: String) -> Bool:
    return (
        sh(
            "python3 tests/pyref/opamp_log.py "
            + log
            + " eval '"
            + expr
            + "' > /dev/null"
        )
        == 0
    )


def qshow(log: String, expr: String) -> String:
    _ = sh(
        "python3 tests/pyref/opamp_log.py "
        + log
        + " eval '"
        + expr
        + "' > "
        + log
        + ".q 2>&1"
    )
    try:
        return read_text(log + ".q")
    except:
        return ""


def transport_key(endpoint: String) -> String:
    return "ws" if endpoint.startswith("ws") else "http"


def collector_cfg(
    endpoint: String,
    rx_port: Int,
    state_dir: String,
    transport_extra: String = "",
    ext_extra: String = "",
    accept: Bool = True,
    workers: Int = 1,
) -> String:
    """A collector config with one OTLP/HTTP receiver and the opamp extension."""
    var c = (
        String(
            "receivers:\n  otlp:\n    protocols:\n      http:\n        endpoint:"
            " 127.0.0.1:"
        )
        + String(rx_port)
        + "\n"
    )
    c += (
        "exporters:\n  nop:\nextensions:\n  opamp:\n    server:\n      "
        + transport_key(endpoint)
        + ":\n"
    )
    c += "        endpoint: " + endpoint + "\n" + transport_extra
    c += "    state_dir: " + state_dir + "\n"
    c += "    heartbeat_interval: 1s\n"
    c += "    backoff:\n      initial_interval: 200ms\n      max_interval: 1s\n"
    if accept:
        c += (
            "    capabilities:\n      accepts_remote_config: true\n     "
            " reports_remote_config: true\n"
        )
    c += ext_extra
    c += "service:\n"
    if workers > 1:
        c += "  workers: " + String(workers) + "\n"
    c += (
        "  extensions: [opamp]\n  pipelines:\n    logs:\n      receivers: [otlp]\n     "
        " exporters: [nop]\n"
    )
    return c^


def remote_rx(name: String, port: Int, also: String = "otlp") -> String:
    """A remote config body adding OTLP/HTTP receiver `otlp/<name>` on `port` to the logs pipeline.
    """
    return (
        "receivers:\n  otlp/"
        + name
        + ":\n    protocols:\n      http:\n        endpoint: 127.0.0.1:"
        + String(port)
        + "\nservice:\n  pipelines:\n    logs:\n      receivers: ["
        + also
        + ", otlp/"
        + name
        + "]\n"
    )


def write(path: String, text: String) raises:
    """Atomic: a reader (collector, reference server) never sees a torn file."""
    with open(path + ".tmp", "w") as f:
        f.write(text)
    _ = sh("mv -f " + path + ".tmp " + path)


def serves(port: Int) -> Bool:
    return (
        sh(
            "curl -s -o /dev/null -w '%{http_code}' --noproxy '*' -X POST -H"
            " 'content-type: application/json' "
            + "-d '{\"resourceLogs\":[]}' http://127.0.0.1:"
            + String(port)
            + "/v1/logs | grep -q 200"
        )
        == 0
    )


def wait_serves(port: Int, secs: Int = 30) -> Bool:
    for _i in range(secs * 10):
        if serves(port):
            return True
        sleep_ms(100)
    return False


def wait_not_serves(port: Int, secs: Int = 30) -> Bool:
    for _i in range(secs * 10):
        if not serves(port):
            return True
        sleep_ms(100)
    return False


def col_start(cfg: String, tag: String):
    _ = sh("rm -f /tmp/opamp_col_" + tag + ".log")
    _ = sh(
        collector_cmd(
            cfg, "/tmp/opamp_col_" + tag + ".log", "/tmp/opamp_col_" + tag + ".pid"
        )
    )


def col_signal(cfg: String, tag: String, sig: String) -> Int:
    return signal_collector(cfg, "/tmp/opamp_col_" + tag + ".pid", sig)


def col_stop(cfg: String, tag: String) raises:
    """SIGTERM and wait for exit (SIGKILL after 20 s)."""
    var pid = "/tmp/opamp_col_" + tag + ".pid"
    _ = signal_collector(cfg, pid, "TERM")
    for _i in range(200):
        if not collector_alive(cfg, pid):
            return
        sleep_ms(100)
    _ = signal_collector(cfg, pid, "KILL")


def col_log(tag: String) -> String:
    try:
        return read_text("/tmp/opamp_col_" + tag + ".log")
    except:
        return ""


def wait_log(tag: String, text: String, secs: Int = 30) -> Bool:
    """Poll the collector's output until it contains `text`."""
    for _i in range(secs * 10):
        if text in col_log(tag):
            return True
        sleep_ms(100)
    return False


def http_up(port: Int) -> Bool:
    return (
        sh("curl -s -o /dev/null --noproxy '*' http://127.0.0.1:" + String(port) + "/")
        == 0
    )


def wait_http(port: Int, secs: Int = 30) -> Bool:
    """A plain HTTP listener (python http.server) answers on `port`."""
    for _i in range(secs * 10):
        if http_up(port):
            return True
        sleep_ms(100)
    return False


def wait_http_gone(port: Int, secs: Int = 30) -> Bool:
    for _i in range(secs * 10):
        if not http_up(port):
            return True
        sleep_ms(100)
    return False
