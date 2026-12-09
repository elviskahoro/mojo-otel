"""OTAP-GROUP-001..003: logs, traces and metrics with several resources and
scopes (scope attributes, an empty group, resource and scope ids delta
encoded) decode with pyarrow; RESOURCE_ATTRS and SCOPE_ATTRS match per id.
OTAP-EMPTY-001: empty AnyValue bodies, attributes and nested array/map members
(type 0 rows, value columns null; CBOR null in `ser`).
OTAP-TRACE-010/011: optional SPANS columns appear (schema_id changes, new IPC
stream) and stay (null when zero).
OTAP-SPLIT-001: 70,000 spans split into batches of at most 65535 spans."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.traces import OtapTracesEncoder, split_span_groups
from mojo_otel.sdk.metrics import (
    Metric,
    MetricGroup,
    NumberDataPoint,
    HistogramDataPoint,
)
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.harness import check

comptime P = "/tmp/otap_groups_"


def res(name: String, extra: Bool = False) -> Resource:
    var r = Resource()
    r.attributes.append(KeyValue("service.name", AnyValue(name)))
    if extra:
        r.attributes.append(KeyValue("r.n", AnyValue(7)))
    return r^


def scope(name: String, ver: String, attrs: Bool) -> Scope:
    var s = Scope(name, ver)
    if attrs:
        s.attributes.append(KeyValue("sa", AnyValue(1)))
        s.attributes.append(KeyValue("sb", AnyValue("x" + name)))
    return s^


def mk_span(k: Int) -> Span:
    var t = List[UInt8]()
    var s = List[UInt8]()
    for i in range(16):
        t.append(UInt8((k + i + 1) & 255))
    for i in range(8):
        s.append(UInt8(((k >> 8) + i + 1) & 255) if i < 4 else UInt8((k + i) & 255))
    var sp = Span("s" + String(k), t^, s^)
    sp.start_time_unix_nano = UInt64(1000 + k)
    sp.end_time_unix_nano = UInt64(2000 + k)
    return sp^


def test_logs() raises:
    var enc = OtapLogsEncoder()
    var gs = List[LogGroup]()
    gs.append(LogGroup(res("a", True), scope("s0", "1", False)))
    gs.append(LogGroup(res("b"), scope("s1", "2", True)))
    gs.append(LogGroup(res("zz"), scope("unused", "9", True)))  # empty: skipped
    gs.append(LogGroup(res("a", True), scope("s2", "3", True)))
    for g in range(4):
        if g == 2:
            continue
        for i in range(2 if g != 1 else 1):
            var r = LogRecord("g" + String(g) + "r" + String(i))
            r.time_unix_nano = UInt64(10 * g + i + 1)
            r.attributes.append(KeyValue("k", AnyValue(g)))
            gs[g].records.append(r^)
    # empty values
    var e = LogRecord("")
    e.set_body(AnyValue.empty())
    e.attributes.append(KeyValue("e1", AnyValue.empty()))
    e.attributes.append(KeyValue("e2", AnyValue.empty()))
    var arr = AnyValue.array()
    arr.append(AnyValue.empty())
    arr.append(AnyValue(3))
    var m = AnyValue.map()
    m.put("n", AnyValue.empty())
    m.put("v", AnyValue("x"))
    arr.append(m)
    e.attributes.append(KeyValue("arr", arr))
    gs[3].records.append(e^)
    var b = LogRecord("")
    b.set_body(arr)
    gs[0].records.append(b^)
    write_file(P + "logs.pb", enc.encode_groups(gs).encode())
    run_checker("check_otap_groups.py", P, "logs")


def test_traces() raises:
    var enc = OtapTracesEncoder()
    var gs = List[SpanGroup]()
    gs.append(SpanGroup(res("a", True), scope("s0", "1", False)))
    gs.append(SpanGroup(res("b"), scope("s1", "2", True)))
    gs.append(SpanGroup(res("c"), scope("unused", "9", True)))
    gs.append(SpanGroup(res("a", True), scope("s2", "3", True)))
    var k = 0
    for g in range(4):
        if g == 2:
            continue
        for _ in range(3 if g != 1 else 2):
            var sp = mk_span(k)
            sp.attributes.append(KeyValue("empty", AnyValue.empty()))
            gs[g].spans.append(sp^)
            k += 1
    write_file(P + "traces.pb", enc.encode(gs).encode())
    run_checker("check_otap_groups.py", P, "traces")


def test_metrics() raises:
    var enc = OtapMetricsEncoder()
    var gs = List[MetricGroup]()
    gs.append(MetricGroup(res("a", True), scope("s0", "1", False)))
    gs.append(MetricGroup(res("b"), scope("s1", "2", True)))
    gs.append(MetricGroup(res("c"), scope("unused", "9", True)))
    gs.append(MetricGroup(res("a", True), scope("s2", "3", True)))
    for g in range(4):
        if g == 2:
            continue
        for i in range(2 if g != 1 else 1):
            var m = Metric.gauge("m" + String(g) + String(i))
            m.number_points.append(NumberDataPoint(g * 10 + i, UInt64(5)))
            m.number_points.append(NumberDataPoint(g * 10 + i + 100, UInt64(6)))
            gs[g].metrics.append(m^)
    var h = Metric.histogram("h")
    var p = HistogramDataPoint(UInt64(9))
    p.count = 2
    p.sum = 3.0
    p.bucket_counts.append(1)
    p.bucket_counts.append(1)
    p.explicit_bounds.append(1.0)
    h.histogram_points.append(p^)
    gs[1].metrics.append(h^)
    write_file(P + "metrics.pb", enc.encode_groups(gs).encode())
    run_checker("check_otap_groups.py", P, "metrics")


def test_columns() raises:
    var enc = OtapTracesEncoder()
    for b in range(3):
        var gs = List[SpanGroup]()
        gs.append(SpanGroup(res("a"), scope("s0", "1", False)))
        for i in range(2):
            var sp = mk_span(b * 2 + i)
            if b == 1:
                sp.dropped_attributes_count = 2 + i
                sp.dropped_events_count = 1
                sp.dropped_links_count = 4 if i == 1 else 0
                sp.flags = UInt32(257) if i == 0 else UInt32(0)
                gs[0].scope.schema_url = "https://example.com/scope"
                gs[0].resource.schema_url = "https://example.com/res"
                gs[0].resource.dropped_attributes_count = 5
                gs[0].scope.dropped_attributes_count = 6
            elif b == 2:
                gs[0].scope.schema_url = "https://example.com/scope"
            gs[0].spans.append(sp^)
        write_file(P + "col" + String(b) + ".pb", enc.encode(gs).encode())
    run_checker("check_otap_groups.py", P, "columns")


def test_split() raises:
    var gs = List[SpanGroup]()
    gs.append(SpanGroup(res("a"), scope("s0", "1", False)))
    gs.append(SpanGroup(res("b"), scope("s1", "2", True)))
    for i in range(70000):
        gs[i % 2 if i < 69990 else 1].spans.append(mk_span(i))
    var parts = split_span_groups(gs.copy())
    check(len(parts) == 2, "two parts")
    var n0 = 0
    for g in range(len(parts[0])):
        n0 += len(parts[0][g].spans)
    check(n0 == 65535, "first part is full")
    var enc = OtapTracesEncoder()
    var bars = enc.encode_all(gs)
    check(len(bars) == 2, "two bars")
    for i in range(2):
        write_file(P + "split" + String(i) + ".pb", bars[i].encode())
    run_checker("check_otap_groups.py", P, "split")
    var raised = False
    var enc2 = OtapTracesEncoder()
    try:
        _ = enc2.encode(gs)
    except:
        raised = True
    check(raised, "encode of >65535 spans still raises")


def main() raises:
    test_logs()
    print("OTAP-GROUP-001 / OTAP-EMPTY-001 logs ok")
    test_traces()
    print("OTAP-GROUP-002 traces ok")
    test_metrics()
    print("OTAP-GROUP-003 metrics ok")
    test_columns()
    print("OTAP-TRACE-010/011 columns ok")
    test_split()
    print("OTAP-SPLIT-001 ok")
