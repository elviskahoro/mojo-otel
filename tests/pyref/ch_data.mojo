"""Shared ClickHouse test data (CH-*): logs, spans and metrics covering every
AnyValue kind, unicode, escapes, events/links, scopes and all metric kinds."""

from mojo_otel.sdk.metrics import (
    Exemplar,
    ExpHistogramDataPoint,
    HistogramDataPoint,
    Metric,
    MetricGroup,
    MetricKind,
    NumberDataPoint,
    SummaryDataPoint,
    Temporality,
    ValueAtQuantile,
)
from mojo_otel.sdk.trace import Span, SpanEvent, SpanGroup, SpanLink, Status
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    LogRecord,
    Resource,
    Scope,
)

comptime T0 = 1_700_000_000_000_000_000


def ids(n: Int, seed: Int) -> List[UInt8]:
    var o = List[UInt8]()
    for i in range(n):
        o.append(UInt8((seed * 31 + i * 7 + 1) & 255))
    return o^


def resource(name: String, extra: Bool = True) -> Resource:
    var r = Resource()
    r.attributes.append(KeyValue("service.name", AnyValue(name)))
    if extra:
        r.attributes.append(KeyValue("host.name", AnyValue("h-é中")))
        r.attributes.append(KeyValue("k8s.pod.name", AnyValue("pod-1")))
        r.attributes.append(KeyValue("process.pid", AnyValue(4242)))
        r.schema_url = "https://opentelemetry.io/schemas/1.21.0"
    return r^


def scope(name: String, version: String = "1.2.3") -> Scope:
    var s = Scope(name, version)
    s.attributes.append(KeyValue("scope.attr", AnyValue("sv")))
    s.attributes.append(KeyValue("scope.n", AnyValue(7)))
    s.schema_url = "https://opentelemetry.io/schemas/1.22.0"
    return s^


def rich_attrs() -> List[KeyValue]:
    """Attributes of every AnyValue kind, with escapes and unicode."""
    var a = List[KeyValue]()
    a.append(KeyValue("str", AnyValue("plain")))
    a.append(KeyValue("uni", AnyValue("héllo 世界 \U0001f600 end")))
    a.append(KeyValue("esc", AnyValue('q"uote \\ back\nnl\ttab\r<b>&amp;</b>  ')))
    a.append(KeyValue("empty", AnyValue("")))
    a.append(KeyValue("bool_t", AnyValue(True)))
    a.append(KeyValue("bool_f", AnyValue(False)))
    a.append(KeyValue("int0", AnyValue(0)))
    a.append(KeyValue("int_neg", AnyValue(-9223372036854775807)))
    a.append(KeyValue("int_big", AnyValue(9223372036854775807)))
    a.append(KeyValue("dbl3", AnyValue(3.0)))
    a.append(KeyValue("dbl_tenth", AnyValue(0.1)))
    a.append(KeyValue("dbl_big", AnyValue(1e21)))
    a.append(KeyValue("dbl_small", AnyValue(1e-7)))
    a.append(KeyValue("dbl_neg", AnyValue(-2.5e-10)))
    a.append(KeyValue("dbl_mid", AnyValue(123456789.125)))
    a.append(KeyValue("dbl_huge", AnyValue(1.5e300)))
    var raw = List[UInt8]()
    for i in range(7):
        raw.append(UInt8(i * 41))
    a.append(KeyValue("bytes", AnyValue(raw^)))
    a.append(KeyValue("none", AnyValue.empty()))
    var arr = AnyValue.array()
    arr.append(AnyValue(1))
    arr.append(AnyValue("x<y>&z"))
    arr.append(AnyValue(2.5))
    arr.append(AnyValue(1e21))
    arr.append(AnyValue(1e-7))
    arr.append(AnyValue(True))
    arr.append(AnyValue.empty())
    arr.append(AnyValue("sep\u2028x\u2029y\x01z"))
    var inner = AnyValue.array()
    inner.append(AnyValue(-3))
    inner.append(AnyValue("é"))
    arr.append(inner)
    a.append(KeyValue("arr", arr))
    var m = AnyValue.map()
    m.put("zeta", AnyValue(1))
    m.put("alpha", AnyValue('a"b'))
    var sub = AnyValue.map()
    sub.put("k", AnyValue(False))
    sub.put("<&>", AnyValue(0.5))
    m.put("mid", sub)
    var raw2 = List[UInt8]()
    raw2.append(255)
    raw2.append(0)
    m.put("b", AnyValue(raw2^))
    a.append(KeyValue("map", m))
    return a^


def make_logs() -> List[LogGroup]:
    var groups = List[LogGroup]()
    var g1 = LogGroup(resource("svc-a"), scope("lib-a"))
    for i in range(6):
        var r = LogRecord("log body " + String(i), 9 + (i % 3) * 4)
        r.time_unix_nano = UInt64(T0 + i * 1_000_000_007 + 123456789)
        r.severity_text = ["INFO", "WARN", "ERROR"][i % 3]
        r.attributes = rich_attrs()
        r.attributes.append(KeyValue("i", AnyValue(i)))
        if i % 2 == 0:
            r.trace_id = ids(16, i)
            r.span_id = ids(8, i)
            r.flags = 1
        g1.records.append(r^)
    var u = LogRecord('unicode é中\U0001f600 "quoted" \\ \n second line\t<tag>&')
    u.time_unix_nano = UInt64(T0 + 5)
    u.severity_text = "DEBUG"
    g1.records.append(u^)
    var obs = LogRecord("observed only", 17)  # timestamp falls back to observed
    obs.observed_time_unix_nano = UInt64(T0 + 999)
    g1.records.append(obs^)
    var zero = LogRecord("no times", 1)
    g1.records.append(zero^)
    # AnyValue bodies of every kind.
    for k in range(7):
        var r = LogRecord("")
        r.time_unix_nano = UInt64(T0 + 100 + k)
        r.severity_text = "INFO"
        var b: AnyValue
        if k == 0:
            b = AnyValue(-42)
        elif k == 1:
            b = AnyValue(2.5)
        elif k == 2:
            b = AnyValue(True)
        elif k == 3:
            var by = List[UInt8]()
            by.append(1)
            by.append(2)
            by.append(250)
            b = AnyValue(by^)
        elif k == 4:
            b = AnyValue.empty()
        elif k == 5:
            var ar = AnyValue.array()
            ar.append(AnyValue("a"))
            ar.append(AnyValue(1))
            b = ar^
        else:
            var mp = AnyValue.map()
            mp.put("event", AnyValue("login"))
            mp.put("user", AnyValue("ué"))
            b = mp^
        r.set_body(b)
        g1.records.append(r^)
    groups.append(g1^)
    var g2 = LogGroup(resource("svc-b", False), scope("lib-b", ""))
    for i in range(3):
        var r = LogRecord("b " + String(i), 5)
        r.time_unix_nano = UInt64(T0 + 2_000_000_000 + i)
        r.severity_text = "DEBUG"
        r.attributes.append(KeyValue("only", AnyValue("b")))
        g2.records.append(r^)
    groups.append(g2^)
    var g3 = LogGroup(Resource(), Scope("", ""))  # no service.name, empty scope
    var r3 = LogRecord("anonymous", 21)
    r3.time_unix_nano = UInt64(T0 + 3_000_000_000)
    r3.severity_text = "FATAL"
    g3.records.append(r3^)
    groups.append(g3^)
    return groups^


def make_spans() -> List[SpanGroup]:
    var groups = List[SpanGroup]()
    var g1 = SpanGroup(resource("svc-a"), scope("tracer-a"))
    for i in range(6):
        var s = Span("op-" + String(i), ids(16, 1), ids(8, 10 + i), i % 6)
        if i > 0:
            s.parent_span_id = ids(8, 10)
        s.trace_state = "k=v,a=b" if i == 1 else ""
        s.start_time_unix_nano = UInt64(T0 + i * 1000)
        s.end_time_unix_nano = UInt64(T0 + i * 1000 + 500_000 + i)
        s.attributes = rich_attrs()
        s.status = Status(i % 3, "status é " + String(i) if i % 3 == 2 else "")
        for e in range(i % 3):
            var ev = SpanEvent(
                "event-" + String(e) + "中", UInt64(T0 + i * 1000 + e * 10)
            )
            ev.attributes.append(KeyValue("ev.k", AnyValue("v" + String(e))))
            ev.attributes.append(KeyValue("ev.n", AnyValue(e)))
            s.events.append(ev^)
        for l in range(i % 3):
            var lk = SpanLink(ids(16, 50 + l), ids(8, 60 + l))
            lk.trace_state = "ls=" + String(l)
            lk.attributes.append(KeyValue("link.k", AnyValue(Float64(l) * 1.5)))
            s.links.append(lk^)
        g1.spans.append(s^)
    groups.append(g1^)
    var g2 = SpanGroup(resource("svc-b", False), scope("tracer-b"))
    var s2 = Span("root", ids(16, 2), ids(8, 99), 2)
    s2.start_time_unix_nano = UInt64(T0 + 7)
    s2.end_time_unix_nano = UInt64(T0 + 7 + 1_234_567_890)
    s2.status = Status(1, "")
    g2.spans.append(s2^)
    groups.append(g2^)
    return groups^


def _num_points(m: Metric, is_int: Bool) -> Metric:
    var mm = m.copy()
    for i in range(4):
        var p = NumberDataPoint(
            Float64(i) * 1.25 + 0.5, UInt64(T0 + (i + 1) * 5_000_000_000 + 777)
        )
        if is_int:
            p = NumberDataPoint(i * 10 - 5, UInt64(T0 + (i + 1) * 5_000_000_000 + 777))
        p.start_time_unix_nano = UInt64(T0 + 123)
        p.attributes.append(KeyValue("p", AnyValue(i)))
        p.attributes.append(KeyValue("name", AnyValue("vé" + String(i))))
        p.flags = UInt32(i % 2)
        if i == 1:
            var e1 = Exemplar(5, UInt64(T0 + 9_000_000_000))
            e1.trace_id = ids(16, 3)
            e1.span_id = ids(8, 4)
            e1.filtered_attributes.append(KeyValue("ex", AnyValue("a")))
            p.exemplars.append(e1^)
            p.exemplars.append(Exemplar(2.75, UInt64(T0 + 10_000_000_000)))
            p.exemplars.append(Exemplar(time_unix_nano=UInt64(T0 + 11_000_000_000)))
        mm.number_points.append(p^)
    return mm^


def make_metrics() -> List[MetricGroup]:
    var groups = List[MetricGroup]()
    var g1 = MetricGroup(resource("svc-a"), scope("meter-a"))
    var gauge = Metric.gauge("test.gauge")
    gauge.description = "a gauge é"
    gauge.unit = "By"
    g1.metrics.append(_num_points(gauge, False))
    var gi = Metric.gauge("test.gauge.int")
    g1.metrics.append(_num_points(gi, True))
    var sm = Metric.sum("test.sum", Temporality.DELTA, True)
    sm.unit = "1"
    g1.metrics.append(_num_points(sm, True))
    var sm2 = Metric.sum("test.sum.cum", Temporality.CUMULATIVE, False)
    g1.metrics.append(_num_points(sm2, False))
    var h = Metric.histogram("test.hist", Temporality.DELTA)
    h.description = "latency"
    h.unit = "ms"
    for i in range(3):
        var p = HistogramDataPoint(UInt64(T0 + (i + 1) * 5_000_000_000))
        p.start_time_unix_nano = UInt64(T0)
        p.count = UInt64(10 + i)
        p.sum = 123.5 + Float64(i)
        p.bucket_counts.append(UInt64(1))
        p.bucket_counts.append(UInt64(2 + i))
        p.bucket_counts.append(UInt64(7))
        p.explicit_bounds.append(1.0)
        p.explicit_bounds.append(5.5)
        if i != 1:
            p.has_min = True
            p.min = 0.25
            p.has_max = True
            p.max = 99.5
        p.attributes.append(KeyValue("route", AnyValue("/a/" + String(i))))
        if i == 2:
            var e = Exemplar(3.5, UInt64(T0 + 4_000_000_000))
            e.trace_id = ids(16, 8)
            e.span_id = ids(8, 9)
            p.exemplars.append(e^)
        h.histogram_points.append(p^)
    g1.metrics.append(h^)
    var eh = Metric.exp_histogram("test.exphist", Temporality.CUMULATIVE)
    for i in range(2):
        var p = ExpHistogramDataPoint(UInt64(T0 + (i + 1) * 5_000_000_000))
        p.start_time_unix_nano = UInt64(T0)
        p.count = UInt64(20)
        p.sum = 77.25
        p.scale = 3 - i
        p.zero_count = UInt64(2)
        p.positive.offset = -4
        for k in range(5):
            p.positive.bucket_counts.append(UInt64(k + 1))
        p.negative.offset = 2
        p.negative.bucket_counts.append(UInt64(3))
        p.has_min = True
        p.min = -5.5
        p.has_max = i == 0
        p.max = 12.0
        p.attributes.append(KeyValue("shape", AnyValue("exp" + String(i))))
        if i == 0:
            p.exemplars.append(Exemplar(1.5, UInt64(T0 + 1_000_000_000)))
        eh.exp_histogram_points.append(p^)
    g1.metrics.append(eh^)
    var sy = Metric.summary("test.summary")
    for i in range(2):
        var p = SummaryDataPoint(UInt64(T0 + (i + 1) * 5_000_000_000))
        p.start_time_unix_nano = UInt64(T0)
        p.count = UInt64(100 + i)
        p.sum = 4321.5
        p.quantiles.append(ValueAtQuantile(0.0, 1.0))
        p.quantiles.append(ValueAtQuantile(0.5, 50.5))
        p.quantiles.append(ValueAtQuantile(0.99, 99.25))
        p.attributes.append(KeyValue("q", AnyValue(i)))
        sy.summary_points.append(p^)
    g1.metrics.append(sy^)
    groups.append(g1^)
    var g2 = MetricGroup(resource("svc-b", False), scope("meter-b", ""))
    var gg = Metric.gauge("other.gauge")
    gg.number_points.append(NumberDataPoint(42, UInt64(T0 + 1)))
    g2.metrics.append(gg^)
    groups.append(g2^)
    return groups^
