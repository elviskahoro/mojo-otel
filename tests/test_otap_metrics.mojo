"""OTAP-METRIC-001: UNIVARIATE_METRICS/NUMBER_DATA_POINTS/HISTOGRAM_DATA_POINTS,
*_DP_ATTRS and RESOURCE_ATTRS payloads decode with pyarrow, with delta ids,
quasi-delta attribute parents, list columns and values matching the input.
OTAP-METRIC-002: second batch on the same encoder omits the schema message and
every payload type has its own schema_id."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from tests.pyref.metrics_data import make_metrics


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    var enc = OtapMetricsEncoder()
    for batch in range(2):
        var bar = enc.encode(res, Scope(), make_metrics(batch))
        write_file("/tmp/otap_metrics_bar" + String(batch) + ".pb", bar.encode())
    run_checker(
        "check_otap_metrics.py",
        "/tmp/otap_metrics_bar0.pb",
        "/tmp/otap_metrics_bar1.pb",
    )
    print("OTAP-METRIC-001/002 ok")
