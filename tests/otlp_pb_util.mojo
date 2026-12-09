"""Shared helpers of the OTLP protobuf codec tests: hex, canonical text dumps of
the SDK model, the fixtures (mirrors of tests/pyref/otlp_pb_ref.py) and a
deterministic random model generator."""

from mojo_otel.sdk.metrics import (
    Exemplar,
    ExpHistogramDataPoint,
    HistogramDataPoint,
    Metric,
    MetricGroup,
    MetricKind,
    NumberDataPoint,
    SummaryDataPoint,
    ValueAtQuantile,
)
from mojo_otel.sdk.trace import (
    Span as TraceSpan,
    SpanEvent,
    SpanGroup,
    SpanLink,
    Status,
)
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    LogRecord,
    Resource,
    Scope,
)


def hexs(b: List[UInt8]) -> String:
    if len(b) == 0:
        return "-"
    var d = String("0123456789abcdef").as_bytes()
    var o = List[UInt8]()
    for i in range(len(b)):
        o.append(d[Int(b[i]) >> 4])
        o.append(d[Int(b[i]) & 15])
    return String(unsafe_from_utf8=Span(o))


def unhex(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    if s == "-":
        return o^
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - (87 if b[i] >= 97 else 48)
        var lo = Int(b[i + 1]) - (87 if b[i + 1] >= 97 else 48)
        o.append(UInt8(hi * 16 + lo))
        i += 2
    return o^


def lookup(refs: String, name: String) raises -> String:
    for line in refs.split("\n"):
        var parts = line.split(" ")
        if len(parts) == 2 and String(parts[0]) == name:
            return String(parts[1])
    raise Error("no reference for " + name)


def lines(text: String) -> List[String]:
    var out = List[String]()
    for line in text.split("\n"):
        if line.byte_length() > 0:
            out.append(String(line))
    return out^


# -------------------------------------------------------------------- dumps


def d_bytes(b: List[UInt8]) -> String:
    return hexs(b)


def d_any(v: AnyValue) -> String:
    var k = v.kind
    if k == AnyValue.STR:
        return "s'" + v.s + "'"
    if k == AnyValue.BOOL:
        return "b" + String(v.i)
    if k == AnyValue.INT:
        return "i" + String(v.i)
    if k == AnyValue.DOUBLE:
        return "d" + String(v.d)
    if k == AnyValue.BYTES:
        return "x" + hexs(v.b)
    if k == AnyValue.EMPTY:
        return "none"
    var o = String("[") if k == AnyValue.ARRAY else String("{")
    for i in range(len(v.items)):
        if k == AnyValue.MAP:
            o += v.keys[i] + "="
        o += d_any(v.items[i][]) + ","
    return o + ("]" if k == AnyValue.ARRAY else "}")


def d_attrs(a: List[KeyValue]) -> String:
    var o = String("(")
    for i in range(len(a)):
        o += a[i].key + ":" + d_any(a[i].value) + ";"
    return o + ")"


def d_res(r: Resource) -> String:
    return (
        "R{"
        + d_attrs(r.attributes)
        + " "
        + r.schema_url
        + " "
        + String(r.dropped_attributes_count)
        + "}"
    )


def d_scope(s: Scope) -> String:
    return (
        "S{"
        + s.name
        + " "
        + s.version
        + " "
        + d_attrs(s.attributes)
        + " "
        + s.schema_url
        + " "
        + String(s.dropped_attributes_count)
        + "}"
    )


def d_logs(gs: List[LogGroup]) -> String:
    var o = String("")
    for g in gs:
        o += d_res(g.resource) + d_scope(g.scope) + "\n"
        for r in g.records:
            o += (
                " L "
                + String(r.time_unix_nano)
                + " "
                + String(r.observed_time_unix_nano)
                + " "
                + String(r.severity_number)
                + " "
                + r.severity_text
                + " "
                + d_any(r.body_any())
                + " "
                + d_attrs(r.attributes)
                + " "
                + d_bytes(r.trace_id)
                + " "
                + d_bytes(r.span_id)
                + " "
                + String(r.flags)
                + " "
                + r.event_name
                + " "
                + String(r.dropped_attributes_count)
                + "\n"
            )
    return o


def d_traces(gs: List[SpanGroup]) -> String:
    var o = String("")
    for g in gs:
        o += d_res(g.resource) + d_scope(g.scope) + "\n"
        for s in g.spans:
            o += (
                " P "
                + d_bytes(s.trace_id)
                + " "
                + d_bytes(s.span_id)
                + " "
                + d_bytes(s.parent_span_id)
                + " "
                + s.trace_state
                + " "
                + s.name
                + " "
                + String(s.kind)
                + " "
                + String(s.start_time_unix_nano)
                + " "
                + String(s.end_time_unix_nano)
                + " "
                + d_attrs(s.attributes)
                + " "
                + String(s.dropped_attributes_count)
                + " "
                + String(s.dropped_events_count)
                + " "
                + String(s.dropped_links_count)
                + " "
                + String(s.flags)
                + " "
                + String(s.status.code)
                + "/"
                + s.status.message
                + "\n"
            )
            for e in s.events:
                o += (
                    "   E "
                    + String(e.time_unix_nano)
                    + " "
                    + e.name
                    + " "
                    + d_attrs(e.attributes)
                    + " "
                    + String(e.dropped_attributes_count)
                    + "\n"
                )
            for l in s.links:
                o += (
                    "   K "
                    + d_bytes(l.trace_id)
                    + " "
                    + d_bytes(l.span_id)
                    + " "
                    + l.trace_state
                    + " "
                    + d_attrs(l.attributes)
                    + " "
                    + String(l.dropped_attributes_count)
                    + " "
                    + String(l.flags)
                    + "\n"
                )
    return o


def d_ex(x: Exemplar) -> String:
    var v = String("-")
    if x.has_value:
        v = ("i" + String(x.int_value)) if x.is_int else ("d" + String(x.double_value))
    return (
        "{"
        + String(x.time_unix_nano)
        + " "
        + v
        + " "
        + d_bytes(x.trace_id)
        + " "
        + d_bytes(x.span_id)
        + " "
        + d_attrs(x.filtered_attributes)
        + "}"
    )


def d_exs(xs: List[Exemplar]) -> String:
    var o = String("")
    for x in xs:
        o += d_ex(x)
    return o


def d_u64s(v: List[UInt64]) -> String:
    var o = String("[")
    for x in v:
        o += String(x) + ","
    return o + "]"


def d_metrics(gs: List[MetricGroup]) -> String:
    var o = String("")
    for g in gs:
        o += d_res(g.resource) + d_scope(g.scope) + "\n"
        for m in g.metrics:
            o += (
                " M "
                + m.name
                + " "
                + m.description
                + " "
                + m.unit
                + " k"
                + String(m.kind)
                + " "
                + d_attrs(m.metadata)
            )
            if (
                m.kind == MetricKind.SUM
                or m.kind == MetricKind.HISTOGRAM
                or m.kind == MetricKind.EXP_HISTOGRAM
            ):
                o += " t" + String(m.temporality)
            if m.kind == MetricKind.SUM:
                o += " mono" + String(m.is_monotonic)
            o += "\n"
            for p in m.number_points:
                o += (
                    "   N "
                    + String(p.start_time_unix_nano)
                    + " "
                    + String(p.time_unix_nano)
                    + " "
                    + (
                        ("i" + String(p.int_value)) if p.is_int else (
                            "d" + String(p.double_value)
                        )
                    )
                    + " "
                    + d_attrs(p.attributes)
                    + " "
                    + String(p.flags)
                    + " "
                    + d_exs(p.exemplars)
                    + "\n"
                )
            for p in m.histogram_points:
                o += (
                    "   H "
                    + String(p.start_time_unix_nano)
                    + " "
                    + String(p.time_unix_nano)
                    + " "
                    + String(p.count)
                    + " "
                    + String(p.sum)
                    + " "
                    + d_u64s(p.bucket_counts)
                    + " "
                    + d_floats(p.explicit_bounds)
                    + " "
                    + d_opt(p.has_min, p.min)
                    + " "
                    + d_opt(p.has_max, p.max)
                    + " "
                    + d_attrs(p.attributes)
                    + " "
                    + String(p.flags)
                    + " "
                    + d_exs(p.exemplars)
                    + "\n"
                )
            for p in m.exp_histogram_points:
                o += (
                    "   X "
                    + String(p.start_time_unix_nano)
                    + " "
                    + String(p.time_unix_nano)
                    + " "
                    + String(p.count)
                    + " "
                    + String(p.sum)
                    + " "
                    + String(p.scale)
                    + " "
                    + String(p.zero_count)
                    + " "
                    + String(p.zero_threshold)
                    + " +"
                    + String(p.positive.offset)
                    + d_u64s(p.positive.bucket_counts)
                    + " -"
                    + String(p.negative.offset)
                    + d_u64s(p.negative.bucket_counts)
                    + " "
                    + d_opt(p.has_min, p.min)
                    + " "
                    + d_opt(p.has_max, p.max)
                    + " "
                    + d_attrs(p.attributes)
                    + " "
                    + String(p.flags)
                    + " "
                    + d_exs(p.exemplars)
                    + "\n"
                )
            for p in m.summary_points:
                o += (
                    "   Q "
                    + String(p.start_time_unix_nano)
                    + " "
                    + String(p.time_unix_nano)
                    + " "
                    + String(p.count)
                    + " "
                    + String(p.sum)
                    + " ["
                )
                for q in p.quantiles:
                    o += String(q.quantile) + "=" + String(q.value) + ","
                o += "] " + d_attrs(p.attributes) + " " + String(p.flags) + "\n"
    return o


def d_opt(has: Bool, v: Float64) -> String:
    return String(v) if has else "-"


def d_floats(v: List[Float64]) -> String:
    var o = String("[")
    for x in v:
        o += String(x) + ","
    return o + "]"


# ----------------------------------------------------------------- fixtures


def ids(n: Int, start: Int) -> List[UInt8]:
    var o = List[UInt8]()
    for i in range(n):
        o.append(UInt8((start + i) & 0xFF))
    return o^


def bl(a: List[Int]) -> List[UInt8]:
    var o = List[UInt8]()
    for x in a:
        o.append(UInt8(x))
    return o^


def kv(k: String, v: AnyValue) -> KeyValue:
    return KeyValue(k, v)


def all_attrs() -> List[KeyValue]:
    var a = List[KeyValue]()
    a.append(kv("k_str", AnyValue("héllo")))
    a.append(kv("k_empty_str", AnyValue("")))
    a.append(kv("k_true", AnyValue(True)))
    a.append(kv("k_false", AnyValue(False)))
    a.append(kv("k_neg", AnyValue(-5)))
    a.append(kv("k_zero", AnyValue(0)))
    a.append(kv("k_max", AnyValue(9223372036854775807)))
    a.append(kv("k_min", AnyValue(-9223372036854775807 - 1)))
    a.append(kv("k_dbl", AnyValue(1.5)))
    a.append(kv("k_dbl0", AnyValue(0.0)))
    a.append(kv("k_bytes", AnyValue(bl([0, 1, 255]))))
    a.append(kv("k_nobytes", AnyValue(List[UInt8]())))
    var arr = AnyValue.array()
    arr.append(AnyValue(1))
    arr.append(AnyValue("a"))
    var inner = AnyValue.map()
    inner.put("x", AnyValue(2))
    arr.append(inner)
    a.append(kv("k_arr", arr))
    var mp = AnyValue.map()
    mp.put("a", AnyValue(1))
    var l2 = AnyValue.array()
    l2.append(AnyValue(True))
    mp.put("b", l2)
    a.append(kv("k_map", mp))
    a.append(kv("k_none", AnyValue.empty()))
    a.append(kv("k_emptyarr", AnyValue.array()))
    a.append(kv("k_emptymap", AnyValue.map()))
    return a^


def mk_res(attrs: List[KeyValue], dropped: Int, schema: String) -> Resource:
    var r = Resource()
    r.attributes = attrs.copy()
    r.dropped_attributes_count = dropped
    r.schema_url = schema
    return r^


def mk_scope(
    name: String,
    version: String,
    attrs: List[KeyValue],
    dropped: Int,
    schema: String,
) -> Scope:
    var s = Scope(name, version)
    s.attributes = attrs.copy()
    s.dropped_attributes_count = dropped
    s.schema_url = schema
    return s^


def one(k: String, v: AnyValue) -> List[KeyValue]:
    var a = List[KeyValue]()
    a.append(KeyValue(k, v))
    return a^


def logs_fixture() -> List[LogGroup]:
    var gs = List[LogGroup]()
    var ra = all_attrs()
    ra.append(kv("service.name", AnyValue("svc")))
    var g = LogGroup(
        mk_res(ra, 2, "https://res/1"),
        mk_scope("lib", "1.2", one("sa", AnyValue("x")), 1, "https://sc/1"),
    )
    var a = LogRecord("boom héllo", 17)
    a.time_unix_nano = 1700000000000000001
    a.observed_time_unix_nano = 1700000000000000002
    a.severity_text = "ERROR"
    a.attributes.append(kv("a", AnyValue(1)))
    a.attributes.append(kv("b", AnyValue(True)))
    a.trace_id = ids(16, 0)
    a.span_id = ids(8, 0)
    a.flags = 1
    a.event_name = "my.event"
    a.dropped_attributes_count = 3
    g.records.append(a^)
    var b = LogRecord("", 5)
    b.time_unix_nano = 5
    var bm = AnyValue.map()
    var barr = AnyValue.array()
    barr.append(AnyValue(1))
    barr.append(AnyValue("x"))
    barr.append(AnyValue(bl([0, 255])))
    bm.put("k", barr)
    bm.put("z", AnyValue.empty())
    b.set_body(bm)
    g.records.append(b^)
    var c = LogRecord("", 0)
    var carr = AnyValue.array()
    carr.append(AnyValue(1.5))
    carr.append(AnyValue(False))
    carr.append(AnyValue(""))
    c.set_body(carr)
    c.flags = 0xFFFFFFFF
    g.records.append(c^)
    g.records.append(LogRecord("", 0))
    gs.append(g^)
    var g2 = LogGroup(Resource(), Scope("other", ""))
    g2.records.append(LogRecord("x", 0))
    gs.append(g2^)
    return gs^


def traces_fixture() -> List[SpanGroup]:
    var gs = List[SpanGroup]()
    var ra = List[KeyValue]()
    ra.append(kv("service.name", AnyValue("svc")))
    ra.append(kv("n", AnyValue(7)))
    var sa = AnyValue.array()
    sa.append(AnyValue(1))
    sa.append(AnyValue(2))
    var g = SpanGroup(
        mk_res(ra, 1, "https://res/1"),
        mk_scope("tracer", "0.9", one("sa", sa), 4, "https://sc/2"),
    )
    var s = TraceSpan("op", ids(16, 1), ids(8, 2), 2)
    s.parent_span_id = ids(8, 3)
    s.trace_state = "a=b"
    s.start_time_unix_nano = 1700000000000000000
    s.end_time_unix_nano = 1700000001000000000
    s.dropped_attributes_count = 1
    s.dropped_events_count = 2
    s.dropped_links_count = 3
    s.flags = 769
    s.attributes = all_attrs()
    var e1 = SpanEvent("ev1", 1700000000500000000)
    e1.dropped_attributes_count = 1
    e1.attributes.append(kv("ea", AnyValue("v")))
    e1.attributes.append(kv("eb", AnyValue(2.5)))
    s.events.append(e1^)
    s.events.append(SpanEvent("ev2"))
    var l1 = SpanLink(ids(16, 9), ids(8, 9))
    l1.trace_state = "t=1"
    l1.dropped_attributes_count = 1
    l1.flags = 257
    l1.attributes.append(kv("la", AnyValue(False)))
    s.links.append(l1^)
    s.links.append(SpanLink(ids(16, 4), ids(8, 4)))
    s.status = Status(2, "bad")
    g.spans.append(s^)
    g.spans.append(TraceSpan("", ids(16, 5), ids(8, 5), 0))
    gs.append(g^)
    var g2 = SpanGroup(Resource(), Scope("t2", ""))
    var s2 = TraceSpan("ok", ids(16, 6), ids(8, 6), 5)
    s2.status = Status(1, "")
    g2.spans.append(s2^)
    gs.append(g2^)
    return gs^


def metrics_fixture() -> List[MetricGroup]:
    var gs = List[MetricGroup]()
    var g = MetricGroup(
        mk_res(one("service.name", AnyValue("svc")), 0, "https://res/1"),
        mk_scope("meter", "2.0", one("sa", AnyValue("x")), 1, "https://sc/1"),
    )
    # gauge
    var m = Metric("g", MetricKind.GAUGE, 0, False)
    m.description = "gauge d"
    m.unit = "u"
    m.metadata.append(kv("m", AnyValue("v")))
    m.metadata.append(kv("n", AnyValue(3)))
    var p = NumberDataPoint(5)
    p.start_time_unix_nano = 10
    p.time_unix_nano = 20
    p.flags = 1
    p.attributes = all_attrs()
    var x1 = Exemplar(-4, 7)
    x1.trace_id = ids(16, 1)
    x1.span_id = ids(8, 1)
    x1.filtered_attributes.append(kv("f", AnyValue("x")))
    p.exemplars.append(x1^)
    p.exemplars.append(Exemplar(2.5, 8))
    p.exemplars.append(Exemplar(time_unix_nano=0))
    m.number_points.append(p^)
    m.number_points.append(NumberDataPoint(2.5, 21))
    m.number_points.append(NumberDataPoint(-1))
    m.number_points.append(NumberDataPoint(0))
    g.metrics.append(m^)
    # delta monotonic sum
    var s = Metric("s", MetricKind.SUM, 1, True)
    s.number_points.append(NumberDataPoint(1, 30))
    s.number_points.append(NumberDataPoint(4611686018427387904, 30))
    g.metrics.append(s^)
    var s2 = Metric("s2", MetricKind.SUM, 2, False)
    s2.number_points.append(NumberDataPoint(-0.25))
    g.metrics.append(s2^)
    # explicit histogram
    var h = Metric("h", MetricKind.HISTOGRAM, 1, False)
    h.unit = "ms"
    var hp = HistogramDataPoint(2)
    hp.start_time_unix_nano = 1
    hp.count = 10
    hp.sum = 55.5
    hp.bucket_counts = [UInt64(1), 2, 3, 4]
    hp.explicit_bounds = [1.0, 5.0, 10.0]
    hp.has_min = True
    hp.min = 0.5
    hp.has_max = True
    hp.max = 20.0
    hp.flags = 1
    hp.attributes.append(kv("ha", AnyValue("x")))
    var hx = Exemplar(7.5, 3)
    hx.trace_id = ids(16, 2)
    hx.span_id = ids(8, 2)
    hp.exemplars.append(hx^)
    h.histogram_points.append(hp^)
    var hp2 = HistogramDataPoint(5)
    hp2.has_sum = False  # the reference point carries no sum
    hp2.has_min = True
    hp2.has_max = True
    h.histogram_points.append(hp2^)
    g.metrics.append(h^)
    # exponential histogram
    var eh = Metric("eh", MetricKind.EXP_HISTOGRAM, 2, False)
    var ep = ExpHistogramDataPoint(2)
    ep.start_time_unix_nano = 1
    ep.count = 17
    ep.sum = 3.5
    ep.scale = -2
    ep.zero_count = 3
    ep.zero_threshold = 0.001
    ep.positive.offset = -3
    ep.positive.bucket_counts = [UInt64(1), 2, 3, 300, UInt64(1) << 63]
    ep.negative.offset = 5
    ep.negative.bucket_counts = [UInt64(7)]
    ep.has_min = True
    ep.min = -1.5
    ep.has_max = True
    ep.max = 9.5
    ep.flags = 1
    ep.attributes.append(kv("ea", AnyValue(1)))
    ep.exemplars.append(Exemplar(9, 4))
    eh.exp_histogram_points.append(ep^)
    var ep2 = ExpHistogramDataPoint(6)
    ep2.has_sum = False
    ep2.scale = 3
    eh.exp_histogram_points.append(ep2^)
    g.metrics.append(eh^)
    # summary
    var sm = Metric("sm", MetricKind.SUMMARY, 0, False)
    var sp = SummaryDataPoint(2)
    sp.start_time_unix_nano = 1
    sp.count = 4
    sp.sum = 10.0
    sp.quantiles.append(ValueAtQuantile(0.0, 1.0))
    sp.quantiles.append(ValueAtQuantile(0.5, 2.5))
    sp.quantiles.append(ValueAtQuantile(1.0, 9.0))
    sp.attributes.append(kv("qa", AnyValue(True)))
    sp.flags = 1
    sm.summary_points.append(sp^)
    g.metrics.append(sm^)
    gs.append(g^)
    var g2 = MetricGroup(Resource(), Scope("m2", ""))
    var m2 = Metric("g2", MetricKind.GAUGE, 0, False)
    m2.number_points.append(NumberDataPoint(1))
    g2.metrics.append(m2^)
    gs.append(g2^)
    return gs^


# ---------------------------------------------------------------- generator


struct Rng(Movable):
    var x: UInt64

    def __init__(out self, seed: Int):
        self.x = UInt64(seed) * 6364136223846793005 + 1442695040888963407

    def next(mut self, n: Int) -> Int:
        self.x = self.x * 6364136223846793005 + 1442695040888963407
        return Int((self.x >> 33) % UInt64(n))

    def u64(mut self) -> UInt64:
        var c = self.next(6)
        if c == 0:
            return 0
        if c == 1:
            return 1
        if c == 2:
            return UInt64.max_finite
        if c == 3:
            return UInt64(1) << 63
        return (UInt64(self.next(2147483647)) << 32) ^ UInt64(self.next(2147483647))

    def i64(mut self) -> Int:
        var c = self.next(6)
        if c == 0:
            return 0
        if c == 1:
            return -1
        if c == 2:
            return 9223372036854775807
        if c == 3:
            return -9223372036854775807 - 1
        return self.next(2000000) - 1000000

    def f64(mut self) -> Float64:
        var c = self.next(5)
        if c == 0:
            return 0.0
        if c == 1:
            return 1.5
        if c == 2:
            return -2.25e10
        if c == 3:
            return 1e-300
        return Float64(self.next(100000)) / 7.0

    def str(mut self) -> String:
        var parts = ["a", "bé", "中", "\U0001f600", "x.y", "_"]
        var o = String("")
        for _ in range(1 + self.next(4)):
            o += parts[self.next(len(parts))]
        return o

    def maybe_str(mut self) -> String:
        if self.next(2) == 0:
            return ""
        return self.str()

    def bytes(mut self, n: Int) -> List[UInt8]:
        var o = List[UInt8]()
        if self.next(2) == 0:
            return o^
        for _ in range(n):
            o.append(UInt8(self.next(256)))
        return o^


def gen_any(mut r: Rng, depth: Int) -> AnyValue:
    var c = r.next(10 if depth < 3 else 7)
    if c == 0:
        return AnyValue(r.maybe_str())
    if c == 1:
        return AnyValue(r.next(2) == 0)
    if c == 2:
        return AnyValue(r.i64())
    if c == 3:
        return AnyValue(r.f64())
    if c == 4:
        var b = List[UInt8]()
        for _ in range(r.next(12)):
            b.append(UInt8(r.next(256)))
        return AnyValue(b^)
    if c == 5 or c == 6:
        return AnyValue.empty()
    if c == 7 or c == 8:
        var a = AnyValue.array()
        for _ in range(r.next(4)):
            a.append(gen_any(r, depth + 1))
        return a^
    var m = AnyValue.map()
    for i in range(r.next(4)):
        m.put(r.str() + String(i), gen_any(r, depth + 1))
    return m^


def gen_attrs(mut r: Rng) -> List[KeyValue]:
    var o = List[KeyValue]()
    for i in range(r.next(3)):
        o.append(KeyValue(r.str() + String(i), gen_any(r, 0)))
    return o^


def gen_res(mut r: Rng) -> Resource:
    return mk_res(gen_attrs(r), r.next(3), r.maybe_str())


def gen_scope(mut r: Rng) -> Scope:
    return mk_scope(
        r.maybe_str(), r.maybe_str(), gen_attrs(r), r.next(3), r.maybe_str()
    )


def gen_logs(mut r: Rng) -> List[LogGroup]:
    var gs = List[LogGroup]()
    for _ in range(r.next(4)):
        var g = LogGroup(gen_res(r), gen_scope(r))
        for _ in range(r.next(4)):
            var x = LogRecord("", r.next(25))
            x.time_unix_nano = r.u64()
            x.observed_time_unix_nano = r.u64()
            x.severity_text = r.maybe_str()
            var c = r.next(4)
            if c == 0:
                x.body = r.str()
            elif c == 1:
                var v = gen_any(r, 0)
                if v.kind != AnyValue.STR:
                    x.set_body(v)
            elif c == 2:
                x.set_body(AnyValue.empty())
            x.attributes = gen_attrs(r)
            x.trace_id = r.bytes(16)
            x.span_id = r.bytes(8)
            x.flags = UInt32(r.u64() & 0xFFFFFFFF)
            x.event_name = r.maybe_str()
            x.dropped_attributes_count = r.next(4)
            g.records.append(x^)
        gs.append(g^)
    return gs^


def gen_traces(mut r: Rng) -> List[SpanGroup]:
    var gs = List[SpanGroup]()
    for _ in range(r.next(4)):
        var g = SpanGroup(gen_res(r), gen_scope(r))
        for _ in range(r.next(4)):
            var s = TraceSpan(r.maybe_str(), r.bytes(16), r.bytes(8), r.next(6))
            s.parent_span_id = r.bytes(8)
            s.trace_state = r.maybe_str()
            s.start_time_unix_nano = r.u64()
            s.end_time_unix_nano = r.u64()
            s.attributes = gen_attrs(r)
            s.dropped_attributes_count = r.next(3)
            s.dropped_events_count = r.next(3)
            s.dropped_links_count = r.next(3)
            s.flags = UInt32(r.u64() & 0xFFFFFFFF)
            for _ in range(r.next(3)):
                var e = SpanEvent(r.maybe_str(), r.u64())
                e.attributes = gen_attrs(r)
                e.dropped_attributes_count = r.next(3)
                s.events.append(e^)
            for _ in range(r.next(3)):
                var l = SpanLink(r.bytes(16), r.bytes(8))
                l.trace_state = r.maybe_str()
                l.attributes = gen_attrs(r)
                l.dropped_attributes_count = r.next(3)
                l.flags = UInt32(r.next(300))
                s.links.append(l^)
            s.status = Status(r.next(3), r.maybe_str())
            g.spans.append(s^)
        gs.append(g^)
    return gs^


def gen_exemplars(mut r: Rng) -> List[Exemplar]:
    var o = List[Exemplar]()
    for _ in range(r.next(3)):
        var c = r.next(3)
        var x = Exemplar(time_unix_nano=r.u64())
        if c == 0:
            x = Exemplar(r.i64(), r.u64())
        elif c == 1:
            x = Exemplar(r.f64(), r.u64())
        x.trace_id = r.bytes(16)
        x.span_id = r.bytes(8)
        x.filtered_attributes = gen_attrs(r)
        o.append(x^)
    return o^


def gen_metrics(mut r: Rng) -> List[MetricGroup]:
    var gs = List[MetricGroup]()
    for _ in range(r.next(4)):
        var g = MetricGroup(gen_res(r), gen_scope(r))
        for _ in range(r.next(5)):
            var kind = 1 + r.next(5)
            var m = Metric(r.str(), kind, r.next(3), r.next(2) == 0)
            m.description = r.maybe_str()
            m.unit = r.maybe_str()
            m.metadata = gen_attrs(r)
            for _ in range(r.next(4)):
                if kind <= 2:
                    var p = NumberDataPoint(r.i64())
                    if r.next(2) == 0:
                        p = NumberDataPoint(r.f64())
                    p.start_time_unix_nano = r.u64()
                    p.time_unix_nano = r.u64()
                    p.attributes = gen_attrs(r)
                    p.flags = UInt32(r.next(2))
                    p.exemplars = gen_exemplars(r)
                    m.number_points.append(p^)
                elif kind == 3:
                    var p = HistogramDataPoint(r.u64())
                    p.start_time_unix_nano = r.u64()
                    p.count = r.u64()
                    p.sum = r.f64()
                    for _ in range(r.next(6)):
                        p.bucket_counts.append(r.u64())
                    for _ in range(r.next(6)):
                        p.explicit_bounds.append(r.f64())
                    p.has_min = r.next(2) == 0
                    p.min = r.f64()
                    p.has_max = r.next(2) == 0
                    p.max = r.f64()
                    p.attributes = gen_attrs(r)
                    p.flags = UInt32(r.next(2))
                    p.exemplars = gen_exemplars(r)
                    m.histogram_points.append(p^)
                elif kind == 4:
                    var p = ExpHistogramDataPoint(r.u64())
                    p.start_time_unix_nano = r.u64()
                    p.count = r.u64()
                    p.sum = r.f64()
                    p.scale = r.next(41) - 20
                    p.zero_count = r.u64()
                    p.zero_threshold = r.f64()
                    p.positive.offset = r.next(21) - 10
                    for _ in range(r.next(5)):
                        p.positive.bucket_counts.append(r.u64())
                    p.negative.offset = r.next(21) - 10
                    for _ in range(r.next(5)):
                        p.negative.bucket_counts.append(r.u64())
                    p.has_min = r.next(2) == 0
                    p.min = r.f64()
                    p.has_max = r.next(2) == 0
                    p.max = r.f64()
                    p.attributes = gen_attrs(r)
                    p.flags = UInt32(r.next(2))
                    p.exemplars = gen_exemplars(r)
                    m.exp_histogram_points.append(p^)
                else:
                    var p = SummaryDataPoint(r.u64())
                    p.start_time_unix_nano = r.u64()
                    p.count = r.u64()
                    p.sum = r.f64()
                    for _ in range(r.next(4)):
                        p.quantiles.append(ValueAtQuantile(r.f64(), r.f64()))
                    p.attributes = gen_attrs(r)
                    p.flags = UInt32(r.next(2))
                    m.summary_points.append(p^)
            g.metrics.append(m^)
        gs.append(g^)
    return gs^
