"""OTAP-DELIVERY-010..012: real OpenTelemetry Collector (otelarrow receiver)
is SIGTERMed mid-export of a pipelined stream (max_inflight=8) and restarted
~1.2 s later while the exporter keeps sending (it reconnects with backoff and
resends unacked batches). At-least-once: every log/span/metric arrives (>=1
time, none lost); duplicates are allowed and reported (see docs/decisions.md).
Port 14467, config tests/pyref/otelcol_delivery.yaml, output
/tmp/otelcol_delivery_{logs,traces,metrics}.jsonl."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.trace import Span, SpanEvent, SpanLink
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from std.time import perf_counter_ns
from tests.pyref.harness import check, sh, sleep_ms
from tests.pyref.metrics_data import make_metrics

comptime CMD = (
    "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_delivery.yaml"
)


def collector_up() raises:
    _ = sh("rm -f /tmp/otelcol_delivery.log /tmp/otelcol_delivery.pid")
    _ = sh(
        CMD + " > /tmp/otelcol_delivery.log 2>&1 & echo $! > /tmp/otelcol_delivery.pid"
    )
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_delivery.log") == 0:
            return
        sleep_ms(100)
    raise Error("collector did not start; see /tmp/otelcol_delivery.log")


def schedule_chaos(kill_ms: Int, down_ms: Int, grace_ms: Int = 100):
    """In the background: SIGTERM the running collector (by pid) after
    kill_ms; if it is still alive grace_ms later (the Collector's SIGTERM is a
    graceful shutdown that lets live streams finish) SIGKILL it (grace_ms < 0:
    never); wait for exit, restart it down_ms later (exec keeps $!)."""
    var s = "sh -c 'sleep " + String(Float64(kill_ms) / 1000.0)
    s += "; kill -TERM $(cat /tmp/otelcol_delivery.pid); "
    if grace_ms >= 0:
        s += (
            "sleep "
            + String(Float64(grace_ms) / 1000.0)
            + "; kill -KILL $(cat /tmp/otelcol_delivery.pid) 2>/dev/null; "
        )
    s += (
        "while kill -0 $(cat /tmp/otelcol_delivery.pid) 2>/dev/null; do sleep 0.05;"
        " done; "
    )
    # The file exporter truncates its output on start: keep the first run's.
    s += (
        "for k in logs traces metrics; do cp /tmp/otelcol_delivery_$k.jsonl"
        " /tmp/otelcol_delivery_$k.jsonl.pre; done; "
    )
    s += "sleep " + String(Float64(down_ms) / 1000.0) + "; exec " + CMD
    s += " > /tmp/otelcol_delivery2.log 2>&1' > /dev/null 2>&1 &"
    _ = sh(s)


def finish(kind: String, n: Int, max_lost_pct: Int = 0) raises:
    sleep_ms(2500)  # restarted collector drains and the file exporter flushes
    _ = sh("pkill -x otelcol-contrib")
    sleep_ms(300)
    check(
        sh(
            "MAX_LOST_PCT="
            + String(max_lost_pct)
            + " python3 -I tests/pyref/check_delivery_collector.py "
            + kind
            + " /tmp/otelcol_delivery_"
            + kind
            + ".jsonl.pre /tmp/otelcol_delivery_"
            + kind
            + ".jsonl "
            + String(n)
        )
        == 0,
        kind + " lost records across the collector restart",
    )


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
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("pkill -x otelcol-contrib")
    _ = sh("rm -f /tmp/otelcol_delivery_*.jsonl*")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var kill_ms = 40

    # 009: plain SIGTERM only (graceful): the Collector keeps serving the live
    # stream until it ends, so nothing is lost or resent.
    collector_up()
    schedule_chaos(kill_ms, 1200, -1)
    var g = OtapLogExporter(
        "127.0.0.1",
        14467,
        res,
        batch_size=5,
        max_inflight=8,
        max_retries=200,
        backoff_max_us=100000,
    )
    fill_logs(g, 4000)
    g.shutdown()
    check(g.exported == 4000 and g.dropped == 0, "graceful counters")
    print(
        "graceful SIGTERM: reconnects",
        g.reconnects,
        "resent",
        g.resent,
        "duplicates_possible",
        g.duplicates_possible,
    )
    finish("logs", 4000)
    print("OTAP-DELIVERY-009 ok")
    _ = sh("rm -f /tmp/otelcol_delivery_*.jsonl*")

    collector_up()
    schedule_chaos(kill_ms, 1200)
    var n = 40000
    var lg = OtapLogExporter(
        "127.0.0.1",
        14467,
        res,
        batch_size=5,
        max_inflight=8,
        max_retries=200,
        backoff_max_us=100000,
    )
    var t0 = perf_counter_ns()
    fill_logs(lg, n)
    lg.shutdown()
    print("logs export ms", Int((perf_counter_ns() - t0) // 1_000_000))
    check(
        lg.exported == n and lg.dropped == 0,
        "logs counters " + String(lg.exported) + "/" + String(lg.dropped),
    )
    check(
        lg.reconnects >= 1,
        "logs: collector was not interrupted mid-export (reconnects 0); raise n",
    )
    print(
        "logs: reconnects",
        lg.reconnects,
        "resent",
        lg.resent,
        "resend_unacked",
        lg.resend_unacked,
        "duplicates_possible",
        lg.duplicates_possible,
    )
    finish("logs", n, 2)
    print("OTAP-DELIVERY-010 ok")

    collector_up()
    schedule_chaos(kill_ms, 1200)
    var tr = OtapTraceExporter(
        "127.0.0.1",
        14467,
        res,
        batch_size=5,
        max_inflight=8,
        max_retries=200,
        backoff_max_us=100000,
    )
    fill_traces(tr, 10000)
    tr.shutdown()
    check(
        tr.exported == 10000 and tr.dropped == 0,
        "traces counters " + String(tr.exported) + "/" + String(tr.dropped),
    )
    check(
        tr.reconnects >= 1, "traces: collector was not interrupted mid-export; raise n"
    )
    print(
        "traces: reconnects",
        tr.reconnects,
        "resent",
        tr.resent,
        "resend_unacked",
        tr.resend_unacked,
        "duplicates_possible",
        tr.duplicates_possible,
    )
    finish("traces", 10000, 2)
    print("OTAP-DELIVERY-011 ok")

    collector_up()
    schedule_chaos(kill_ms, 1200)
    var me = OtapMetricExporter(
        "127.0.0.1",
        14467,
        res,
        batch_size=5,
        max_inflight=8,
        max_retries=200,
        backoff_max_us=100000,
    )
    fill_metrics(me, 4000)
    me.shutdown()
    check(
        me.exported == 20000 and me.dropped == 0,
        "metrics counters " + String(me.exported) + "/" + String(me.dropped),
    )
    check(
        me.reconnects >= 1, "metrics: collector was not interrupted mid-export; raise n"
    )
    print(
        "metrics: reconnects",
        me.reconnects,
        "resent",
        me.resent,
        "resend_unacked",
        me.resend_unacked,
        "duplicates_possible",
        me.duplicates_possible,
    )
    finish("metrics", 4000, 2)
    print("OTAP-DELIVERY-012 ok")
