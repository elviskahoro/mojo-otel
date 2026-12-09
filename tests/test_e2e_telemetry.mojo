"""TEL-001: Telemetry facade sends logs, spans and metrics to the real Collector
over OTAP in one program; collector JSON confirms all three signals."""

from mojo_otel.telemetry import Telemetry
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_tel_*.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_telemetry.yaml >"
        " /tmp/otelcol_tel.log 2>&1 & echo $! > /tmp/otelcol_tel.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_tel.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_tel.log")
    var t = Telemetry("127.0.0.1", 14387, "tel-demo")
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
    var rc = sh("python3 -I tests/pyref/check_telemetry.py")
    _ = sh("kill $(cat /tmp/otelcol_tel.pid) 2>/dev/null")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_tel.log")
    print("TEL-001 ok")
