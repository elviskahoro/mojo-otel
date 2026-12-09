"""OTAP-METRIC-E2E-002: summary, exponential histogram and exemplars (int and
double values, trace/span ids, filtered attributes, flags) in the same run are
decoded by the real collector exactly as sent (same JSON comparison).
OTAP-METRIC-E2E-001: gauges, sums and histograms (several metrics and data
points, str/int/double/bool attributes, three batches) sent with OTAP over gRPC
are accepted and decoded by the real OpenTelemetry Collector (contrib otelarrow
receiver). The collector's file exporter JSON is compared exactly with the
reference data."""

from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.pyref.harness import check, sh, sleep_ms
from tests.pyref.metrics_data import make_metrics, make_rich_metrics


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_metrics_out.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_metrics.yaml >"
        " /tmp/otelcol_metrics.log 2>&1 & echo $! > /tmp/otelcol_metrics.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_metrics.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_metrics.log")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var ex = OtapMetricExporter("127.0.0.1", 14337, res, batch_size=5)
    for b in range(3):
        for m in make_metrics(b):
            ex.emit(m.copy())
    for b in range(2):
        for m in make_rich_metrics(b):
            ex.emit(m.copy())
    ex.shutdown()
    var good = ex.exported == 15 + 12 and ex.dropped == 0 and ex.reconnects == 0
    sleep_ms(1500)
    var rc = sh(
        "python3 -I tests/pyref/check_otap_metrics_collector.py"
        " /tmp/otelcol_metrics_out.jsonl 3 2"
    )
    _ = sh("kill $(cat /tmp/otelcol_metrics.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_metrics.log")
    print("OTAP-METRIC-E2E-001/002 ok")
