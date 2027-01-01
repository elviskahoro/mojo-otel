"""E2E-DFE-001: OUR OTAP metrics encoder with METRIC_ATTRS (payload 26) -> the
REAL Rust otap-dataflow receiver (tests/pyref/dfe_modelgaps.yaml, port 15100) ->
file exporter. Unlike the Go otelarrow receiver (issue #4, otel-arrow#5005), the
Rust receiver must accept the batch and keep `Metric.metadata`.
"""

from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.stream import OtapSource, OtapStream
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.metrics import MetricGroup
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check, sh, sleep_ms
from tests.pyref.rand_models import Rng, rand_metric_groups

comptime METRICS_PATH = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowMetricsService/ArrowMetrics"
)


struct _AttrMetricSrc(Movable, OtapSource):
    """Metrics with `emit_metric_attrs` on (METRIC_ATTRS, payload 26)."""

    var enc: OtapMetricsEncoder
    var batches: List[List[MetricGroup]]

    def __init__(out self):
        self.enc = OtapMetricsEncoder()
        self.enc.emit_metric_attrs = True
        self.batches = List[List[MetricGroup]]()

    def reset(mut self):
        self.enc = OtapMetricsEncoder()
        self.enc.emit_metric_attrs = True

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.enc.encode_groups(self.batches[idx])


def test_metric_attrs_accepted() raises:
    var r = Rng(4242)
    var mg = rand_metric_groups(r, 30)
    var tagged = 0
    for g in range(len(mg)):
        for m in range(len(mg[g].metrics)):
            mg[g].metrics[m].metadata = List[KeyValue]()
            mg[g].metrics[m].metadata.append(
                KeyValue("probe_key", AnyValue("probe_val"))
            )
            tagged += 1
    check(tagged > 0, "probe needs at least one metric")
    print("tagged metrics sent:", tagged)
    var src = _AttrMetricSrc()
    src.batches.append(mg^)
    var st = OtapStream("127.0.0.1", 15100, METRICS_PATH)
    st.max_retries = 1
    var sizes = List[Int]()
    sizes.append(1)
    st.send_all(src, sizes)
    st.shutdown()
    check(
        st.exported == 1 and st.dropped == 0,
        "Rust receiver rejected a batch carrying METRIC_ATTRS",
    )
    var seen = False
    for _ in range(100):
        if sh("grep -q probe_val /tmp/dfe_modelgaps_metrics_*.jsonl 2>/dev/null") == 0:
            seen = True
            break
        sleep_ms(100)
    check(seen, "Metric.metadata did not reach the file exporter output")
    # exactly one entry per tagged metric (otel-arrow#5159: duplicated across metrics)
    check(
        sh(
            "test $(cat /tmp/dfe_modelgaps_metrics_*.jsonl | grep -o probe_val | wc -l)"
            " -eq "
            + String(tagged)
        )
        == 0,
        "Metric.metadata entry count != tagged metric count",
    )
    print("E2E-DFE-001 ok: Rust receiver accepts METRIC_ATTRS and keeps metadata")


def main() raises:
    check(sh("bash scripts/build_dfe.sh") == 0, "build df_engine")
    _ = sh("rm -f /tmp/dfe_modelgaps_*.jsonl")
    _ = sh(
        "build/dfe/df_engine --config tests/pyref/dfe_modelgaps.yaml >"
        " /tmp/dfe.log 2>&1 & echo $! > /tmp/dfe.pid"
    )
    sleep_ms(3000)
    try:
        test_metric_attrs_accepted()
    finally:
        _ = sh("kill $(cat /tmp/dfe.pid) 2>/dev/null")
