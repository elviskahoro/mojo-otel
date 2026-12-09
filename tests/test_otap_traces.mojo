"""OTAP-TRACE-001: SPANS/SPAN_ATTRS/SPAN_EVENTS/SPAN_LINKS/SPAN_EVENT_ATTRS/
SPAN_LINK_ATTRS/RESOURCE_ATTRS payloads decode with pyarrow, with delta ids and
quasi-delta parent ids (spec 6.4) undone, and every span, attribute, event,
link, status and resource matches the fixture (2 resources, 2 scopes).
OTAP-TRACE-002: second batch on the same encoder omits the schemas and still
decodes as one stream per payload type; schema_ids are distinct per type and
no column carries `encoding` metadata."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.sdk.trace import (
    Span,
    SpanEvent,
    SpanGroup,
    SpanKind,
    SpanLink,
    Status,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope


def mk_id(n: Int, seed: Int) -> List[UInt8]:
    var b = List[UInt8]()
    for i in range(n):
        b.append(UInt8((seed * 7 + i * 13 + 1) & 255))
    return b^


def make_span(k: Int) raises -> Span:
    """Mirror of `span(k, ...)` in tests/pyref/check_otap_traces_lib.py."""
    var kind = SpanKind.SERVER if k % 2 == 0 else SpanKind.CLIENT
    var sp = Span("span-" + String(k), mk_id(16, k // 2), mk_id(8, 100 + k), kind)
    var start = 1_700_000_000_000_000_000 + k * 1000
    sp.start_time_unix_nano = UInt64(start)
    sp.end_time_unix_nano = UInt64(start + 500 + k)
    if k % 2 == 1:
        sp.parent_span_id = mk_id(8, 100 + k - 1)
    if k % 4 == 0:
        sp.trace_state = "k=" + String(k)
    sp.attributes.append(KeyValue("n", AnyValue(k)))
    sp.attributes.append(KeyValue("ok", AnyValue(k % 2 == 0)))
    sp.attributes.append(KeyValue("f", AnyValue(0.5 * Float64(k))))
    sp.attributes.append(KeyValue("s", AnyValue("v" + String(k % 3))))
    var code = k % 3
    sp.status = Status(code, "boom" if code == 2 else "")
    var nev = 3 if k % 2 == 1 else 2
    for e in range(nev):
        var name = "z-ev" if e == 0 else "a-ev"
        var ev = SpanEvent(name, UInt64(start + 10 * (e + 1)))
        ev.attributes.append(KeyValue("e", AnyValue(e)))
        ev.attributes.append(KeyValue("t", AnyValue("x" + String(k % 2))))
        ev.attributes.append(KeyValue("b", AnyValue(True)))
        sp.events.append(ev^)
    for j in range(k % 3):
        var lk = SpanLink(mk_id(16, 50 + (j + k) % 2), mk_id(8, 200 + k * 3 + j))
        lk.trace_state = "ts=" + String(j)
        lk.attributes.append(KeyValue("l", AnyValue(j)))
        lk.attributes.append(KeyValue("lk", AnyValue("lv")))
        sp.links.append(lk^)
    return sp^


def make_groups(b: Int) raises -> List[SpanGroup]:
    var ra = Resource()
    ra.attributes.append(KeyValue("service.name", AnyValue("mojo-a")))
    ra.attributes.append(KeyValue("r.n", AnyValue(1)))
    var rb = Resource()
    rb.attributes.append(KeyValue("service.name", AnyValue("mojo-b")))
    rb.attributes.append(KeyValue("r.ok", AnyValue(True)))
    rb.attributes.append(KeyValue("r.f", AnyValue(2.5)))
    var ga = SpanGroup(ra, Scope())
    ga.spans.append(make_span(b * 3))
    ga.spans.append(make_span(b * 3 + 1))
    var gb = SpanGroup(rb, Scope("scope-b", "2.0"))
    gb.spans.append(make_span(b * 3 + 2))
    var groups = List[SpanGroup]()
    groups.append(ga^)
    groups.append(gb^)
    return groups^


def main() raises:
    var enc = OtapTracesEncoder()
    for batch in range(2):
        var groups = make_groups(batch)
        var bar = enc.encode(groups)
        write_file("/tmp/otap_traces_bar" + String(batch) + ".pb", bar.encode())
    run_checker(
        "check_otap_traces.py", "/tmp/otap_traces_bar0.pb", "/tmp/otap_traces_bar1.pb"
    )
    print("OTAP-TRACE-001/002 ok")
