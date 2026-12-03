"""OTAP-METRIC-003: SUMMARY_DATA_POINTS, EXP_HISTOGRAM_DATA_POINTS and their
*_DP_ATTRS, NUMBER/HISTOGRAM/EXP_HISTOGRAM_DP_EXEMPLARS with *_EXEMPLAR_ATTRS and
the `flags` column decode with pyarrow across two batches (schema once per
payload type), using the receiver's id decoders (delta ids, quasi-delta
attribute parents, exemplar parent_id keyed on int_value/double_value).
OTAP-METRIC-004: metric-level attributes are sent as METRIC_ATTRS only when
`emit_metric_attrs` is set."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from tests.pyref.metrics_data import make_rich_metrics


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    var enc = OtapMetricsEncoder()
    for batch in range(2):
        var bar = enc.encode(res, Scope(), make_rich_metrics(batch))
        write_file("/tmp/otap_rich_bar" + String(batch) + ".pb", bar.encode())
    var enc2 = OtapMetricsEncoder()
    enc2.emit_metric_attrs = True
    var ms = make_rich_metrics(0)
    ms[0].metadata.append(KeyValue("unit.hint", AnyValue("s")))
    ms[0].metadata.append(KeyValue("n", AnyValue(4)))
    ms[3].metadata.append(KeyValue("unit.hint", AnyValue("s")))
    var bar2 = enc2.encode(res, Scope(), ms)
    write_file("/tmp/otap_rich_bar_attrs.pb", bar2.encode())
    run_checker(
        "check_otap_metrics_rich.py",
        "/tmp/otap_rich_bar0.pb",
        "/tmp/otap_rich_bar1.pb,/tmp/otap_rich_bar_attrs.pb",
    )
    print("OTAP-METRIC-003/004 ok")
