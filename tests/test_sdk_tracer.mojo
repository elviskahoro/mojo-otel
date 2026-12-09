"""SDK-TRACE-001..012: tracing SDK unit tests (ids, W3C traceparent, samplers,
limits, parent/child, errors, batching, with-scope)."""

from std.collections import Dict
from mojo_otel.sdk.propagation import (
    SpanContext,
    extract_context,
    format_traceparent,
    inject_context,
    parse_traceparent,
    to_hex,
)
from mojo_otel.sdk.trace import SpanKind, StatusCode
from mojo_otel.sdk.tracer import (
    IdGenerator,
    InMemorySpanExporter,
    Sampler,
    SpanLimits,
    TracerProvider,
)
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check


def tid_with_tail(b0: Int, fill: Int = 0) -> List[UInt8]:
    """16-byte trace id: first 8 bytes 0x11, last 8 bytes b0 then `fill`."""
    var t = List[UInt8]()
    for _ in range(8):
        t.append(0x11)
    t.append(UInt8(b0))
    for _ in range(7):
        t.append(UInt8(fill))
    return t^


def sid(b: Int) -> List[UInt8]:
    var t = List[UInt8]()
    for _ in range(7):
        t.append(0x22)
    t.append(UInt8(b))
    return t^


def test_ids() raises:
    """SDK-TRACE-001: random ids are the right size, non-zero and unique."""
    var g = IdGenerator()
    var seen = Dict[String, Bool]()
    for _ in range(500):
        var t = g.trace_id()
        var s = g.span_id()
        check(len(t) == 16 and len(s) == 8, "id sizes")
        check(SpanContext(t.copy(), s.copy()).is_valid(), "ids non-zero")
        var k = to_hex(t) + to_hex(s)
        check(k not in seen, "duplicate id")
        seen[k] = True
    var a = IdGenerator(UInt64(7))
    var b = IdGenerator(UInt64(7))
    check(to_hex(a.trace_id()) == to_hex(b.trace_id()), "seeded ids deterministic")
    var c = IdGenerator(UInt64(8))
    check(to_hex(a.span_id()) != to_hex(c.span_id()), "seed differs")


def test_traceparent() raises:
    """SDK-TRACE-002/003: traceparent round trip and rejection (W3C examples)."""
    var h = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    var r = parse_traceparent(h, "congo=t61rcWkgMzE")
    check(Bool(r), "valid parses")
    var c = r.take()
    check(to_hex(c.trace_id) == "4bf92f3577b34da6a3ce929d0e0e4736", "trace id")
    check(to_hex(c.span_id) == "00f067aa0ba902b7", "span id")
    check(c.is_sampled() and c.is_remote, "flags/remote")
    check(format_traceparent(c) == h, "round trip")
    var u = parse_traceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00")
    check(Bool(u) and not u.value().is_sampled(), "unsampled flag")
    var bad = List[String]()
    bad.append("")
    bad.append("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7")
    bad.append("00-00000000000000000000000000000000-00f067aa0ba902b7-01")
    bad.append("00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01")
    bad.append("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    bad.append("00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01")
    bad.append("00-4bf92f3577b34da6a3ce929d0e0e473-00f067aa0ba902b7-011")
    bad.append("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01-extra")
    bad.append("00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    bad.append("0g-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    bad.append("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902zz-01")
    for i in range(len(bad)):
        check(not Bool(parse_traceparent(bad[i])), "should reject: " + bad[i])
    # Future version with extra fields is accepted (W3C forward compatibility).
    check(
        Bool(
            parse_traceparent(
                "01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01-xx"
            )
        ),
        "future version",
    )


def test_carrier() raises:
    """SDK-TRACE-004: inject/extract through a header carrier, tracestate passthrough.
    """
    var hdr = Dict[String, String]()
    hdr["traceparent"] = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    hdr["tracestate"] = "congo=t61rcWkgMzE,rojo=00f067aa0ba902b7"
    var ctx = extract_context(hdr)
    check(ctx.is_valid() and ctx.trace_state == hdr["tracestate"], "extract")
    var out = Dict[String, String]()
    inject_context(ctx, out)
    check(out["traceparent"] == hdr["traceparent"], "inject traceparent")
    check(out["tracestate"] == hdr["tracestate"], "inject tracestate")
    check(not extract_context(Dict[String, String]()).is_valid(), "empty carrier")
    var junk = Dict[String, String]()
    junk["traceparent"] = "nonsense"
    check(not extract_context(junk).is_valid(), "malformed carrier")
    # A child started from the extracted context keeps trace id and tracestate.
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var p = TracerProvider(ex^, UInt64(1), batch_size=10)
    var s = p.tracer("t").start_span("srv", SpanKind.SERVER, ctx)
    check(s.context().trace_state == hdr["tracestate"], "tracestate propagates")
    check(
        format_traceparent(s.context()).startswith(
            "00-4bf92f3577b34da6a3ce929d0e0e4736-"
        ),
        "same trace",
    )
    s.end()
    p.shutdown()
    check(to_hex(got[][0].parent_span_id) == "00f067aa0ba902b7", "remote parent id")
    check(got[][0].trace_state == hdr["tracestate"], "span trace state")


def test_samplers() raises:
    """SDK-TRACE-005: samplers are deterministic functions of the trace id."""
    var none = SpanContext()
    var on = Sampler.always_on()
    var off = Sampler.always_off()
    check(on.should_sample(none, tid_with_tail(0xFF, 0xFF)), "always_on")
    check(not off.should_sample(none, tid_with_tail(0)), "always_off")
    var half = Sampler.trace_id_ratio(0.5)
    check(half.should_sample(none, tid_with_tail(0x00)), "ratio .5 low")
    check(half.should_sample(none, tid_with_tail(0x7F, 0xFF)), "ratio .5 just below")
    check(not half.should_sample(none, tid_with_tail(0x80)), "ratio .5 at threshold")
    check(not half.should_sample(none, tid_with_tail(0xFF, 0xFF)), "ratio .5 high")
    check(
        Sampler.trace_id_ratio(1.0).should_sample(none, tid_with_tail(0xFF, 0xFF)),
        "ratio 1",
    )
    check(
        not Sampler.trace_id_ratio(0.0).should_sample(none, tid_with_tail(0)), "ratio 0"
    )
    var q = Sampler.trace_id_ratio(0.25)
    check(q.should_sample(none, tid_with_tail(0x3F, 0xFF)), "ratio .25 below")
    check(not q.should_sample(none, tid_with_tail(0x40)), "ratio .25 at")
    # Statistical: ~25% of random ids at ratio 0.25.
    var g = IdGenerator(UInt64(42))
    var hit = 0
    for _ in range(4000):
        if q.should_sample(none, g.trace_id()):
            hit += 1
    check(hit > 800 and hit < 1200, "ratio .25 fraction " + String(hit))
    # parent_based
    var pb = Sampler.parent_based(Sampler.always_off())
    var sampled_parent = SpanContext(tid_with_tail(0), sid(1), 1)
    var unsampled_parent = SpanContext(tid_with_tail(0), sid(1), 0)
    check(pb.should_sample(sampled_parent, tid_with_tail(0)), "parent sampled")
    check(not pb.should_sample(unsampled_parent, tid_with_tail(0)), "parent unsampled")
    check(not pb.should_sample(none, tid_with_tail(0)), "root uses always_off")
    var pb2 = Sampler.parent_based(Sampler.trace_id_ratio(0.5))
    check(pb2.should_sample(none, tid_with_tail(0)), "root ratio sampled")
    check(not pb2.should_sample(none, tid_with_tail(0xFF)), "root ratio dropped")


def test_sampling_in_tracer() raises:
    """SDK-TRACE-006: unsampled spans are not exported but keep a valid context."""
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var p = TracerProvider(
        ex^, UInt64(3), Sampler.parent_based(Sampler.always_off()), batch_size=10
    )
    var t = p.tracer("t")
    var root = t.start_span("root")
    check(not root.is_recording(), "root not recording")
    check(
        root.context().is_valid() and not root.context().is_sampled(),
        "valid unsampled ctx",
    )
    root.set_attribute("k", "v")
    var child = t.start_span("child", parent=root.context())
    check(child.context().trace_id[0] == root.context().trace_id[0], "child same trace")
    child.end()
    root.end()
    var remote = SpanContext(tid_with_tail(9), sid(2), 1, "", True)
    var rec = t.start_span("remote-child", parent=remote)
    check(rec.is_recording(), "sampled remote parent recorded")
    rec.end()
    p.shutdown()
    check(len(got[]) == 1 and got[][0].name == "remote-child", "only sampled exported")
    check(p.sampled_out() == 2, "sampled_out counter")


def test_limits() raises:
    """SDK-TRACE-007: attribute/event/link limits and dropped counts."""
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var lim = SpanLimits(2, 1, 1, 1, 1)
    var p = TracerProvider(ex^, UInt64(5), limits=lim.copy(), batch_size=10)
    var t = p.tracer("t")
    var s = t.start_span("s")
    s.set_attribute("a", 1)
    s.set_attribute("b", 2)
    s.set_attribute("c", 3)
    s.set_attribute("a", 10)  # replace, not counted
    s.set_attribute("d", 4)
    check(s.dropped_attributes() == 2, "dropped attrs")
    var ea = List[KeyValue]()
    ea.append(KeyValue("x", AnyValue(1)))
    ea.append(KeyValue("y", AnyValue(2)))
    s.add_event("e1", ea^)
    s.add_event("e2")
    s.add_event("e3")
    check(s.dropped_events() == 2, "dropped events")
    var other = SpanContext(tid_with_tail(1), sid(2))
    var la = List[KeyValue]()
    la.append(KeyValue("x", AnyValue(1)))
    la.append(KeyValue("y", AnyValue(2)))
    s.add_link(other, la^)
    s.add_link(other)
    s.add_link(SpanContext())  # invalid: ignored, not counted
    check(s.dropped_links() == 1, "dropped links")
    s.end()
    s.set_attribute("late", 1)  # after end: ignored
    p.shutdown()
    var sp = got[][0].copy()
    check(len(sp.attributes) == 2 and sp.attributes[0].value.i == 10, "attrs kept")
    check(len(sp.events) == 1 and len(sp.events[0].attributes) == 1, "event limits")
    check(len(sp.links) == 1 and len(sp.links[0].attributes) == 1, "link limits")
    check(
        p.dropped_attributes() == 2
        and p.dropped_events() == 2
        and p.dropped_links() == 1,
        "provider totals",
    )


def test_parent_child() raises:
    """SDK-TRACE-008: child spans share the trace id and point at the parent."""
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var p = TracerProvider(ex^, batch_size=10)
    var t = p.tracer("t")
    var root = t.start_span("root", SpanKind.SERVER)
    var c1 = t.start_span("c1", SpanKind.CLIENT, root.context())
    var c2 = t.start_span("c2", parent=c1.context())
    var other = t.start_span("other")
    c2.end()
    c1.end()
    root.end()
    other.end()
    p.shutdown()
    check(len(got[]) == 4, "4 spans")
    var r = got[][2].copy()
    var a = got[][1].copy()
    var b = got[][0].copy()
    check(len(r.parent_span_id) == 0, "root has no parent")
    check(to_hex(a.parent_span_id) == to_hex(r.span_id), "c1 parent = root")
    check(to_hex(b.parent_span_id) == to_hex(a.span_id), "c2 parent = c1")
    check(
        to_hex(a.trace_id) == to_hex(r.trace_id)
        and to_hex(b.trace_id) == to_hex(r.trace_id),
        "same trace",
    )
    check(to_hex(got[][3].trace_id) != to_hex(r.trace_id), "new trace for unrelated")
    check(
        r.kind == SpanKind.SERVER
        and a.kind == SpanKind.CLIENT
        and b.kind == SpanKind.INTERNAL,
        "kinds",
    )
    check(r.start_time_unix_nano > 1_700_000_000_000_000_000, "start time stamped")
    check(r.end_time_unix_nano >= r.start_time_unix_nano, "end >= start")


def test_status_and_errors() raises:
    """SDK-TRACE-009: set_status rules and record_error."""
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var p = TracerProvider(ex^, batch_size=10)
    var t = p.tracer("t")
    var s = t.start_span("err")
    s.record_error("disk full", "IOError")
    var sp = s.snapshot()
    check(
        sp.status.code == StatusCode.ERROR and sp.status.message == "disk full",
        "error status",
    )
    check(len(sp.events) == 1 and sp.events[0].name == "exception", "exception event")
    check(
        sp.events[0].attributes[0].key == "exception.type"
        and sp.events[0].attributes[0].value.s == "IOError",
        "type attr",
    )
    check(sp.events[0].attributes[1].value.s == "disk full", "message attr")
    s.set_status(StatusCode.OK)
    s.set_status(StatusCode.ERROR, "later")  # OK is final
    check(
        s.snapshot().status.code == StatusCode.OK and s.snapshot().status.message == "",
        "OK final",
    )
    s.end()
    var u = t.start_span("unset")
    u.set_status(StatusCode.UNSET, "ignored")
    u.end()
    p.shutdown()
    check(got[][1].status.code == StatusCode.UNSET, "unset stays")


def test_scope() raises:
    """SDK-TRACE-010: `with` ends the span and records an escaping error."""
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var p = TracerProvider(ex^, batch_size=10)
    var t = p.tracer("t")
    with t.start_span("ok") as s:
        s.set_attribute("k", 1)
    try:
        with t.start_span("fails") as s2:
            s2.set_attribute("k", 2)
            raise Error("kaboom")
    except e:
        check(String(e) == "kaboom", "error propagates")
    p.shutdown()
    check(len(got[]) == 2, "both ended")
    check(
        got[][0].end_time_unix_nano > 0 and got[][0].status.code == StatusCode.UNSET,
        "ok span",
    )
    check(
        got[][1].status.code == StatusCode.ERROR
        and got[][1].status.message == "kaboom",
        "error span",
    )
    check(got[][1].events[0].name == "exception", "exception event")


def test_batching() raises:
    """SDK-TRACE-011: flush at batch_size, on flush() and shutdown(); end is idempotent.
    """
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var fl = ex.flushes.copy()
    var p = TracerProvider(ex^, batch_size=3)
    var t = p.tracer("t")
    for i in range(2):
        t.start_span("s" + String(i)).end()
    check(len(got[]) == 0, "buffered below batch size")
    t.start_span("s2").end()
    check(len(got[]) == 3 and len(fl[]) == 1, "flushed at batch size")
    var s = t.start_span("s3")
    s.end()
    s.end()
    check(len(got[]) == 3, "still buffered")
    p.flush()
    check(len(got[]) == 4 and len(fl[]) == 2, "explicit flush, double end once")
    t.start_span("s4").end()
    p.shutdown()
    check(len(got[]) == 5 and p.exported() == 5, "shutdown drains")
    t.start_span("after").end()
    p.shutdown()
    check(len(got[]) == 5, "ended after shutdown discarded")


def test_attribute_types() raises:
    """SDK-TRACE-012: set_attribute overloads keep their types."""
    var ex = InMemorySpanExporter()
    var got = ex.spans.copy()
    var p = TracerProvider(ex^, batch_size=1)
    var s = p.tracer("t").start_span("s")
    s.set_attribute("s", "str")
    s.set_attribute("i", 7)
    s.set_attribute("b", True)
    s.set_attribute("f", 2.5)
    s.end()
    var a = got[][0].attributes.copy()
    check(a[0].value.kind == AnyValue.STR and a[0].value.s == "str", "str")
    check(a[1].value.kind == AnyValue.INT and a[1].value.i == 7, "int")
    check(a[2].value.kind == AnyValue.BOOL and a[2].value.i == 1, "bool")
    check(a[3].value.kind == AnyValue.DOUBLE and a[3].value.d == 2.5, "double")


def main() raises:
    test_ids()
    test_traceparent()
    test_carrier()
    test_samplers()
    test_sampling_in_tracer()
    test_limits()
    test_parent_child()
    test_status_and_errors()
    test_scope()
    test_batching()
    test_attribute_types()
    print("SDK-TRACE-001..012 ok")
