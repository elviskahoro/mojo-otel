"""SDK-VIEW-E2E-001: view-renamed/filtered/re-aggregated metrics, exponential
histograms (checked bucket-for-bucket against the Python reference
tests/pyref/expref.py) and exemplars linked to spans made with the Tracer are
sent over OTAP to the real OpenTelemetry Collector; its decoded JSON must match."""

from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.exemplar import ExemplarFilter
from mojo_otel.sdk.meter import *
from mojo_otel.sdk.tracer import TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from mojo_otel.sdk.views import View
from tests.pyref.expgen import gen
from tests.pyref.harness import check, sh, sleep_ms


def attrs2(route: String, user: String) -> List[KeyValue]:
    var l = List[KeyValue]()
    l.append(KeyValue("route", AnyValue(route)))
    l.append(KeyValue("user", AnyValue(user)))
    return l^


def exp_view(name: String, size: Int, scale: Int, zt: Float64) -> View:
    var v = View(name)
    v.exponential_histogram(size, scale, zt)
    return v^


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_views_metrics.jsonl /tmp/otelcol_views_traces.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_views.yaml >"
        " /tmp/otelcol_views.log 2>&1 & echo $! > /tmp/otelcol_views.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_views.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_views.log")

    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("views-e2e")))
    var tp = TracerProvider(
        OtapTraceExporter("127.0.0.1", 14457, res), UInt64(11), batch_size=8
    )
    var tr = tp.tracer("e2e")

    var p = MeterProvider()
    # views
    var rv = View(
        "reqs", InstrumentKind.COUNTER, "requests_total", "Requests served", "{request}"
    )
    var keys = List[String]()
    keys.append("route")
    rv.keep_attributes(keys^)
    p.add_view(rv^)
    var lv = View("reqs", -1, "requests_last")
    lv.last_value()
    p.add_view(lv^)
    var dv = View("secret")
    dv.drop()
    p.add_view(dv^)
    var hv = View("dur", -1, "duration_ms")
    var hb = List[Float64]()
    hb.append(10.0)
    hb.append(100.0)
    hv.explicit_histogram(hb^)
    p.add_view(hv^)
    p.add_view(exp_view("lat_wide", 160, 20, 0.0))
    p.add_view(exp_view("lat_tiny", 4, 3, 0.0))
    p.add_view(exp_view("lat_zthr", 64, 10, 0.001))
    p.add_view(exp_view("lat_ex", 160, 20, 0.0))
    p.enable_exemplars(ExemplarFilter.TRACE_BASED)

    var m = p.meter("e2e")
    var reqs = m.counter(p, "reqs", "1", "requests")
    var secret = m.counter(p, "secret")
    var dur = m.histogram(p, "dur", "ms")
    var wide = m.histogram(p, "lat_wide")
    var tiny = m.histogram(p, "lat_tiny")
    var zthr = m.histogram(p, "lat_zthr")
    var lex = m.histogram(p, "lat_ex")

    var w = gen(1, 4000, -40, 80)
    for i in range(len(w)):
        wide.record(p, w[i])
    var t = gen(2, 1500, -8, 16)
    for i in range(len(t)):
        tiny.record(p, t[i])
    var z = gen(4, 2000, -20, 30)
    for i in range(len(z)):
        zthr.record(p, z[i])
    _ = secret.add(p, 1)

    var rd = MetricReader(OtapMetricExporter("127.0.0.1", 14457, res), NoCallbacks(), 1)
    with tr.in_span("handle"):
        p.set_span_context(tr.current())
        _ = reqs.add(p, 3, attrs2("/a", "u1"))
        _ = reqs.add(p, 4, attrs2("/a", "u2"))
        _ = reqs.add(p, 5, attrs2("/b", "u3"))
        dur.record(p, 5.0)
        dur.record(p, 50.0)
        dur.record(p, 500.0)
        lex.record(p, 3.0)
        lex.record(p, 6.0)
        p.clear_span_context()
    rd.force_flush(p)
    rd.shutdown(p)
    tp.shutdown()
    var good = rd.exporter.dropped == 0
    sleep_ms(1500)
    var rc = sh(
        "python3 -I tests/pyref/check_views_collector.py"
        " /tmp/otelcol_views_metrics.jsonl /tmp/otelcol_views_traces.jsonl"
    )
    _ = sh("kill $(cat /tmp/otelcol_views.pid) 2>/dev/null")
    check(good, "exporter dropped data")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_views.log")
    print("SDK-VIEW-E2E-001 ok")
