"""SDK-CTX-010 / SDK-BG-010: against the real Collector, (a) implicit
parent/child nesting across function calls yields the right parent span ids,
(b) `Telemetry.tick()` with `background_interval_ms` delivers logs, spans and
metrics without any explicit flush (the collector output is read before
shutdown)."""

from mojo_otel.sdk.tracer import Sampler, Tracer
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.types import KeyValue
from mojo_otel.telemetry import Telemetry
from tests.pyref.harness import check, sh, sleep_ms


def db_query(tracer: Tracer[OtapTraceExporter]) raises:
    with tracer.in_span("db.query"):
        sleep_ms(2)


def parse(tracer: Tracer[OtapTraceExporter]) raises:
    with tracer.in_span("parse"):
        db_query(tracer)


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_ctx_*.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_ctx.yaml >"
        " /tmp/otelcol_ctx.log 2>&1 & echo $! > /tmp/otelcol_ctx.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_ctx.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_ctx.log")
    var t = Telemetry("127.0.0.1", 14447, "ctx-demo", background_interval_ms=200)
    var tr = t.tracer("ctx")
    t.logger.info("tick-flushed log")
    with tr.in_span("handle"):
        parse(tr)
        with tr.in_span("render"):
            pass
    var m = t.meter("ctx")
    var c = m.counter(t.meters, "ctx.requests", "1", "request count", True)
    _ = c.add(t.meters, 1, List[KeyValue]())
    var ticks = 0
    for _i in range(15):
        sleep_ms(100)
        if t.tick():
            ticks += 1
    check(ticks >= 3, "tick should fire each interval")
    sleep_ms(500)
    # Read the collector output before shutdown: nothing was flushed explicitly.
    var rc = sh("python3 -I tests/pyref/check_ctx.py")
    _ = sh("kill $(cat /tmp/otelcol_ctx.pid) 2>/dev/null")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_ctx.log")
    t.shutdown()
    print("SDK-CTX-010 SDK-BG-010 ok")
