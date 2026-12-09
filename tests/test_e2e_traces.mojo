"""E2E-TRACE-001: spans sent with OTAP over gRPC (3 batches, 2 resources, 2
scopes, attributes of every type, events and links with attributes, status,
kind, parent ids) are accepted by the real OpenTelemetry Collector (contrib
otelarrow receiver); its decoded file-exporter JSON equals what was sent."""

from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.trace import Span, SpanEvent, SpanKind, SpanLink, Status
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from tests.pyref.harness import check, sh, sleep_ms
from tests.test_otap_traces import make_span


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_traces_out.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_traces.yaml >"
        " /tmp/otelcol_traces.log 2>&1 & echo $! > /tmp/otelcol_traces.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_traces.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_traces.log")

    var ra = Resource()
    ra.attributes.append(KeyValue("service.name", AnyValue("mojo-a")))
    ra.attributes.append(KeyValue("r.n", AnyValue(1)))
    var rb = Resource()
    rb.attributes.append(KeyValue("service.name", AnyValue("mojo-b")))
    rb.attributes.append(KeyValue("r.ok", AnyValue(True)))
    rb.attributes.append(KeyValue("r.f", AnyValue(2.5)))
    var ex = OtapTraceExporter("127.0.0.1", 14327, ra, batch_size=3)
    var gb = ex.add_group(rb, Scope("scope-b", "2.0"))
    for b in range(3):
        ex.emit(make_span(b * 3))
        ex.emit(make_span(b * 3 + 1))
        ex.emit_to(gb, make_span(b * 3 + 2))
    ex.shutdown()
    var good = ex.exported == 9 and ex.dropped == 0 and ex.reconnects == 0
    sleep_ms(1500)
    var rc = sh(
        "python3 -I tests/pyref/check_otap_traces_collector.py"
        " /tmp/otelcol_traces_out.jsonl 3"
    )
    _ = sh("kill $(cat /tmp/otelcol_traces.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_traces.log")
    print("E2E-TRACE-001 ok")
