"""SDK-CTX-001..006: implicit current-span context, `with` scopes, sampler
decisions (RECORD_ONLY), W3C tracestate validation."""

from mojo_otel.sdk.propagation import (
    SpanContext,
    is_valid_tracestate,
    normalize_tracestate,
    parse_traceparent,
    to_hex,
)
from mojo_otel.sdk.trace import SpanKind
from mojo_otel.sdk.tracer import (
    InMemorySpanExporter,
    Sampler,
    SpanExporter,
    Tracer,
    TracerProvider,
)
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check


def pt(h: String, ts: String = "") -> SpanContext:
    var r = parse_traceparent(h, ts)
    return r.take()


def work_inner[E: SpanExporter](tracer: Tracer[E]) raises:
    with tracer.in_span("inner") as s:
        s.set_attribute("depth", 2)


def work_outer[E: SpanExporter](tracer: Tracer[E]) raises:
    with tracer.in_span("outer"):
        work_inner(tracer)


def test_implicit_parent() raises:
    """SDK-CTX-001: spans started in nested calls parent to the current span."""
    var ex = InMemorySpanExporter()
    var spans = ex.spans.copy()
    var p = TracerProvider(ex^, UInt64(1), batch_size=100)
    var tr = p.tracer("t")
    check(not tr.current().is_valid(), "no current at start")
    work_outer(tr)
    check(not tr.current().is_valid(), "stack popped")
    p.flush()
    check(len(spans[]) == 2, "two spans")
    var inner = spans[][0].copy()  # ends first
    var outer = spans[][1].copy()
    check(inner.name == "inner" and outer.name == "outer", "order")
    check(to_hex(inner.parent_span_id) == to_hex(outer.span_id), "inner parent")
    check(to_hex(inner.trace_id) == to_hex(outer.trace_id), "same trace")
    check(len(outer.parent_span_id) == 0, "outer is root")
    # Explicit parent beats current; start_root_span ignores it.
    with tr.in_span("a") as a:
        var other = pt("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
        var e = tr.start_span("explicit", SpanKind.INTERNAL, other)
        check(to_hex(e.snapshot().parent_span_id) == "00f067aa0ba902b7", "explicit")
        var r = tr.start_root_span("root")
        check(len(r.snapshot().parent_span_id) == 0, "root ignores current")
        var d = tr.start_span("implicit")
        check(
            to_hex(d.snapshot().parent_span_id) == to_hex(a.context().span_id),
            "implicit",
        )


def test_use_span_and_error() raises:
    """SDK-CTX-002: use_span activates a context; errors pop the stack and are recorded.
    """
    var ex = InMemorySpanExporter()
    var spans = ex.spans.copy()
    var p = TracerProvider(ex^, UInt64(2), batch_size=100)
    var tr = p.tracer("t")
    var remote = pt("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    with tr.use_span(remote):
        var c = tr.start_span("child")
        check(
            to_hex(c.snapshot().trace_id) == "4bf92f3577b34da6a3ce929d0e0e4736", "tid"
        )
        c.end()
    check(not tr.current().is_valid(), "use_span popped")
    try:
        with tr.in_span("boom"):
            raise Error("bad")
    except e:
        check(String(e) == "bad", "error propagates")
    check(not tr.current().is_valid(), "popped after error")
    p.flush()
    check(spans[][1].status.code == 2, "error status")


def test_sampler_decisions() raises:
    """SDK-CTX-003: sampler sees attributes; RECORD_ONLY records, flags 0, not exported.
    """
    var ex = InMemorySpanExporter()
    var spans = ex.spans.copy()
    var s = Sampler.by_attribute("route", "/health", Sampler.DROP)
    var p = TracerProvider(ex^, UInt64(3), s, batch_size=100)
    var tr = p.tracer("t")
    var attrs = List[KeyValue]()
    attrs.append(KeyValue("route", AnyValue("/health")))
    var h = tr.start_span("health", SpanKind.SERVER, SpanContext(), attrs)
    check(not h.is_recording(), "dropped by attribute")
    h.end()
    var k = tr.start_span("ok")
    check(k.is_recording() and k.context().is_sampled(), "others sampled")
    k.end()
    p.flush()
    check(len(spans[]) == 1 and p.sampled_out() == 1, "one exported")

    var ex2 = InMemorySpanExporter()
    var spans2 = ex2.spans.copy()
    var p2 = TracerProvider(ex2^, UInt64(4), Sampler.record_only(), batch_size=100)
    var t2 = p2.tracer("t")
    var r = t2.start_span("rec")
    check(r.is_recording(), "record-only records")
    r.set_attribute("x", 1)
    check(len(r.snapshot().attributes) == 1, "attribute kept")
    check(not r.context().is_sampled() and r.context().trace_flags == 0, "flags 0")
    var child = t2.start_span("c", SpanKind.INTERNAL, r.context())
    check(child.is_recording(), "record-only child")
    child.end()
    r.end()
    p2.flush()
    check(len(spans2[]) == 0 and p2.record_only_count() == 2, "not exported")
    # parent-based over a record-only (unsampled) parent drops.
    var ps = Sampler.parent_based(Sampler.always_on())
    var d = ps.decide(
        r.context(), r.context().trace_id, "n", 0, List[KeyValue](), List[SpanContext]()
    )
    check(d == Sampler.DROP, "parent-based drops unsampled parent")


def test_tracestate() raises:
    """SDK-CTX-004: W3C tracestate validation."""
    check(is_valid_tracestate(""), "empty ok")
    check(is_valid_tracestate("congo=t61rcWkgMzE,rojo=00f067aa0ba902b7"), "w3c ex")
    check(is_valid_tracestate("a@b=1, 1tenant@sys=x y"), "vendor keys")
    check(normalize_tracestate(" a=1 ,\tb=2 , ").value() == "a=1,b=2", "ows trimmed")
    check(not is_valid_tracestate("A=1"), "uppercase key")
    check(not is_valid_tracestate("a"), "no value")
    check(not is_valid_tracestate("a=1,a=2"), "duplicate key")
    check(not is_valid_tracestate("a=b=c"), "= in value")
    check(not is_valid_tracestate("1a=1"), "simple key digit start")
    check(
        not is_valid_tracestate("a@=1") and not is_valid_tracestate("@b=1"),
        "empty parts",
    )
    check(not is_valid_tracestate("a@bcdefghijklmnop=1"), "system > 14")
    check(not is_valid_tracestate("a@B=1"), "system uppercase")
    check(not is_valid_tracestate("a=\x7f"), "control char")
    var m = String()
    for i in range(32):
        if i > 0:
            m += ","
        m += "k" + String(i) + "=v"
    check(is_valid_tracestate(m), "32 members")
    check(not is_valid_tracestate(m + ",k99=v"), "33 members")
    check(not is_valid_tracestate("a=" + String("x") * 257), "value 257")
    check(is_valid_tracestate("a=" + String("x") * 256), "value 256")
    # An invalid tracestate is dropped by parse_traceparent; the context stays.
    var c = pt("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", "BAD")
    check(c.trace_state == "" and c.is_valid(), "invalid state discarded")
    var g = pt("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", " a=1 , b=2")
    check(g.trace_state == "a=1,b=2", "normalized")


def main() raises:
    test_implicit_parent()
    test_use_span_and_error()
    test_sampler_decisions()
    test_tracestate()
    print("SDK-CTX-001..004 ok")
