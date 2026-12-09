"""Seeded random SDK models for the round-trip property tests (RT-PROP-*).

Every generator is a pure function of the `Rng` state, so a failing seed is a
reproduction. `rich` (0..100) is the percent chance that an optional field
(event name, flags, dropped counts, schema urls, exemplars, ...) is set, so one
test can feed an encoder batches that switch optional columns on over time.
Values are chosen to be representable in every codec (finite doubles, ids of
the right size, unique attribute keys).
"""

from mojo_otel.sdk.metrics import (
    ExpHistogramDataPoint,
    Exemplar,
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


struct Rng(Copyable, Movable):
    """splitmix64: tiny, deterministic and platform independent."""

    var s: UInt64
    # False: no empty (`{}`) AnyValues in attributes (the Go OTAP encoder drops
    # such attributes) and no empty bytes (Go's CBOR writes them as null); see
    # tests/test_e2e_modelgaps.mojo.
    var allow_empty: Bool

    def __init__(out self, seed: Int):
        self.allow_empty = True
        self.s = UInt64(seed) * UInt64(0x9E3779B97F4A7C15) + UInt64(12345)

    def next(mut self) -> UInt64:
        self.s += UInt64(0x9E3779B97F4A7C15)
        var z = self.s
        z = (z ^ (z >> 30)) * UInt64(0xBF58476D1CE4E5B9)
        z = (z ^ (z >> 27)) * UInt64(0x94D049BB133111EB)
        return z ^ (z >> 31)

    def below(mut self, n: Int) -> Int:
        return Int(self.next() % UInt64(n))

    def pct(mut self, p: Int) -> Bool:
        return self.below(100) < p

    def f64(mut self) -> Float64:
        """A finite double that is exact in decimal and binary (k / 64)."""
        return Float64(self.below(4_000_001) - 2_000_000) / 64.0

    def time(mut self) -> UInt64:
        """0 sometimes, else a plausible or very large nanosecond time."""
        var k = self.below(10)
        if k == 0:
            return 0
        if k == 1:
            return self.next() >> 2  # up to 2^62
        if k == 2 and self.pct(50):
            return UInt64(0xFFFFFFFFFFFFFFFF) - UInt64(self.below(1000))
        return UInt64(1_700_000_000_000_000_000 + self.below(1_000_000_000))


def _word(mut r: Rng, pool: Int = 12) -> String:
    var k = r.below(pool)
    if k == 11:
        return 'café ☃ "q" \\ \n'
    if k == 10:
        return ""
    return "w" + String(k)


def rand_bytes(mut r: Rng, n: Int) -> List[UInt8]:
    var b = List[UInt8]()
    for _ in range(n):
        b.append(UInt8(r.below(256)))
    return b^


def rand_id(mut r: Rng, n: Int, absent_pct: Int = 25) -> List[UInt8]:
    """`n` random bytes, the empty id (absent) or n zero bytes (== absent)."""
    var k = r.below(100)
    if k < absent_pct:
        return List[UInt8]()
    if k < absent_pct + 8:
        var z = List[UInt8]()
        for _ in range(n):
            z.append(0)
        return z^
    var b = rand_bytes(r, n)
    if b[0] == 0:
        b[0] = 1
    return b^


def rand_value(mut r: Rng, depth: Int = 0) -> AnyValue:
    var k = r.below(9 if depth < 2 else 6)
    if k == 0:
        return AnyValue(_word(r))
    if k == 1:
        return AnyValue(r.pct(50))
    if k == 2:
        if r.pct(10):
            return AnyValue(
                -9223372036854775807 - 1 if r.pct(50) else 9223372036854775807
            )
        return AnyValue(r.below(2_000_000) - 1_000_000)
    if k == 3:
        return AnyValue(r.f64())
    if k == 4:
        # Go's CBOR writes empty bytes as null: no empty bytes when !allow_empty
        return AnyValue(rand_bytes(r, r.below(5) + (0 if r.allow_empty else 1)))
    if k == 5:
        if r.allow_empty:
            return AnyValue.empty()
        return AnyValue("x")
    if k == 6:
        var a = AnyValue.array()
        for _ in range(r.below(4)):
            a.append(rand_value(r, depth + 1))
        return a^
    var m = AnyValue.map()
    for i in range(r.below(4)):
        m.put("m" + String(i), rand_value(r, depth + 1))
    return m^


def rand_attrs(mut r: Rng, max_n: Int = 4) -> List[KeyValue]:
    var out = List[KeyValue]()
    for i in range(r.below(max_n + 1)):
        out.append(KeyValue("k" + String(i), rand_value(r)))
    return out^


def rand_resource(mut r: Rng, rich: Int) -> Resource:
    var res = Resource()
    res.attributes = rand_attrs(r, 3)
    if r.pct(rich):
        res.schema_url = "https://example.test/r" + String(r.below(3))
    if r.pct(rich):
        res.dropped_attributes_count = 1 + r.below(5)
    return res^


def rand_scope(mut r: Rng, rich: Int) -> Scope:
    var sc = Scope("scope" + String(r.below(3)), "v" + String(r.below(2)))
    sc.attributes = rand_attrs(r, 2)
    if r.pct(rich):
        sc.schema_url = "https://example.test/s" + String(r.below(3))
    if r.pct(rich):
        sc.dropped_attributes_count = 1 + r.below(5)
    return sc^


def rand_log(mut r: Rng, rich: Int) -> LogRecord:
    var rec = LogRecord(_word(r), r.below(25))
    if r.pct(25):
        rec.set_body(rand_value(r))
    rec.time_unix_nano = r.time()
    rec.observed_time_unix_nano = r.time()
    if r.pct(50):
        rec.severity_text = _word(r, 4)
    rec.attributes = rand_attrs(r)
    rec.trace_id = rand_id(r, 16)
    rec.span_id = rand_id(r, 8)
    if r.pct(rich):
        rec.flags = UInt32(1 + r.below(255))
    if r.pct(rich):
        rec.dropped_attributes_count = 1 + r.below(9)
    if r.pct(rich):
        rec.event_name = "ev." + String(r.below(4))
    return rec^


def rand_log_groups(mut r: Rng, rich: Int) -> List[LogGroup]:
    var out = List[LogGroup]()
    for _ in range(1 + r.below(3)):
        var g = LogGroup(rand_resource(r, rich), rand_scope(r, rich))
        for _ in range(1 + r.below(5)):
            g.records.append(rand_log(r, rich))
        out.append(g^)
    return out^


def rand_span(mut r: Rng, rich: Int) -> Span:
    var sp = Span(
        "span" + String(r.below(5)),
        rand_id(r, 16, 10),
        rand_id(r, 8, 10),
        r.below(6),
    )
    sp.parent_span_id = rand_id(r, 8, 50)
    if r.pct(30):
        sp.trace_state = "k=v" + String(r.below(3))
    sp.start_time_unix_nano = r.time()
    var d = UInt64(r.below(1_000_000))
    sp.end_time_unix_nano = sp.start_time_unix_nano + d
    if r.pct(20):  # end before start: a negative duration
        sp.end_time_unix_nano = r.time()
    sp.attributes = rand_attrs(r)
    for _ in range(r.below(3)):
        var e = SpanEvent("event" + String(r.below(3)), r.time())
        e.attributes = rand_attrs(r, 2)
        if r.pct(rich):
            e.dropped_attributes_count = 1 + r.below(4)
        sp.events.append(e^)
    for _ in range(r.below(3)):
        var l = SpanLink(rand_id(r, 16, 5), rand_id(r, 8, 5))
        if r.pct(30):
            l.trace_state = "l=" + String(r.below(3))
        l.attributes = rand_attrs(r, 2)
        if r.pct(rich):
            l.dropped_attributes_count = 1 + r.below(4)
        if r.pct(rich):
            l.flags = UInt32(1 + r.below(300))
        sp.links.append(l^)
    sp.status = Status(r.below(3), _word(r, 4) if r.pct(40) else "")
    if r.pct(rich):
        sp.dropped_attributes_count = 1 + r.below(9)
    if r.pct(rich):
        sp.dropped_events_count = 1 + r.below(9)
    if r.pct(rich):
        sp.dropped_links_count = 1 + r.below(9)
    if r.pct(rich):
        sp.flags = UInt32(1 + r.below(511))
    return sp^


def rand_span_groups(mut r: Rng, rich: Int) -> List[SpanGroup]:
    var out = List[SpanGroup]()
    for _ in range(1 + r.below(3)):
        var g = SpanGroup(rand_resource(r, rich), rand_scope(r, rich))
        for _ in range(1 + r.below(5)):
            g.spans.append(rand_span(r, rich))
        out.append(g^)
    return out^


def rand_exemplar(mut r: Rng, rich: Int) -> Exemplar:
    var e: Exemplar
    var k = r.below(3)
    if k == 0:
        e = Exemplar(r.below(1000) - 500, r.time())
    elif k == 1:
        e = Exemplar(r.f64(), r.time())
    else:
        e = Exemplar(time_unix_nano=r.time())
    e.trace_id = rand_id(r, 16)
    e.span_id = rand_id(r, 8)
    e.filtered_attributes = rand_attrs(r, 2)
    return e^


def _exemplars(mut r: Rng, rich: Int) -> List[Exemplar]:
    var out = List[Exemplar]()
    if r.pct(rich):
        for _ in range(1 + r.below(3)):
            out.append(rand_exemplar(r, rich))
    return out^


def _buckets_into(mut r: Rng, mut offset: Int, mut counts: List[UInt64]):
    if r.pct(70):
        offset = r.below(40) - 20
        for _ in range(1 + r.below(5)):
            counts.append(UInt64(r.below(100)))


def rand_metric(mut r: Rng, rich: Int) -> Metric:
    var kind = 1 + r.below(5)
    var name = "m" + String(r.below(6))
    var m: Metric
    if kind == MetricKind.GAUGE:
        m = Metric.gauge(name)
    elif kind == MetricKind.SUM:
        m = Metric.sum(name, 1 + r.below(2), r.pct(50))
    elif kind == MetricKind.HISTOGRAM:
        m = Metric.histogram(name, 1 + r.below(2))
    elif kind == MetricKind.EXP_HISTOGRAM:
        m = Metric.exp_histogram(name, 1 + r.below(2))
    else:
        m = Metric.summary(name)
    if r.pct(40):
        m.description = _word(r, 4)
    if r.pct(40):
        m.unit = "ms"
    if r.pct(rich):
        m.metadata = rand_attrs(r, 2)
    for _ in range(1 + r.below(3)):
        var t = r.time()
        var st = r.time() if r.pct(60) else UInt64(0)
        var fl = UInt32(r.below(2)) if r.pct(rich) else UInt32(0)
        if kind == MetricKind.GAUGE or kind == MetricKind.SUM:
            var p: NumberDataPoint
            if r.pct(50):
                p = NumberDataPoint(r.below(2_000_000) - 1_000_000, t)
            else:
                p = NumberDataPoint(r.f64(), t)
            p.start_time_unix_nano = st
            p.flags = fl
            p.attributes = rand_attrs(r, 2)
            p.exemplars = _exemplars(r, rich)
            m.number_points.append(p^)
        elif kind == MetricKind.HISTOGRAM:
            var p = HistogramDataPoint(t)
            p.start_time_unix_nano = st
            p.flags = fl
            p.count = UInt64(r.below(1000))
            p.has_sum = r.pct(70)
            p.sum = r.f64() if p.has_sum else 0.0
            for _ in range(r.below(4)):
                p.explicit_bounds.append(Float64(len(p.explicit_bounds) * 10) + 0.5)
            for _ in range(len(p.explicit_bounds) + 1):
                p.bucket_counts.append(UInt64(r.below(100)))
            if r.pct(50):
                p.has_min = True
                p.min = r.f64()
            if r.pct(50):
                p.has_max = True
                p.max = r.f64()
            p.attributes = rand_attrs(r, 2)
            p.exemplars = _exemplars(r, rich)
            m.histogram_points.append(p^)
        elif kind == MetricKind.EXP_HISTOGRAM:
            var p = ExpHistogramDataPoint(t)
            p.start_time_unix_nano = st
            p.flags = fl
            p.count = UInt64(r.below(1000))
            p.has_sum = r.pct(70)
            p.sum = r.f64() if p.has_sum else 0.0
            p.scale = r.below(21) - 10
            p.zero_count = UInt64(r.below(10))
            if r.pct(rich):
                p.zero_threshold = Float64(r.below(100)) / 1024.0
            _buckets_into(r, p.positive.offset, p.positive.bucket_counts)
            _buckets_into(r, p.negative.offset, p.negative.bucket_counts)
            if r.pct(50):
                p.has_min = True
                p.min = r.f64()
            if r.pct(50):
                p.has_max = True
                p.max = r.f64()
            p.attributes = rand_attrs(r, 2)
            p.exemplars = _exemplars(r, rich)
            m.exp_histogram_points.append(p^)
        else:
            var p = SummaryDataPoint(t)
            p.start_time_unix_nano = st
            p.flags = fl
            p.count = UInt64(r.below(1000))
            p.sum = r.f64()
            for q in range(r.below(4)):
                p.quantiles.append(ValueAtQuantile(Float64(q) / 4.0, r.f64()))
            p.attributes = rand_attrs(r, 2)
            m.summary_points.append(p^)
    return m^


def rand_metric_groups(mut r: Rng, rich: Int) -> List[MetricGroup]:
    var out = List[MetricGroup]()
    for _ in range(1 + r.below(3)):
        var g = MetricGroup(rand_resource(r, rich), rand_scope(r, rich))
        for _ in range(1 + r.below(4)):
            g.metrics.append(rand_metric(r, rich))
        out.append(g^)
    return out^
