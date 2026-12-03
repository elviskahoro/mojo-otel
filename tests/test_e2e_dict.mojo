"""E2E-DICT-001: 600 log records, 600 spans and 600 metric points (attribute
keys all distinct, so the u8 `key` dictionary overflows to u16 mid-stream and
forces a schema reset; many batches, delta dictionaries) are sent with
dictionary-encoded OTAP columns and decoded exactly by the real OpenTelemetry
Collector (contrib otelarrow receiver, file exporter JSON compared with the
data sent). No reconnects: the reset happens inside the gRPC stream."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.pyref.dict_data import dict_log, dict_metric, dict_span
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh(
        "rm -f /tmp/otelcol_dict_logs.jsonl /tmp/otelcol_dict_traces.jsonl"
        " /tmp/otelcol_dict_metrics.jsonl"
    )
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_dict.yaml >"
        " /tmp/otelcol_dict.log 2>&1 & echo $! > /tmp/otelcol_dict.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_dict.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_dict.log")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-dict")))

    var lx = OtapLogExporter("127.0.0.1", 14407, res, batch_size=20)
    for i in range(600):
        lx.emit(dict_log(i))
    lx.shutdown()
    var tx = OtapTraceExporter("127.0.0.1", 14407, res, batch_size=20)
    for i in range(600):
        tx.emit(dict_span(i))
    tx.shutdown()
    var mx = OtapMetricExporter("127.0.0.1", 14407, res, batch_size=20)
    for i in range(600):
        mx.emit(dict_metric(i))
    mx.shutdown()

    var good = lx.exported == 600 and lx.dropped == 0 and lx.reconnects == 0
    good = good and tx.exported == 600 and tx.dropped == 0 and tx.reconnects == 0
    good = good and mx.exported == 600 and mx.dropped == 0 and mx.reconnects == 0
    var resets = lx.src.encoder.log_attrs.resets
    resets += tx.src.encoder.span_attrs.resets
    resets += mx.src.encoder.number_attrs.resets
    sleep_ms(2000)
    var rc = sh("python3 -I tests/pyref/check_dict_collector.py 600")
    _ = sh("kill $(cat /tmp/otelcol_dict.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(resets == 3, "one schema reset per signal (key u8 -> u16)")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_dict.log")
    print("E2E-DICT-001 ok")
