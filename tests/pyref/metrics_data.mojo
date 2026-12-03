"""Reference metrics shared by the metric tests; mirrors
tests/pyref/check_otap_metrics_data.py."""

from mojo_otel.sdk.metrics import (
    HistogramDataPoint,
    Metric,
    NumberDataPoint,
    Temporality,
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
