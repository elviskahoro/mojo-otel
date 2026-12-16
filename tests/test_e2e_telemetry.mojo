"""TEL-001: Telemetry facade sends logs, spans and metrics to the real Collector
over OTAP in one program; collector JSON confirms all three signals."""

from mojo_otel.telemetry import Telemetry
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.dfe import dfe_down, dfe_up
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    dfe_up("telemetry", 14387)
    var t = Telemetry("127.0.0.1", 14387, "tel-demo", dict_parent_span_id=False)
    t.logger.info("hello from telemetry")
    var tr = t.tracer("tel-test")
    var span = tr.start_span("work")
    span.set_attribute("k", "v")
    span.end()
    var m = t.meter("tel-test")
    var c = m.counter(t.meters, "requests", "1", "request count", True)
    c.add(t.meters, 3, List[KeyValue]())
    t.shutdown()
    sleep_ms(1500)
    _ = sh("cat /tmp/dfe_telemetry_logs_*.jsonl > /tmp/otelcol_tel_logs.jsonl")
    _ = sh("cat /tmp/dfe_telemetry_traces_*.jsonl > /tmp/otelcol_tel_traces.jsonl")
    _ = sh("cat /tmp/dfe_telemetry_metrics_*.jsonl > /tmp/otelcol_tel_metrics.jsonl")
    var rc = sh("python3 -I tests/pyref/check_telemetry.py")
    dfe_down("telemetry")
    check(rc == 0, "engine output mismatch; see /tmp/dfe_telemetry.log")
    print("TEL-001 ok")
