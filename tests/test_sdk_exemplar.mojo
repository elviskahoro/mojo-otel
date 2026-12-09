"""SDK-EXEM-001 exemplars are off unless enabled.
SDK-EXEM-002 simple reservoir: value, time, trace/span ids, attributes dropped by
a view become filtered attributes.
SDK-EXEM-003 aligned reservoir: latest measurement per explicit-histogram bucket.
SDK-EXEM-004 trace-based filter: needs a sampled span context (explicit or
`set_span_context(tracer.current())`).
SDK-EXEM-005 reservoir sampling of N from many offers is bounded, deterministic
and drawn from the offered values.
SDK-EXEM-006 exemplars are reported once per collection (reset on collect);
exponential histograms carry them too."""

from mojo_otel.sdk.exemplar import ExemplarFilter
from mojo_otel.sdk.meter import *
from mojo_otel.sdk.metrics import Exemplar, MetricKind
from mojo_otel.sdk.propagation import SpanContext
from mojo_otel.sdk.tracer import InMemorySpanExporter, TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue
from mojo_otel.sdk.views import View
from tests.pyref.harness import check


def two(a: String, b: String) -> List[KeyValue]:
    var l = List[KeyValue]()
    l.append(KeyValue("a", AnyValue(a)))
    l.append(KeyValue("b", AnyValue(b)))
    return l^


def main() raises:
    var tp = TracerProvider(InMemorySpanExporter(), UInt64(7))
    var tr = tp.tracer("t")
    # 001
    var p = MeterProvider()
    var c = p.meter("t").counter(p, "c")
    _ = c.add(p, 1)
    check(len(p.collect()[0].number_points[0].exemplars) == 0, "off by default")
    print("SDK-EXEM-001 ok")
    # 002
    var p2 = MeterProvider()
    var v = View("c2")
    var keys = List[String]()
    keys.append("a")
    v.keep_attributes(keys^)
    p2.add_view(v^)
    p2.enable_exemplars(ExemplarFilter.TRACE_BASED)
    var c2 = p2.meter("t").counter(p2, "c2")
    var span = tr.start_span("work")
    var sc = span.context()
    var t0 = now_unix_nano()
    _ = c2.add(p2, 5, two("x", "y"), sc)
    var t1 = now_unix_nano()
    var ms = p2.collect()
    ref dp = ms[0].number_points[0]
    check(len(dp.exemplars) == 1, "one exemplar")
    ref ex = dp.exemplars[0]
    check(ex.has_value and ex.is_int and ex.int_value == 5, "value")
    check(ex.time_unix_nano >= t0 and ex.time_unix_nano <= t1, "time")
    check(
        ex.trace_id == sc.trace_id
        and ex.span_id == sc.span_id
        and len(ex.trace_id) == 16
        and len(ex.span_id) == 8,
        "ids",
    )
    check(
        len(ex.filtered_attributes) == 1 and ex.filtered_attributes[0].key == "b",
        "filtered attrs",
    )
    span.end()
    print("SDK-EXEM-002 ok")
    # 003
    var p3 = MeterProvider()
    p3.enable_exemplars(ExemplarFilter.ALWAYS_ON)
    var bs = List[Float64]()
    bs.append(10.0)
    bs.append(100.0)
    var h = p3.meter("t").histogram(p3, "h", "", "", bs^)
    for x in [1.0, 2.0, 50.0, 500.0, 600.0, 3.0]:
        h.record(p3, x)
    var m3 = p3.collect()
    ref ex3 = m3[0].histogram_points[0].exemplars
    check(len(ex3) == 3, "one per bucket")
    check(
        ex3[0].double_value == 3.0
        and ex3[1].double_value == 50.0
        and ex3[2].double_value == 600.0,
        "latest per bucket",
    )
    check(len(ex3[0].trace_id) == 0, "no ctx -> no ids")
    print("SDK-EXEM-003 ok")
    # 004
    var p4 = MeterProvider()
    p4.enable_exemplars()  # TRACE_BASED
    var c4 = p4.meter("t").counter(p4, "c4")
    _ = c4.add(p4, 1)  # no span
    check(len(p4.collect()[0].number_points[0].exemplars) == 0, "no ctx: filtered out")
    var sid = List[UInt8]()
    for i in range(8):
        sid.append(UInt8(i + 1))
    var us = tr.start_span("u")
    var unsampled = SpanContext(us.context().trace_id.copy(), sid^, 0)
    us.end()
    _ = c4.add(p4, 1, List[KeyValue](), unsampled)
    check(
        len(p4.collect()[0].number_points[0].exemplars) == 0, "unsampled: filtered out"
    )
    var s4 = tr.start_span("outer")
    with tr.use_span(s4.context()):
        p4.set_span_context(tr.current())
        _ = c4.add(p4, 9)
    var e4 = p4.collect()[0].number_points[0].exemplars.copy()
    check(
        len(e4) == 1
        and e4[0].trace_id == s4.context().trace_id
        and e4[0].span_id == s4.context().span_id,
        "ambient ctx",
    )
    p4.clear_span_context()
    _ = c4.add(p4, 9)
    check(len(p4.collect()[0].number_points[0].exemplars) == 0, "cleared")
    s4.end()
    print("SDK-EXEM-004 ok")
    # 005
    var firsts = List[Int]()
    for _r in range(2):
        var p5 = MeterProvider()
        p5.enable_exemplars(ExemplarFilter.ALWAYS_ON, 3, 42)
        var c5 = p5.meter("t").counter(p5, "c5")
        for i in range(1, 1001):
            _ = c5.add(p5, i)
        var e5 = p5.collect()[0].number_points[0].exemplars.copy()
        check(len(e5) == 3, "size 3")
        for k in range(3):
            check(e5[k].int_value >= 1 and e5[k].int_value <= 1000, "from offered")
            firsts.append(e5[k].int_value)
    check(
        firsts[0] == firsts[3] and firsts[1] == firsts[4] and firsts[2] == firsts[5],
        "deterministic",
    )
    check(firsts[0] > 3 or firsts[1] > 3 or firsts[2] > 3, "replacement happened")
    print("SDK-EXEM-005 ok")
    # 006
    var p6 = MeterProvider()
    p6.enable_exemplars(ExemplarFilter.ALWAYS_ON)
    var vx = View("x")
    vx.exponential_histogram()
    p6.add_view(vx^)
    var hx = p6.meter("t").histogram(p6, "x")
    hx.record(p6, 4.0)
    var m6 = p6.collect()
    check(
        m6[0].kind == MetricKind.EXP_HISTOGRAM
        and len(m6[0].exp_histogram_points[0].exemplars) == 1,
        "exp exemplar",
    )
    var m6b = p6.collect()
    check(len(m6b[0].exp_histogram_points[0].exemplars) == 0, "reset after collect")
    print("SDK-EXEM-006 ok")
