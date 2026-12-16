"""E2E-TRACE-001: spans sent with OTAP over gRPC (3 batches, 2 resources, 2
scopes, attributes of every type, events and links with attributes, status,
kind, parent ids) are accepted by the real OpenTelemetry Collector (contrib
otelarrow receiver); its decoded file-exporter JSON equals what was sent."""

from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.trace import Span, SpanEvent, SpanKind, SpanLink, Status
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from tests.pyref.dfe import dfe_down, dfe_up
from tests.pyref.harness import check, sh, sleep_ms
from tests.test_otap_traces import make_span


def main() raises:
    dfe_up("traces", 14327)
    var ra = Resource()
    ra.attributes.append(KeyValue("service.name", AnyValue("mojo-a")))
    ra.attributes.append(KeyValue("r.n", AnyValue(1)))
    var rb = Resource()
    rb.attributes.append(KeyValue("service.name", AnyValue("mojo-b")))
    rb.attributes.append(KeyValue("r.ok", AnyValue(True)))
    rb.attributes.append(KeyValue("r.f", AnyValue(2.5)))
    var ex = OtapTraceExporter(
        "127.0.0.1", 14327, ra, batch_size=3, dict_parent_span_id=False
    )
    var gb = ex.add_group(rb, Scope("scope-b", "2.0"))
    for b in range(3):
        ex.emit(make_span(b * 3))
        ex.emit(make_span(b * 3 + 1))
        ex.emit_to(gb, make_span(b * 3 + 2))
    ex.shutdown()
    var good = ex.exported == 9 and ex.dropped == 0 and ex.reconnects == 0
    sleep_ms(1500)
    _ = sh("cat /tmp/dfe_traces_traces_*.jsonl > /tmp/dfe_traces_all.jsonl")
    var rc = sh(
        "python3 -I tests/pyref/check_otap_traces_collector.py"
        " /tmp/dfe_traces_all.jsonl 3"
    )
    dfe_down("traces")
    check(good, "exporter counters")
    check(rc == 0, "engine output mismatch; see /tmp/dfe_traces.log")
    print("E2E-TRACE-001 ok")
