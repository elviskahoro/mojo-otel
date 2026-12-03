"""Reference metrics shared by the metric tests; mirrors
tests/pyref/check_otap_metrics_data.py."""

from mojo_otel.sdk.metrics import (
    ExpHistogramDataPoint,
    Exemplar,
    HistogramDataPoint,
    Metric,
    NumberDataPoint,
    SummaryDataPoint,
    Temporality,
    ValueAtQuantile,
)
from mojo_otel.sdk.types import AnyValue, KeyValue

comptime BASE = 1_700_000_000_000_000_000


def make_metrics(b: Int) -> List[Metric]:
    var t = UInt64(BASE + b * 1000)
    var out = List[Metric]()

    var g = Metric.gauge("temp.gauge")
    g.description = "temperature"
    g.unit = "Cel"
    for k in range(3):
        var p = NumberDataPoint(20 + 10 * b + k, t + UInt64(k))
        p.attributes.append(KeyValue("host", AnyValue("h" + String(k % 2))))
        p.attributes.append(KeyValue("core", AnyValue(k)))
        p.attributes.append(KeyValue("ratio", AnyValue(0.25 * Float64(k))))
        p.attributes.append(KeyValue("up", AnyValue(k % 2 == 0)))
        g.number_points.append(p^)
    out.append(g^)

    var s = Metric.sum("req.total", Temporality.CUMULATIVE, True)
    s.unit = "1"
    for k in range(3):
        var p = NumberDataPoint(1.5 * Float64(k + 1) + Float64(b), t + UInt64(k))
        p.start_time_unix_nano = t - 500
        p.attributes.append(KeyValue("route", AnyValue("/r" + String(k))))
        s.number_points.append(p^)
    out.append(s^)

    var q = Metric.sum("queue.delta", Temporality.DELTA, False)
    for k in range(3):
        var p = NumberDataPoint(k - 1, t + UInt64(k))
        p.start_time_unix_nano = t - 10
        if k != 0:
            p.attributes.append(KeyValue("q", AnyValue("main")))
        q.number_points.append(p^)
    out.append(q^)

    var h = Metric.histogram("latency", Temporality.DELTA)
    h.description = "request latency"
    h.unit = "ms"
    for k in range(2):
        var p = HistogramDataPoint(t + UInt64(k))
        p.start_time_unix_nano = t - 20
        p.count = UInt64(k + 1 + 2 + 3 + b + 4)
        p.sum = 10.5 * Float64(k + 1)
        p.explicit_bounds.append(1.0)
        p.explicit_bounds.append(5.0)
        p.explicit_bounds.append(10.0)
        p.bucket_counts.append(UInt64(k + 1))
        p.bucket_counts.append(2)
        p.bucket_counts.append(3)
        p.bucket_counts.append(UInt64(b + 4))
        if k == 0:
            p.has_min = True
            p.min = 0.5
            p.has_max = True
            p.max = 12.0
        p.attributes.append(KeyValue("method", AnyValue("GET" if k == 0 else "POST")))
        p.attributes.append(KeyValue("code", AnyValue(200 + k)))
        h.histogram_points.append(p^)
    out.append(h^)

    var l = Metric.gauge("load")
    l.number_points.append(NumberDataPoint(0.5 + Float64(b), t))
    out.append(l^)
    return out^


def ident(n: Int, seed: Int) -> List[UInt8]:
    """n bytes seed*16 + i (trace ids n=16, span ids n=8)."""
    var out = List[UInt8]()
    for i in range(n):
        out.append(UInt8((seed * 16 + i) & 255))
    return out^


def ex_int(
    v: Int, t: UInt64, seed: Int = 0
) -> Exemplar:
    var e = Exemplar(v, t)
    if seed > 0:
        e.trace_id = ident(16, seed)
        e.span_id = ident(8, seed)
    return e^


def ex_dbl(v: Float64, t: UInt64, seed: Int = 0) -> Exemplar:
    var e = Exemplar(v, t)
    if seed > 0:
        e.trace_id = ident(16, seed)
        e.span_id = ident(8, seed)
    return e^


def make_rich_metrics(b: Int) -> List[Metric]:
    """Summary, exponential histogram, exemplars (int/double, trace/span ids,
    filtered attributes, equal consecutive values) and flags. Mirrors
    `rich` in check_otap_metrics_data.py."""
    var t = UInt64(BASE + b * 1000 + 500000)
    var out = List[Metric]()

    var g = Metric.gauge("ex.gauge")
    g.unit = "1"
    var p0 = NumberDataPoint(7, t)
    p0.attributes.append(KeyValue("k", AnyValue("a")))
    var e = ex_int(100, t - 5, 1)
    e.filtered_attributes.append(KeyValue("filter", AnyValue("x")))
    e.filtered_attributes.append(KeyValue("n", AnyValue(1 + b)))
    p0.exemplars.append(e^)
    p0.exemplars.append(ex_int(100, t - 4, 2))
    e = ex_dbl(2.5, t - 3)
    e.filtered_attributes.append(KeyValue("d", AnyValue(True)))
    p0.exemplars.append(e^)
    g.number_points.append(p0^)
    var p1 = NumberDataPoint(8, t + 1)
    p1.flags = 1
    e = ex_int(100, t, 1)
    e.filtered_attributes.append(KeyValue("filter", AnyValue("y")))
    p1.exemplars.append(e^)
    g.number_points.append(p1^)
    var p2 = NumberDataPoint(9, t + 2)
    p2.exemplars.append(ex_int(100, t + 1, 3))
    p2.exemplars.append(ex_int(101, t + 2))
    g.number_points.append(p2^)
    g.number_points.append(NumberDataPoint(10, t + 3))
    var p4 = NumberDataPoint(1.0, t + 4)
    p4.exemplars.append(ex_dbl(2.5, t + 3, 4))
    p4.exemplars.append(ex_dbl(2.5, t + 4, 5))
    g.number_points.append(p4^)
    out.append(g^)

    var s = Metric.sum("ex.sum", Temporality.CUMULATIVE, True)
    for k in range(2):
        var p = NumberDataPoint(0.5 * Float64(k + 1), t + UInt64(k))
        p.start_time_unix_nano = t - 100
        p.attributes.append(KeyValue("route", AnyValue("/e" + String(k))))
        p.exemplars.append(ex_dbl(0.25, t + UInt64(k) - 1, 6 + k))
        p.exemplars.append(ex_int(3 + b, t + UInt64(k)))
        s.number_points.append(p^)
    out.append(s^)

    var h = Metric.histogram("ex.hist", Temporality.DELTA)
    h.unit = "ms"
    var hp = HistogramDataPoint(t)
    hp.start_time_unix_nano = t - 50
    hp.count = 3
    hp.sum = 6.0
    hp.explicit_bounds.append(2.0)
    hp.bucket_counts.append(1)
    hp.bucket_counts.append(2)
    hp.flags = 1
    hp.attributes.append(KeyValue("method", AnyValue("GET")))
    e = ex_dbl(1.5, t - 1, 8)
    e.filtered_attributes.append(KeyValue("user", AnyValue("u1")))
    hp.exemplars.append(e^)
    hp.exemplars.append(ex_dbl(1.5, t - 2, 9))
    h.histogram_points.append(hp^)
    var hq = HistogramDataPoint(t + 1)
    hq.count = 1
    hq.sum = 9.0
    hq.explicit_bounds.append(2.0)
    hq.bucket_counts.append(0)
    hq.bucket_counts.append(1)
    hq.exemplars.append(ex_int(9, t))
    h.histogram_points.append(hq^)
    out.append(h^)

    var x = Metric.exp_histogram("ex.exp", Temporality.DELTA)
    x.unit = "s"
    var x0 = ExpHistogramDataPoint(t)
    x0.start_time_unix_nano = t - 10
    x0.count = 10
    x0.sum = 15.5
    x0.scale = 2
    x0.zero_count = 1
    x0.zero_threshold = 0.001
    x0.positive.offset = -3
    x0.positive.bucket_counts.append(1)
    x0.positive.bucket_counts.append(2)
    x0.positive.bucket_counts.append(3)
    x0.negative.offset = 2
    x0.negative.bucket_counts.append(1)
    x0.negative.bucket_counts.append(2)
    x0.has_min = True
    x0.min = -4.0
    x0.has_max = True
    x0.max = 9.0
    x0.attributes.append(KeyValue("a", AnyValue("b")))
    x0.attributes.append(KeyValue("n", AnyValue(b)))
    e = ex_dbl(3.5, t - 1, 10)
    e.filtered_attributes.append(KeyValue("fa", AnyValue(0.5)))
    x0.exemplars.append(e^)
    x.exp_histogram_points.append(x0^)
    var x1 = ExpHistogramDataPoint(t + 1)
    x1.count = 5
    x1.sum = 5.0
    x1.scale = -1
    x1.positive.bucket_counts.append(5)
    x1.flags = 1
    x.exp_histogram_points.append(x1^)
    var x2 = ExpHistogramDataPoint(t + 2)
    x2.count = 2
    x2.sum = 10.75
    x2.scale = 0
    x2.attributes.append(KeyValue("a", AnyValue("b")))
    x2.positive.offset = 7
    x2.positive.bucket_counts.append(2)
    x2.exemplars.append(ex_dbl(3.5, t + 1, 11))
    x2.exemplars.append(ex_dbl(7.25, t + 2))
    x.exp_histogram_points.append(x2^)
    out.append(x^)

    var m = Metric.summary("ex.summary")
    m.unit = "ms"
    m.description = "summary"
    var s0 = SummaryDataPoint(t)
    s0.start_time_unix_nano = t - 20
    s0.count = 5
    s0.sum = 12.5
    s0.quantiles.append(ValueAtQuantile(0.0, 0.1))
    s0.quantiles.append(ValueAtQuantile(0.5, 2.0))
    s0.quantiles.append(ValueAtQuantile(0.99, 9.5))
    s0.quantiles.append(ValueAtQuantile(1.0, 10.0))
    s0.attributes.append(KeyValue("svc", AnyValue("a")))
    s0.attributes.append(KeyValue("n", AnyValue(3)))
    m.summary_points.append(s0^)
    var s1 = SummaryDataPoint(t + 1)
    s1.flags = 1
    m.summary_points.append(s1^)
    var s2 = SummaryDataPoint(t + 2)
    s2.count = 1
    s2.sum = 1.0
    s2.quantiles.append(ValueAtQuantile(0.5, 1.0))
    s2.attributes.append(KeyValue("svc", AnyValue("a")))
    s2.attributes.append(KeyValue("n", AnyValue(3)))
    m.summary_points.append(s2^)
    out.append(m^)

    var l = Metric.gauge("plain.gauge")
    l.number_points.append(NumberDataPoint(1, t))
    out.append(l^)
    return out^
