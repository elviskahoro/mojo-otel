"""E2E-SCOPES-001 (OTAP-GROUP-010..014, OTAP-EMPTY-010, OTAP-TRACE-020,
OTAP-SPLIT-010): the real OpenTelemetry Collector (otelarrow receiver) decodes
logs, traces and metrics sent with several resources and scopes per batch,
scope attributes, schema URLs, empty AnyValues, optional span columns that
appear mid-stream, per-tracer / per-meter scopes through the SDK, dropped
counts, and 70,000 spans split over two batches. The expected OTLP/JSON is
produced by our own encoders from the same data; the checker compares it with
the Collector's JSON ignoring group order and kvlist order."""

from std.memory import ArcPointer
from mojo_otel.arrow.testing import write_file
from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.sdk.meter import MeterProvider, MetricExporter, MetricReader, NoCallbacks
from mojo_otel.sdk.metrics import (
    Metric,
    MetricGroup,
    NumberDataPoint,
    HistogramDataPoint,
)
from mojo_otel.sdk.trace import Span, SpanGroup, SpanKind
from mojo_otel.sdk.tracer import SpanExporter, SpanLimits, TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope, LogGroup
from tests.pyref.harness import check, sh, sleep_ms

comptime PORT = 14427


def res(name: String, extra: Bool = False) -> Resource:
    var r = Resource()
    r.attributes.append(KeyValue("service.name", AnyValue(name)))
    if extra:
        r.attributes.append(KeyValue("r.n", AnyValue(7)))
        r.attributes.append(KeyValue("r.f", AnyValue(2.5)))
    return r^


def scope(name: String, ver: String, attrs: Bool) -> Scope:
    var s = Scope(name, ver)
    if attrs:
        s.attributes.append(KeyValue("sa", AnyValue(1)))
        s.attributes.append(KeyValue("sb", AnyValue("x" + name)))
        var m = AnyValue.map()
        m.put("inner", AnyValue.empty())
        m.put("flag", AnyValue(True))
        s.attributes.append(KeyValue("sm", m.copy()))
    return s^


def mk_span(k: Int) -> Span:
    var t = List[UInt8]()
    var s = List[UInt8]()
    for i in range(16):
        t.append(UInt8((k + i + 1) & 255))
    for i in range(8):
        s.append(UInt8(((k >> 8) + i + 1) & 255) if i < 4 else UInt8((k + i) & 255))
    var sp = Span("s" + String(k), t^, s^, SpanKind.SERVER)
    sp.start_time_unix_nano = UInt64(1_700_000_000_000_000_000 + k * 1000)
    sp.end_time_unix_nano = UInt64(1_700_000_000_000_000_000 + k * 1000 + 500)
    return sp^


def put(path: String, text: String) raises:
    write_file(path, List[UInt8](text.as_bytes()))


def logs_part() raises -> String:
    var ex = OtapLogExporter("127.0.0.1", PORT, res("logs-a", True), batch_size=1000)
    var g1 = ex.add_group(res("logs-b"), scope("lib.b", "2", True))
    var g2 = ex.add_group(res("logs-a", True), scope("lib.c", "3", True))
    ex.groups[g2].scope.attributes.append(KeyValue("empty", AnyValue.empty()))
    var exp = String()
    for batch in range(2):
        var n = 0
        for g in range(3):
            for i in range(3 if g != 1 else 2):
                var r = LogRecord(
                    "b" + String(batch) + "g" + String(g) + "r" + String(i)
                )
                r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + n)
                r.severity_text = "INFO"
                r.attributes.append(KeyValue("k", AnyValue(g)))
                # same empty attribute on several rows: quasi-delta must not break
                r.attributes.append(KeyValue("e", AnyValue.empty()))
                if g == 2 and i == 0:
                    r.set_body(AnyValue.empty())
                if g == 0 and i == 1:
                    var arr = AnyValue.array()
                    arr.append(AnyValue.empty())
                    arr.append(AnyValue(-9223372036854775807 - 1))
                    arr.append(AnyValue(9223372036854775807))
                    var m = AnyValue.map()
                    m.put("n", AnyValue.empty())
                    arr.append(m.copy())
                    r.set_body(arr)
                    r.attributes.append(
                        KeyValue("u", AnyValue.from_u64(UInt64(18446744073709551615)))
                    )
                ex.emit_to(g, r^)
                n += 1
        exp += encode_log_groups(ex.groups) + "\n"
        ex.flush()
    ex.shutdown()
    check(ex.exported == 16 and ex.dropped == 0, "logs exported")
    _ = g1
    return exp^


def traces_part() raises -> String:
    var ex = OtapTraceExporter(
        "127.0.0.1", PORT, res("traces-a", True), batch_size=1000
    )
    var g1 = ex.add_group(res("traces-b"), scope("lib.b", "2", True))
    var g2 = ex.add_group(res("traces-a", True), scope("lib.c", "3", True))
    var exp = String()
    var k = 0
    for batch in range(4):
        if batch == 1:
            # optional columns appear mid-stream (schema change)
            ex.groups[g1].resource.schema_url = "https://example.com/res"
            ex.groups[g2].scope.schema_url = "https://example.com/scope"
            ex.groups[g2].scope.dropped_attributes_count = 3
            ex.groups[g1].resource.dropped_attributes_count = 2
        for g in range(3):
            for i in range(3 if g != 1 else 2):
                var sp = mk_span(k)
                sp.attributes.append(KeyValue("e", AnyValue.empty()))
                sp.attributes.append(KeyValue("n", AnyValue(k)))
                if batch >= 1 and i == 0:
                    sp.dropped_attributes_count = 1 + k % 3
                    sp.dropped_events_count = 2
                    sp.dropped_links_count = 3 if g == 2 else 0
                    sp.flags = UInt32(256) if g == 1 else UInt32(0)
                ex.emit_to(g, sp^)
                k += 1
        exp += encode_trace_groups(ex.groups) + "\n"
        ex.flush()
    ex.shutdown()
    check(ex.exported == k and ex.dropped == 0, "traces exported")
    return exp^


struct SpanTee(Movable, SpanExporter):
    var inner: OtapTraceExporter
    var seen: ArcPointer[List[Span]]

    def __init__(out self, var inner: OtapTraceExporter, seen: ArcPointer[List[Span]]):
        self.inner = inner^
        self.seen = seen

    def emit(mut self, var span: Span) raises:
        self.seen[].append(span.copy())
        self.inner.emit(span^)

    def flush(mut self) raises:
        self.inner.flush()

    def shutdown(mut self) raises:
        self.inner.shutdown()


def sdk_traces_part() raises -> String:
    var r = res("sdk-traces")
    var seen = ArcPointer(List[Span]())
    var provider = TracerProvider(
        SpanTee(OtapTraceExporter("127.0.0.1", PORT, r), seen),
        limits=SpanLimits(max_attributes=1, max_events=1, max_links=1),
        batch_size=100,
    )
    var ta = provider.tracer("sdk.lib.a", "1.0")
    var tb = provider.tracer("sdk.lib.b")
    for i in range(3):
        var s = ta.start_span("a" + String(i), SpanKind.CLIENT)
        s.set_attribute("x", i)
        s.set_attribute("y", "dropped")
        s.set_attribute("z", "dropped")
        s.add_event("ev1")
        s.add_event("ev2")
        var sb = tb.start_span("b" + String(i))
        sb.set_attribute("only", True)
        sb.end()
        s.end()
    provider.shutdown()
    check(provider.dropped_attributes() == 6, "dropped attrs tracked")
    var groups = List[SpanGroup]()
    groups.append(SpanGroup(r, Scope("sdk.lib.a", "1.0")))
    groups.append(SpanGroup(r, Scope("sdk.lib.b", "")))
    for i in range(len(seen[])):
        var g = 0 if seen[][i].scope.name == "sdk.lib.a" else 1
        check(seen[][i].has_scope, "span tagged with scope")
        groups[g].spans.append(seen[][i].copy())
    check(len(groups[0].spans) == 3 and len(groups[1].spans) == 3, "spans per tracer")
    check(groups[0].spans[0].dropped_attributes_count == 2, "span dropped attrs")
    check(groups[0].spans[0].dropped_events_count == 1, "span dropped events")
    return encode_trace_groups(groups) + "\n"


def split_part() raises:
    var ex = OtapTraceExporter("127.0.0.1", PORT, res("split"), batch_size=100000)
    for i in range(70000):
        ex.emit(mk_span(i))
    ex.shutdown()
    check(ex.exported == 70000 and ex.dropped == 0, "split exported")


def metrics_part() raises -> String:
    var ex = OtapMetricExporter(
        "127.0.0.1", PORT, res("metrics-a", True), batch_size=1000
    )
    var g1 = ex.add_group(res("metrics-b"), scope("lib.b", "2", True))
    var g2 = ex.add_group(res("metrics-a", True), scope("lib.c", "3", True))
    var exp = String()
    for batch in range(2):
        for g in range(3):
            for i in range(2 if g != 1 else 1):
                var m = Metric.gauge("m" + String(g) + String(i))
                m.unit = "1"
                var p = NumberDataPoint(
                    g * 10 + i + batch, UInt64(1_700_000_000_000_000_000)
                )
                p.attributes.append(KeyValue("e", AnyValue.empty()))
                m.number_points.append(p^)
                m.number_points.append(
                    NumberDataPoint(Float64(g) + 0.5, UInt64(1_700_000_000_000_000_001))
                )
                ex.emit_to(g, m^)
        var h = Metric.histogram("h")
        var hp = HistogramDataPoint(UInt64(1_700_000_000_000_000_009))
        hp.count = 2
        hp.sum = 3.0
        hp.bucket_counts.append(1)
        hp.bucket_counts.append(1)
        hp.explicit_bounds.append(1.0)
        h.histogram_points.append(hp^)
        ex.emit_to(g1, h^)
        exp += encode_metric_groups(ex.groups) + "\n"
        ex.flush()
    ex.shutdown()
    _ = g2
    check(ex.exported == 12 and ex.dropped == 0, "metrics exported")
    return exp^


struct MetricTee(MetricExporter, Movable):
    var inner: OtapMetricExporter
    var seen: ArcPointer[List[Metric]]

    def __init__(
        out self, var inner: OtapMetricExporter, seen: ArcPointer[List[Metric]]
    ):
        self.inner = inner^
        self.seen = seen

    def emit(mut self, var metric: Metric) raises:
        self.seen[].append(metric.copy())
        self.inner.emit(metric^)

    def flush(mut self) raises:
        self.inner.flush()

    def shutdown(mut self) raises:
        self.inner.shutdown()


def sdk_metrics_part() raises -> String:
    var r = res("sdk-metrics")
    var seen = ArcPointer(List[Metric]())
    var mp = MeterProvider()
    var reader = MetricReader(
        MetricTee(OtapMetricExporter("127.0.0.1", PORT, r), seen), NoCallbacks()
    )
    var ma = mp.meter("sdk.meter.a", "2.0")
    var mb = mp.meter("sdk.meter.b")
    var ca = ma.counter(mp, "requests", "1", "count")
    var cb = mb.counter(mp, "requests2")
    var hb = mb.histogram(mp, "latency", "ms")
    _ = ca.add(mp, 3)
    _ = cb.add(mp, 4)
    hb.record(mp, 2.5)
    reader.shutdown(mp)
    var groups = List[MetricGroup]()
    groups.append(MetricGroup(r, Scope("sdk.meter.a", "2.0")))
    groups.append(MetricGroup(r, Scope("sdk.meter.b", "")))
    for i in range(len(seen[])):
        check(seen[][i].has_scope, "metric tagged with scope")
        var g = 0 if seen[][i].scope.name == "sdk.meter.a" else 1
        groups[g].metrics.append(seen[][i].copy())
    check(
        len(groups[0].metrics) == 1 and len(groups[1].metrics) == 2, "metrics per meter"
    )
    return encode_metric_groups(groups) + "\n"


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_scopes_*.jsonl /tmp/otelcol_scopes_exp_*")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_scopes.yaml >"
        " /tmp/otelcol_scopes.log 2>&1 & echo $! > /tmp/otelcol_scopes.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_scopes.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_scopes.log")
    try:
        var el = logs_part()
        var et = traces_part()
        et += sdk_traces_part()
        split_part()
        var em = metrics_part()
        em += sdk_metrics_part()
        put("/tmp/otelcol_scopes_exp_logs.jsonl", el)
        put("/tmp/otelcol_scopes_exp_traces.jsonl", et)
        put("/tmp/otelcol_scopes_exp_metrics.jsonl", em)
    except e:
        _ = sh("kill $(cat /tmp/otelcol_scopes.pid) 2>/dev/null")
        raise e^
    sleep_ms(2000)
    var rc = sh("pixi run python3 -I tests/pyref/check_scopes_collector.py")
    _ = sh("kill $(cat /tmp/otelcol_scopes.pid) 2>/dev/null")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_scopes.log")
    print("E2E-SCOPES-001 ok")
