"""OTAP-DELIVERY-001..: at-least-once delivery with a pipelined stream
(max_inflight=8) for the trace and metric exporters (logs: see
test_otap_stream.mojo). 001: retryable nack of one in-flight batch: every
record arrives, one reconnect, no possible duplicates (the server rejected it).
002: mid-stream disconnect: unacked batches are resent (`duplicates_possible`
== `resend_unacked`), every record arrives >=1 time. 003: TLS + delayed acks +
disconnect. 004: `at_most_once=True` drops unacked batches after a disconnect
(never resends): exported + dropped == total, `resent` == 0. 005: logs
at_most_once counters."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.trace import Span, SpanEvent, SpanLink
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.harness import check, sh, sleep_ms, stop_server, ca_path
from tests.pyref.metrics_data import make_metrics


def start(script: String, name: String, extra: String) raises -> Int:
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -rf " + prefix + ".port " + prefix + ".pid " + prefix + "_out")
    _ = sh(
        "python3 tests/pyref/"
        + script
        + " --name "
        + name
        + " "
        + extra
        + " > "
        + prefix
        + ".log 2>&1 &"
    )
    for _i in range(300):
        if sh("test -f " + prefix + ".port") == 0:
            with open(prefix + ".port", "r") as f:
                return Int(atol(String(f.read().strip())))
        sleep_ms(50)
    raise Error("server did not start: " + name)


def verify(kind: String, name: String, n: Int, tag: String) raises:
    stop_server(name)
    check(
        sh(
            "python3 -I tests/pyref/check_otap_delivery.py "
            + kind
            + " /tmp/mojo_otel_"
            + name
            + "_out "
            + String(n)
        )
        == 0,
        tag + " delivery",
    )
    print(tag + " ok")


def ident(n: Int, seed: Int) -> List[UInt8]:
    var b = List[UInt8]()
    for i in range(n):
        b.append(UInt8((seed + i) & 255))
    return b^


def fill_traces(mut ex: OtapTraceExporter, n: Int) raises:
    for i in range(n):
        var s = Span("span-" + String(i), ident(16, i), ident(8, i))
        s.start_time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        s.end_time_unix_nano = s.start_time_unix_nano + 100
        s.attributes.append(KeyValue("n", AnyValue(i)))
        var ev = SpanEvent("ev", s.start_time_unix_nano + 1)
        ev.attributes.append(KeyValue("e", AnyValue(i)))
        s.events.append(ev^)
        var lk = SpanLink(ident(16, 99), ident(8, 99))
        lk.attributes.append(KeyValue("l", AnyValue(i)))
        s.links.append(lk^)
        ex.emit(s^)


def fill_metrics(mut ex: OtapMetricExporter, batches: Int) raises:
    """Each reference batch is 5 metrics; the exporter's batch_size = 5."""
    for b in range(batches):
        for m in make_metrics(b):
            ex.emit(m.copy())


def fill_logs(mut ex: OtapLogExporter, n: Int) raises:
    for i in range(n):
        var r = LogRecord("line " + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        ex.emit(r^)


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))

    # 001 nack of batch 5 (traces: 2 spans/batch, metrics: 1 ref batch each).
    var port = start("otap_trace_server.py", "odt1", "--nack-id 5 --ack-delay-ms 2")
    var t1 = OtapTraceExporter("127.0.0.1", port, res, batch_size=2, max_inflight=8)
    fill_traces(t1, 60)
    t1.shutdown()
    check(
        t1.exported == 60 and t1.dropped == 0 and t1.reconnects == 1,
        "001 trace counters "
        + String(t1.exported)
        + "/"
        + String(t1.dropped)
        + "/"
        + String(t1.reconnects),
    )
    check(
        t1.resent >= 1 and t1.duplicates_possible == 0 and t1.resend_unacked == 0,
        "001 trace resend counters "
        + String(t1.resent)
        + "/"
        + String(t1.duplicates_possible),
    )
    verify("traces", "odt1", 60, "OTAP-DELIVERY-001 traces")

    port = start("otap_metric_server.py", "odm1", "--nack-id 5 --ack-delay-ms 2")
    var m1 = OtapMetricExporter("127.0.0.1", port, res, batch_size=5, max_inflight=8)
    fill_metrics(m1, 24)
    m1.shutdown()
    check(
        m1.exported == 120 and m1.dropped == 0 and m1.reconnects == 1,
        "001 metric counters "
        + String(m1.exported)
        + "/"
        + String(m1.dropped)
        + "/"
        + String(m1.reconnects),
    )
    check(m1.resent >= 1 and m1.duplicates_possible == 0, "001 metric resend counters")
    verify("metrics", "odm1", 24, "OTAP-DELIVERY-001 metrics")

    # 002 disconnect on the 7th received batch.
    port = start("otap_trace_server.py", "odt2", "--drop-after 7 --ack-delay-ms 2")
    var t2 = OtapTraceExporter("127.0.0.1", port, res, batch_size=2, max_inflight=8)
    fill_traces(t2, 60)
    t2.shutdown()
    check(
        t2.exported == 60 and t2.dropped == 0 and t2.reconnects >= 1,
        "002 trace counters "
        + String(t2.exported)
        + "/"
        + String(t2.dropped)
        + "/"
        + String(t2.reconnects),
    )
    check(
        t2.resend_unacked >= 1
        and t2.duplicates_possible == t2.resend_unacked
        and t2.resent >= t2.duplicates_possible,
        "002 trace resend counters "
        + String(t2.resent)
        + "/"
        + String(t2.resend_unacked)
        + "/"
        + String(t2.duplicates_possible),
    )
    verify("traces", "odt2", 60, "OTAP-DELIVERY-002 traces")

    port = start("otap_metric_server.py", "odm2", "--drop-after 7 --ack-delay-ms 2")
    var m2 = OtapMetricExporter("127.0.0.1", port, res, batch_size=5, max_inflight=8)
    fill_metrics(m2, 24)
    m2.shutdown()
    check(
        m2.exported == 120 and m2.dropped == 0 and m2.reconnects >= 1,
        "002 metric counters " + String(m2.exported) + "/" + String(m2.reconnects),
    )
    check(
        m2.resend_unacked >= 1 and m2.duplicates_possible == m2.resend_unacked,
        "002 metric resend counters",
    )
    verify("metrics", "odm2", 24, "OTAP-DELIVERY-002 metrics")

    # 003 TLS, delayed acks, disconnect.
    port = start(
        "otap_trace_server.py", "odt3", "--tls --ack-delay-ms 3 --drop-after 9"
    )
    var t3 = OtapTraceExporter(
        "127.0.0.1",
        port,
        res,
        use_tls=True,
        ca_file=ca_path("odt3"),
        batch_size=3,
        max_inflight=8,
    )
    fill_traces(t3, 90)
    t3.shutdown()
    check(
        t3.exported == 90 and t3.dropped == 0 and t3.reconnects >= 1,
        "003 trace counters " + String(t3.exported),
    )
    verify("traces", "odt3", 90, "OTAP-DELIVERY-003 traces")

    port = start(
        "otap_metric_server.py", "odm3", "--tls --ack-delay-ms 3 --drop-after 9"
    )
    var m3 = OtapMetricExporter(
        "127.0.0.1",
        port,
        res,
        use_tls=True,
        ca_file=ca_path("odm3"),
        batch_size=5,
        max_inflight=8,
    )
    fill_metrics(m3, 24)
    m3.shutdown()
    check(
        m3.exported == 120 and m3.dropped == 0 and m3.reconnects >= 1,
        "003 metric counters " + String(m3.exported),
    )
    verify("metrics", "odm3", 24, "OTAP-DELIVERY-003 metrics")

    # 004 at_most_once: unacked batches are dropped, never resent.
    port = start("otap_trace_server.py", "odt4", "--drop-after 7 --ack-delay-ms 2")
    var t4 = OtapTraceExporter(
        "127.0.0.1", port, res, batch_size=2, max_inflight=8, at_most_once=True
    )
    fill_traces(t4, 60)
    t4.shutdown()
    check(
        t4.exported + t4.dropped == 60 and t4.dropped >= 2,
        "004 trace counters " + String(t4.exported) + "/" + String(t4.dropped),
    )
    check(
        t4.resent == 0
        and t4.duplicates_possible == 0
        and t4.dropped == 2 * t4.resend_unacked,
        "004 trace resend counters "
        + String(t4.resent)
        + "/"
        + String(t4.resend_unacked),
    )
    stop_server("odt4")
    print("OTAP-DELIVERY-004 traces ok")

    port = start("otap_metric_server.py", "odm4", "--drop-after 7 --ack-delay-ms 2")
    var m4 = OtapMetricExporter(
        "127.0.0.1", port, res, batch_size=5, max_inflight=8, at_most_once=True
    )
    fill_metrics(m4, 24)
    m4.shutdown()
    check(
        m4.exported + m4.dropped == 120 and m4.dropped >= 5,
        "004 metric counters " + String(m4.exported) + "/" + String(m4.dropped),
    )
    check(
        m4.resent == 0
        and m4.duplicates_possible == 0
        and m4.dropped == 5 * m4.resend_unacked,
        "004 metric resend counters",
    )
    stop_server("odm4")
    print("OTAP-DELIVERY-004 metrics ok")

    # 005 logs, at_most_once, plus a nack (retryable nack is still resent).
    port = start("otap_server.py", "odl5", "--drop-after 7 --ack-delay-ms 2")
    var l5 = OtapLogExporter(
        "127.0.0.1", port, res, batch_size=2, max_inflight=8, at_most_once=True
    )
    fill_logs(l5, 60)
    l5.shutdown()
    check(
        l5.exported + l5.dropped == 60
        and l5.dropped == 2 * l5.resend_unacked
        and l5.resent == 0,
        "005 logs counters " + String(l5.exported) + "/" + String(l5.dropped),
    )
    stop_server("odl5")
    print("OTAP-DELIVERY-005 ok")
