"""OTLP-METRIC-001: every metric kind (gauge, sum, histogram, exponential
histogram, summary) with exemplars, flags, uint64 counts and int64 values encodes
to JSON that a Python parse of the received body matches; POST to /v1/metrics.
OTLP-METRIC-002: batching flushes at batch_size.
OTLP-METRIC-003: permanent 4xx drops.
OTLP-METRIC-004: retry with Retry-After / backoff, exported once.
OTLP-METRIC-005: non-finite doubles encode as the proto3 JSON strings."""

from mojo_otel.otlp.http_metric_exporter import HttpMetricExporter
from mojo_otel.otlp.json_metrics import encode_metrics
from mojo_otel.sdk.metrics import *
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from tests.pyref.harness import check, sh, sleep_ms


def rep(n: Int, v: UInt8) -> List[UInt8]:
    var l = List[UInt8]()
    for _ in range(n):
        l.append(v)
    return l^


def all_kinds() -> List[Metric]:
    var out = List[Metric]()
    var g = Metric.gauge("g")
    g.unit = "By"
    g.description = "gauge d"
    var p = NumberDataPoint(-5, 1700000000000000009)
    p.attributes.append(KeyValue("a", AnyValue("x")))
    p.flags = 1
    var e = Exemplar(42, 1700000000000000010)
    e.trace_id = rep(16, 1)
    e.span_id = rep(8, 2)
    e.filtered_attributes.append(KeyValue("fa", AnyValue(True)))
    p.exemplars.append(e^)
    g.number_points.append(p^)
    out.append(g^)

    var s = Metric.sum("s", Temporality.DELTA, True)
    var sp = NumberDataPoint(2.5, 1700000000000000002)
    sp.start_time_unix_nano = 1700000000000000001
    s.number_points.append(sp^)
    out.append(s^)

    var h = Metric.histogram("h", Temporality.CUMULATIVE)
    var hp = HistogramDataPoint(1700000000000000003)
    hp.count = 6
    hp.sum = 12.25
    hp.bucket_counts.append(1)
    hp.bucket_counts.append(2)
    hp.bucket_counts.append(3)
    hp.explicit_bounds.append(1.0)
    hp.explicit_bounds.append(10.0)
    hp.has_min = True
    hp.min = 0.5
    hp.has_max = True
    hp.max = 11.0
    hp.exemplars.append(Exemplar(3.5, 1700000000000000004))
    h.histogram_points.append(hp^)
    out.append(h^)

    var eh = Metric.exp_histogram("eh", Temporality.DELTA)
    var ep = ExpHistogramDataPoint(1700000000000000005)
    ep.count = 15
    ep.sum = -1.5
    ep.scale = 3
    ep.zero_count = 2
    ep.zero_threshold = 0.001
    ep.positive.offset = -4
    ep.positive.bucket_counts.append(1)
    ep.positive.bucket_counts.append(0)
    ep.positive.bucket_counts.append(5)
    ep.negative.offset = 2
    ep.negative.bucket_counts.append(7)
    ep.has_min = True
    ep.min = -9.0
    ep.has_max = True
    ep.max = 8.0
    eh.exp_histogram_points.append(ep^)
    out.append(eh^)

    var sm = Metric.summary("sm")
    var smp = SummaryDataPoint(1700000000000000006)
    smp.count = 10
    smp.sum = 100.5
    smp.quantiles.append(ValueAtQuantile(0.0, 1.0))
    smp.quantiles.append(ValueAtQuantile(0.5, 5.0))
    smp.quantiles.append(ValueAtQuantile(1.0, 20.0))
    sm.summary_points.append(smp^)
    out.append(sm^)
    return out^


def main() raises:
    _ = sh("rm -rf /tmp/mo_otm && mkdir -p /tmp/mo_otm")
    _ = sh(
        "python3 -I tests/pyref/otlp_http_server.py 18311 /tmp/mo_otm/out"
        " >/tmp/mo_otm/s.log 2>&1 & echo $! > /tmp/mo_otm/s.pid"
    )
    _ = sh(
        "python3 -I tests/pyref/otlp_http_retry_server.py 18312 /tmp/mo_otm/rt"
        " '503:1,200' >/tmp/mo_otm/r.log 2>&1 & echo $! > /tmp/mo_otm/r.pid"
    )
    sleep_ms(1500)
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mt")))
    var ex = HttpMetricExporter("http://127.0.0.1:18311", res, batch_size=5)
    var ms = all_kinds()
    # uint64 counts beyond int64 must survive as decimal strings
    ms[2].histogram_points[0].count = UInt64.MAX
    for i in range(4):
        ex.emit(ms[i].copy())
    check(ex.exported == 0, "METRIC-002 buffered")
    ex.emit(ms[4].copy())
    check(ex.exported == 5 and ex.dropped == 0, "METRIC-002 flushed")
    print("OTLP-METRIC-002 ok")
    check(
        sh('test "$(cat /tmp/mo_otm/out/0.path)" = /v1/metrics') == 0, "METRIC-001 path"
    )
    check(
        sh("python3 -I tests/pyref/check_otlp_metric.py /tmp/mo_otm/out/0.body") == 0,
        "METRIC-001 body",
    )
    print("OTLP-METRIC-001 ok")

    var bad = HttpMetricExporter("http://127.0.0.1:18311/nope", res, batch_size=1)
    bad.emit(Metric.gauge("x"))
    check(bad.dropped == 1, "METRIC-003")
    print("OTLP-METRIC-003 ok")

    var rt = HttpMetricExporter("http://127.0.0.1:18312", res, retry_after_cap_us=50000)
    var gm = Metric.gauge("x")
    gm.number_points.append(NumberDataPoint(1))
    rt.emit(gm^)
    rt.flush()
    check(rt.exported == 1 and rt.dropped == 0, "METRIC-004 counters")
    check(sh('test "$(cat /tmp/mo_otm/rt/requests)" = 2') == 0, "METRIC-004 requests")
    print("OTLP-METRIC-004 ok")

    var big = Float64(1e308)
    var nf = Metric.gauge("nf")
    nf.number_points.append(NumberDataPoint(big * 10.0))
    nf.number_points.append(NumberDataPoint(-big * 10.0))
    var l = List[Metric]()
    l.append(nf^)
    var body = encode_metrics(res, Scope(), l)
    check(
        '"asDouble":"Infinity"' in body and '"asDouble":"-Infinity"' in body,
        "METRIC-005 " + body,
    )
    print("OTLP-METRIC-005 ok")
    _ = sh("kill $(cat /tmp/mo_otm/s.pid /tmp/mo_otm/r.pid) 2>/dev/null")
