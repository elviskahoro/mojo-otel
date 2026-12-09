"""E2E-OTLP-METRIC-001: metrics produced through the Meter API (counter,
up-down counter, histogram, gauge; cumulative and delta; two collections) sent
to the real OpenTelemetry Collector decode as expected (names, units,
temporality, monotonic flag, values, bucket counts, attributes, timestamps)."""

from mojo_otel.otlp.http_metric_exporter import HttpMetricExporter
from mojo_otel.sdk.meter import *
from mojo_otel.sdk.metrics import Temporality
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.test_otlp_metric import all_kinds
from tests.pyref.harness import check, sh, sleep_ms


def route(v: String) -> List[KeyValue]:
    var l = List[KeyValue]()
    l.append(KeyValue("route", AnyValue(v)))
    l.append(KeyValue("a", AnyValue(1)))
    return l^


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_otlp_metrics.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_otlp.yaml >"
        " /tmp/otelcol_otlp_m.log 2>&1 & echo $! > /tmp/otelcol_otlp_m.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_otlp_m.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_otlp_m.log")

    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("meter-demo")))
    var p = MeterProvider()
    var m = p.meter("e2e")
    var reqs = m.counter(p, "meter.requests", "1", "requests")
    p.set_temporality(InstrumentKind.UP_DOWN_COUNTER, Temporality.DELTA)
    p.set_temporality(InstrumentKind.HISTOGRAM, Temporality.DELTA)
    var inflight = m.up_down_counter(p, "meter.inflight", "{req}")
    var b = List[Float64]()
    b.append(10.0)
    b.append(100.0)
    var lat = m.histogram(p, "meter.latency", "ms", "", b^)
    var temp = m.gauge(p, "meter.temp", "Cel")
    var rd = MetricReader(
        HttpMetricExporter("http://127.0.0.1:14397", res), NoCallbacks(), 1
    )

    var t0 = now_unix_nano()
    _ = reqs.add(p, 5, route("x"))
    _ = reqs.add(p, 2, route("x"))
    inflight.add(p, 4)
    inflight.add(p, -1)
    for v in [5.0, 50.0, 500.0]:
        lat.record(p, v)
    temp.record(p, 21.5)
    rd.force_flush(p)
    _ = reqs.add(p, 3, route("x"))
    inflight.add(p, -2)
    lat.record(p, 20.0)
    temp.record(p, 22.5)
    rd.force_flush(p)
    var t1 = now_unix_nano()
    rd.shutdown(p)
    # every other kind (exp histogram, summary, exemplars, flags) built by hand
    var res2 = Resource()
    res2.attributes.append(KeyValue("service.name", AnyValue("mt")))
    var hx = HttpMetricExporter("http://127.0.0.1:14397", res2)
    for m in all_kinds():
        hx.emit(m.copy())
    hx.shutdown()
    var good = (
        rd.exporter.exported == 10
        and rd.exporter.dropped == 0
        and hx.exported == 5
        and hx.dropped == 0
    )
    sleep_ms(1500)
    _ = sh(
        "grep meter-demo /tmp/otelcol_otlp_metrics.jsonl >"
        " /tmp/otelcol_otlp_metrics_a.jsonl"
    )
    _ = sh(
        "grep '\"mt\"' /tmp/otelcol_otlp_metrics.jsonl >"
        " /tmp/otelcol_otlp_metrics_b.jsonl"
    )
    var rc2 = sh(
        "python3 -I tests/pyref/check_otlp_metric.py /tmp/otelcol_otlp_metrics_b.jsonl"
        " --e2e"
    )
    var rc = sh(
        "python3 -I tests/pyref/check_meter_collector.py"
        " /tmp/otelcol_otlp_metrics_a.jsonl "
        + String(t0)
        + " "
        + String(t1)
    )
    _ = sh("kill $(cat /tmp/otelcol_otlp_m.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(rc2 == 0, "all-kinds collector output mismatch")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_otlp_m.log")
    print("E2E-OTLP-METRIC-001 ok")
