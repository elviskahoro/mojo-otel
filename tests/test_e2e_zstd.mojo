"""ZSTD-020..025: zstd gRPC compression against the REAL OpenTelemetry
Collector (tests/pyref/otelcol_zstd.yaml, ports 14570-14572).

Our OtapLogExporter / OtapMetricExporter / OtapTraceExporter send with
compression="zstd" (receiver 14570) and "zstdarrow5" (receiver 14571, the name
the Go otelarrow exporter itself uses); the otelarrow receiver decodes the
per-message zstd frames and the content is verified from its file exporter
(logs, metrics, traces). The receiver's replies (BatchStatus) come back zstd
compressed with the same codec and our client decodes them (exported counts).
ZSTD-025: a plain OTLP unary Export over the `otlp` receiver with
grpc-encoding zstd."""

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.otlp.proto_logs import encode_logs_request

from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.harness import check, sh, sleep_ms
from tests.pyref.metrics_data import make_metrics, make_rich_metrics
from tests.test_otap_traces import make_span


def make_log(i: Int) -> LogRecord:
    var r = LogRecord("hello " + String(i))
    r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
    r.severity_text = "INFO"
    r.attributes.append(KeyValue("n", AnyValue(i)))
    r.attributes.append(KeyValue("ok", AnyValue(True)))
    r.attributes.append(KeyValue("f", AnyValue(0.5 * Float64(i))))
    r.attributes.append(KeyValue("s", AnyValue("v" + String(i % 3))))
    var raw = List[UInt8]()
    raw.append(1)
    raw.append(255)
    r.attributes.append(KeyValue("y", AnyValue(raw^)))
    return r^


def send(codec: String, port: Int) raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var lx = OtapLogExporter("127.0.0.1", port, res, batch_size=4, compression=codec)
    for i in range(10):
        lx.emit(make_log(i))
    lx.shutdown()
    check(
        lx.exported == 10 and lx.dropped == 0 and lx.reconnects == 0,
        "logs counters " + codec,
    )

    var mx = OtapMetricExporter("127.0.0.1", port, res, batch_size=5, compression=codec)
    for b in range(3):
        for m in make_metrics(b):
            mx.emit(m.copy())
    for b in range(2):
        for m in make_rich_metrics(b):
            mx.emit(m.copy())
    mx.shutdown()
    check(
        mx.exported == 15 + 12 and mx.dropped == 0 and mx.reconnects == 0,
        "metrics counters " + codec,
    )

    var ra = Resource()
    ra.attributes.append(KeyValue("service.name", AnyValue("mojo-a")))
    ra.attributes.append(KeyValue("r.n", AnyValue(1)))
    var rb = Resource()
    rb.attributes.append(KeyValue("service.name", AnyValue("mojo-b")))
    rb.attributes.append(KeyValue("r.ok", AnyValue(True)))
    rb.attributes.append(KeyValue("r.f", AnyValue(2.5)))
    var tx = OtapTraceExporter("127.0.0.1", port, ra, batch_size=3, compression=codec)
    var gb = tx.add_group(rb, Scope("scope-b", "2.0"))
    for b in range(3):
        tx.emit(make_span(b * 3))
        tx.emit(make_span(b * 3 + 1))
        tx.emit_to(gb, make_span(b * 3 + 2))
    tx.shutdown()
    check(
        tx.exported == 9 and tx.dropped == 0 and tx.reconnects == 0,
        "traces counters " + codec,
    )


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_zstd_*.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_zstd.yaml >"
        " /tmp/otelcol_zstd.log 2>&1 & echo $! > /tmp/otelcol_zstd.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_zstd.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_zstd.log")
    try:
        send("zstd", 14570)  # ZSTD-020..022
        send("zstdarrow5", 14571)  # ZSTD-023..024

        # ZSTD-025: unary OTLP gRPC with grpc-encoding zstd
        var res = Resource()
        res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
        var g = LogGroup(res^, Scope("mojo-otel", "0"))
        for i in range(10):
            g.records.append(make_log(i))
        var gs = List[LogGroup]()
        gs.append(g^)
        var body = encode_logs_request(gs)
        var ch = GrpcChannel("127.0.0.1", 14572, compression="zstd")
        ch.start_call("/opentelemetry.proto.collector.logs.v1.LogsService/Export")
        ch.send_message(Span(body), end=True)
        var o = List[UInt8]()
        _ = ch.recv_message(o)
        _ = ch.recv_message(o)  # end of stream: trailers
        check(
            ch.status_code == 0,
            "ZSTD-025 unary status " + String(ch.status_code) + " " + ch.status_message,
        )
        ch.close()
    except e:
        _ = sh("pkill -x otelcol-contrib")
        raise e^
    sleep_ms(1500)
    var rc = 0
    for k in ["z", "a"]:
        var kk = String(k)
        if (
            sh(
                "python3 -I tests/pyref/check_collector_out.py /tmp/otelcol_zstd_logs_"
                + kk
                + ".jsonl 10"
            )
            != 0
        ):
            rc += 1
        if (
            sh(
                "python3 -I tests/pyref/check_otap_metrics_collector.py"
                " /tmp/otelcol_zstd_metrics_"
                + kk
                + ".jsonl 3 2"
            )
            != 0
        ):
            rc += 1
        if (
            sh(
                "python3 -I tests/pyref/check_otap_traces_collector.py"
                " /tmp/otelcol_zstd_traces_"
                + kk
                + ".jsonl 3"
            )
            != 0
        ):
            rc += 1
    if (
        sh(
            "python3 -I tests/pyref/check_collector_out.py"
            " /tmp/otelcol_zstd_unary.jsonl 10"
        )
        != 0
    ):
        rc += 1
    _ = sh("kill $(cat /tmp/otelcol_zstd.pid) 2>/dev/null")
    check(
        rc == 0,
        "collector output mismatch ("
        + String(rc)
        + " failures); see /tmp/otelcol_zstd.log",
    )
    print("ZSTD-020..025 ok")
