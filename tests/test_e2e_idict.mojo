"""E2E-IDICT-001: 600 log records (severity_number 0..4193 and int bodies /
attributes incl. Int64 MIN/MAX), 600 spans (status.code, int attributes) and 600
gauges with int / double / value-less exemplars are sent with integer
dictionary-encoded OTAP columns (u8 -> u16 schema reset mid-stream) and decoded
exactly by the real OpenTelemetry Collector (contrib otelarrow receiver, file
exporter JSON compared with the data sent)."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.pyref.idict_data import idict_log, idict_metric, idict_span
from tests.pyref.dfe import dfe_down, dfe_up
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    dfe_up("idict", 14437)
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-idict")))

    var lx = OtapLogExporter("127.0.0.1", 14437, res, batch_size=20)
    for i in range(600):
        lx.emit(idict_log(i))
    lx.shutdown()
    var tx = OtapTraceExporter("127.0.0.1", 14437, res, batch_size=20)
    for i in range(600):
        tx.emit(idict_span(i))
    tx.shutdown()
    var mx = OtapMetricExporter("127.0.0.1", 14437, res, batch_size=20)
    for i in range(600):
        mx.emit(idict_metric(i))
    mx.shutdown()

    var good = lx.exported == 600 and lx.dropped == 0 and lx.reconnects == 0
    good = good and tx.exported == 600 and tx.dropped == 0 and tx.reconnects == 0
    good = good and mx.exported == 600 and mx.dropped == 0 and mx.reconnects == 0
    var resets = lx.src.encoder.logs.resets
    sleep_ms(2000)
    _ = sh("cat /tmp/dfe_idict_logs_*.jsonl > /tmp/otelcol_idict_logs.jsonl")
    _ = sh("cat /tmp/dfe_idict_traces_*.jsonl > /tmp/otelcol_idict_traces.jsonl")
    _ = sh("cat /tmp/dfe_idict_metrics_*.jsonl > /tmp/otelcol_idict_metrics.jsonl")
    var rc = sh("python3 -I tests/pyref/check_idict_collector.py 600")
    dfe_down("idict")
    check(good, "exporter counters")
    check(resets >= 1, "severity_number u8 -> u16 schema reset")
    check(rc == 0, "engine output mismatch; see /tmp/dfe_idict.log")
    print("E2E-IDICT-001 ok")
