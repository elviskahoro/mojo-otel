"""COL-900..COL-909: the `otelarrow` exporter options.

COL-900 (comp none|gzip|zstd) mojo-otelcol with num_streams 2, prioritizer
leastloaded, headers and basic auth -> the REAL collector's otelarrow
receiver: content equals our own file exporter's output; COL-901 server
without Arrow (UNIMPLEMENTED): downgrade to unary OTLP gRPC with exact item
counts and the headers / Authorization metadata; COL-902 disable_downgrade
true delivers nothing; COL-903 max_stream_lifetime rotates streams and every
old stream ends with a clean half-close; COL-904 config validation.
Needs MOJO_OTELCOL_BIN. Ports 14950-14959."""

from mojo_otel.collector.receivers import _gen_logs, _gen_metrics, _gen_spans
from mojo_otel.http.client import post
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.otlp.proto_metrics import encode_metrics_request
from mojo_otel.otlp.proto_traces import encode_traces_request
from tests.pyref.colproc import collector_cmd, signal_collector, use_binary
from tests.pyref.harness import check, sh, sleep_ms

comptime PY = ".pixi/envs/default/bin/python3 "


def write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def ours(target: Int, extra: String, arrow: String, ext: Bool) -> String:
    var s = (
        "receivers:\n  otlp:\n    protocols:\n      http:\n        endpoint:"
        " 127.0.0.1:14951\n"
    )
    s += (
        "exporters:\n  otelarrow:\n    endpoint: 127.0.0.1:"
        + String(target)
        + "\n    tls:\n      insecure: true\n"
    )
    s += "    headers:\n      x-test: hv\n" + extra
    s += "    arrow:\n" + arrow
    s += (
        "    sending_queue:\n      enabled: false\n    retry_on_failure:\n     "
        " enabled: false\n"
    )
    s += "  file:\n    path: /tmp/col9_ours.jsonl\n"
    if ext:
        s += (
            "extensions:\n  basicauth/c:\n    client_auth:\n      username: u\n     "
            " password: p\n"
        )
    s += "service:\n"
    if ext:
        s += "  extensions: [basicauth/c]\n"
    s += (
        "  pipelines:\n    logs: {receivers: [otlp], exporters: [otelarrow, file]}\n   "
        " traces: {receivers: [otlp], exporters: [otelarrow, file]}\n    metrics:"
        " {receivers: [otlp], exporters: [otelarrow, file]}\n"
    )
    return s


def wait_http() -> Bool:
    for _i in range(100):
        if (
            sh(
                "curl -s -o /dev/null --noproxy '*' -X POST -d ''"
                " http://127.0.0.1:14951/v1/logs"
            )
            == 0
        ):
            return True
        sleep_ms(100)
    return False


def feed(n: Int) raises:
    var lb = encode_logs_request(_gen_logs(0, n).logs)
    var tb = encode_traces_request(_gen_spans(0, n).spans)
    var mb = encode_metrics_request(_gen_metrics(0, n).metrics)
    check(
        post(
            "http://127.0.0.1:14951/v1/logs", Span(lb), "application/x-protobuf"
        ).status
        == 200,
        "feed logs",
    )
    check(
        post(
            "http://127.0.0.1:14951/v1/traces", Span(tb), "application/x-protobuf"
        ).status
        == 200,
        "feed traces",
    )
    check(
        post(
            "http://127.0.0.1:14951/v1/metrics", Span(mb), "application/x-protobuf"
        ).status
        == 200,
        "feed metrics",
    )


def start_ours(cfg: String) raises:
    check(
        sh(collector_cmd(cfg, "/tmp/col9_ours.log", "/tmp/col9_ours.pid")) == 0,
        "start ours",
    )
    check(wait_http(), "our collector did not listen")


def stop_ours(cfg: String):
    _ = signal_collector(cfg, "/tmp/col9_ours.pid", "TERM")
    sleep_ms(1000)


def start_server(mode: String) raises:
    _ = sh("rm -f /tmp/col9_events")
    check(
        sh(
            PY
            + "tests/pyref/col9_server.py 14952 /tmp/col9_events "
            + mode
            + " > /tmp/col9_srv.log 2>&1 & echo $! > /tmp/col9_srv.pid"
        )
        == 0,
        "server",
    )
    for _i in range(100):
        if (
            sh(
                'python3 -c "import'
                " socket;socket.create_connection(('127.0.0.1',14952),1)\" 2>/dev/null"
            )
            == 0
        ):
            return
        sleep_ms(100)


def stop_server():
    _ = sh("kill $(cat /tmp/col9_srv.pid) 2>/dev/null")
    sleep_ms(300)


def main() raises:
    check(use_binary(), "COL-900 needs MOJO_OTELCOL_BIN")
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    var c = "/tmp/col9.yaml"

    # ---- COL-900 against the real otelarrow receiver ----
    for comp in ["none", "gzip", "zstd"]:
        _ = sh("rm -f /tmp/col9_real.jsonl /tmp/col9_ours.jsonl")
        check(
            sh(
                "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_col9.yaml >"
                " /tmp/col9_real.log 2>&1 & echo $! > /tmp/col9_real.pid"
            )
            == 0,
            "start real",
        )
        var up = False
        for _i in range(100):
            if sh("grep -q 'Everything is ready' /tmp/col9_real.log") == 0:
                up = True
                break
            sleep_ms(100)
        check(up, "real collector did not start")
        write(
            c,
            ours(
                14950,
                "    compression: "
                + comp
                + "\n    timeout: 10s\n    auth:\n      authenticator: basicauth/c\n",
                (
                    "      num_streams: 2\n      prioritizer: leastloaded\n     "
                    " disable_downgrade: true\n      max_stream_lifetime: 5s\n"
                ),
                True,
            ),
        )
        start_ours(c)
        feed(12)
        feed(7)
        feed(5)
        sleep_ms(2500)
        stop_ours(c)
        _ = sh("kill $(cat /tmp/col9_real.pid) 2>/dev/null")
        sleep_ms(500)
        check(
            sh(
                "python3 -I tests/pyref/check_col_pair.py /tmp/col9_ours.jsonl"
                " /tmp/col9_real.jsonl"
            )
            == 0,
            "COL-900 content differs from the real receiver output (" + comp + ")",
        )
        print("COL-900 " + comp + " ok")

    # ---- COL-901 downgrade, COL-902 disable_downgrade ----
    start_server("plain")
    write(
        c,
        ours(
            14952,
            "    auth:\n      authenticator: basicauth/c\n",
            "      num_streams: 1\n",
            True,
        ),
    )
    start_ours(c)
    feed(6)
    sleep_ms(1500)
    stop_ours(c)
    check(
        sh("grep -c '^unary logs 6 md=hv|Basic dTpw$' /tmp/col9_events | grep -qx 1")
        == 0,
        "COL-901 unary logs with metadata",
    )
    check(
        sh("grep -q '^unary traces 6 md=hv|Basic dTpw$' /tmp/col9_events") == 0,
        "COL-901 unary traces",
    )
    check(
        sh("grep -q '^unary metrics ' /tmp/col9_events") == 0, "COL-901 unary metrics"
    )
    print("COL-901 ok")
    sleep_ms(200)
    _ = sh("rm -f /tmp/col9_events")
    write(c, ours(14952, "", "      disable_downgrade: true\n", False))
    start_ours(c)
    feed(3)
    sleep_ms(1000)
    stop_ours(c)
    check(
        sh("test ! -s /tmp/col9_events") == 0,
        "COL-902 nothing delivered when downgrade is disabled",
    )
    print("COL-902 ok")
    stop_server()

    # ---- COL-903 stream lifetime rotation, graceful close ----
    start_server("arrow")
    write(c, ours(14952, "", "      max_stream_lifetime: 400ms\n", False))
    start_ours(c)
    for _i in range(4):
        feed(2)
        sleep_ms(700)
    stop_ours(c)
    for _i in range(100):  # bounded wait for the server to log the final ends
        if (
            sh(
                "test $(grep -c '^open logs' /tmp/col9_events) -eq $(grep -c '^end"
                " logs' /tmp/col9_events)"
            )
            == 0
        ):
            break
        sleep_ms(100)
    check(
        sh("test $(grep -c '^open logs md=hv|' /tmp/col9_events) -ge 3") == 0,
        "COL-903 streams rotated",
    )
    check(
        sh("test $(grep -c '^end logs' /tmp/col9_events) -ge 3") == 0,
        "COL-903 old streams ended cleanly",
    )
    check(
        sh(
            "test $(grep -c '^open logs' /tmp/col9_events) -eq $(grep -c '^end logs'"
            " /tmp/col9_events)"
        )
        == 0,
        "COL-903 every stream ended cleanly (incl. shutdown)",
    )
    print("COL-903 ok")
    stop_server()

    # ---- COL-904 validation ----
    for bad in ["      prioritizer: nope\n", "      num_streams: 0\n"]:
        write(c, ours(14952, "", bad, False))
        check(
            sh(
                "$MOJO_OTELCOL_BIN validate --config "
                + c
                + " > /tmp/col9_v.log 2>&1; test $? -ne 0"
            )
            == 0,
            "COL-904 rejects " + bad,
        )
    write(c, ours(14952, "    compression: lz4\n", "      num_streams: 1\n", False))
    check(
        sh(
            "$MOJO_OTELCOL_BIN validate --config "
            + c
            + " > /tmp/col9_v.log 2>&1; test $? -ne 0"
        )
        == 0,
        "COL-904 rejects compression",
    )
    print("COL-900..904 ok")
