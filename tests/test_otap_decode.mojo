"""OTAP-DEC-001..011: decode(encode(x)) == x for the OTAP encoders.

Every fixture of the encoder tests goes through encoder -> wire bytes
(BatchArrowRecords.encode/decode) -> `OtapDecodeState` + `decode_*`, one decode
state per stream, and the decoded groups are compared canonically (attributes,
events, links and exemplars are sets; see `otap/decode/canon.mojo`) with the
source. A group-shape check proves that every non-empty source group comes back
as one group, in order.

001 logs: scopes/resources groups, empty and nested AnyValues, all body kinds.
002 logs: dictionaries (u8 -> u16 reset) over 30 batches; 70000 keys (-> plain).
003 logs: integer dictionaries (severity_number, body.int, attribute int).
004 traces: events, links, attrs, statuses, 2 resources / 2 scopes, 2 batches.
005 traces: groups, optional columns appearing mid-stream, dictionaries.
006 metrics: gauge/sum/histogram over 3 batches.
007 metrics: summary, exp histogram, exemplars, flags, METRIC_ATTRS.
008 metrics: groups, dictionaries, integer dictionaries and exemplars.
009 split traces (> 65535 spans, several BatchArrowRecords).
010 malformed input: truncation and bit flips never crash, errors are raised.
011 decode state: schema resets counted, payload errors, BatchStatus helpers.
"""

from std.sys import argv

from mojo_otel.otap.decode import (
    OtapDecodeState,
    decode_logs,
    decode_metrics,
    decode_traces,
    status_invalid,
    status_ok,
)
from mojo_otel.otap.decode.canon import (
    canon_logs,
    canon_metrics,
    canon_spans,
    first_diff,
)
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.metrics import (
    Exemplar,
    HistogramDataPoint,
    Metric,
    MetricGroup,
    NumberDataPoint,
)
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.anyvalue_data import nested_record
from tests.pyref.dict_data import dict_log, dict_metric, dict_span
from tests.pyref.harness import check
from tests.pyref.idict_data import idict_log, idict_metric, idict_span
from tests.pyref.metrics_data import make_metrics, make_rich_metrics
from tests.test_otap_groups import mk_span, res, scope
from tests.test_otap_traces import make_groups as trace_fixture


def wire(bar: BatchArrowRecords) raises -> BatchArrowRecords:
    """Through the protobuf wire format, like a gRPC stream would."""
    var raw = bar.encode()
    return BatchArrowRecords.decode(Span(raw))


def same(label: String, want: List[String], got: List[String]) raises:
    var d = first_diff(want, got)
    if d.byte_length() > 0:
        raise Error("FAIL " + label + ": " + d)


def nonempty_logs(gs: List[LogGroup]) -> List[Int]:
    var out = List[Int]()
    for g in range(len(gs)):
        if len(gs[g].records) > 0:
            out.append(len(gs[g].records))
    return out^


def nonempty_spans(gs: List[SpanGroup]) -> List[Int]:
    var out = List[Int]()
    for g in range(len(gs)):
        if len(gs[g].spans) > 0:
            out.append(len(gs[g].spans))
    return out^


def nonempty_metrics(gs: List[MetricGroup]) -> List[Int]:
    var out = List[Int]()
    for g in range(len(gs)):
        if len(gs[g].metrics) > 0:
            out.append(len(gs[g].metrics))
    return out^


def same_shape(label: String, a: List[Int], b: List[Int]) raises:
    var ok = len(a) == len(b)
    if ok:
        for i in range(len(a)):
            if a[i] != b[i]:
                ok = False
    if not ok:
        raise Error("FAIL " + label + ": group shapes differ")


def rt_logs(
    label: String,
    batches: List[List[LogGroup]],
    dictionaries: Bool = True,
) raises -> OtapDecodeState:
    var enc = OtapLogsEncoder()
    enc.set_dictionaries(dictionaries)
    var st = OtapDecodeState()
    for b in range(len(batches)):
        var got = decode_logs(wire(enc.encode_groups(batches[b])), st)
        same(label + " batch " + String(b), canon_logs(batches[b]), canon_logs(got))
        same_shape(label, nonempty_logs(batches[b]), nonempty_logs(got))
    return st^


def rt_traces(label: String, batches: List[List[SpanGroup]]) raises -> OtapDecodeState:
    var enc = OtapTracesEncoder()
    var st = OtapDecodeState()
    for b in range(len(batches)):
        var got = decode_traces(wire(enc.encode(batches[b])), st)
        same(label + " batch " + String(b), canon_spans(batches[b]), canon_spans(got))
        same_shape(label, nonempty_spans(batches[b]), nonempty_spans(got))
    return st^


def rt_metrics(
    label: String, batches: List[List[MetricGroup]], metric_attrs: Bool = False
) raises -> OtapDecodeState:
    var enc = OtapMetricsEncoder()
    enc.emit_metric_attrs = metric_attrs
    var st = OtapDecodeState()
    for b in range(len(batches)):
        var got = decode_metrics(wire(enc.encode_groups(batches[b])), st)
        same(
            label + " batch " + String(b),
            canon_metrics(batches[b]),
            canon_metrics(got),
        )
        same_shape(label, nonempty_metrics(batches[b]), nonempty_metrics(got))
    return st^


def fixture_resource() -> Resource:
    var r = Resource()
    r.attributes.append(KeyValue("service.name", AnyValue("demo")))
    return r^


def test_logs_groups() raises:
    var batches = List[List[LogGroup]]()
    for b in range(3):
        var gs = List[LogGroup]()
        gs.append(LogGroup(res("a", True), scope("s0", "1", False)))
        gs.append(LogGroup(res("b"), scope("s1", "2", True)))
        gs.append(LogGroup(res("zz"), scope("unused", "9", True)))  # empty
        gs.append(LogGroup(res("a", True), scope("s2", "3", True)))
        for g in range(4):
            if g == 2:
                continue
            for i in range(2 if g != 1 else 1):
                var r = LogRecord("g" + String(g) + "r" + String(i))
                r.time_unix_nano = UInt64(10 * g + i + 1 + 100 * b)
                r.observed_time_unix_nano = UInt64(5 + g)
                r.severity_number = 5 + g
                r.severity_text = "T" + String(g)
                r.attributes.append(KeyValue("k", AnyValue(g)))
                r.attributes.append(KeyValue("z", AnyValue("same")))
                if i == 1:
                    var t = List[UInt8]()
                    var s = List[UInt8]()
                    for k in range(16):
                        t.append(UInt8(k + g))
                    for k in range(8):
                        s.append(UInt8(k + 9))
                    r.trace_id = t^
                    r.span_id = s^
                gs[g].records.append(r^)
        # empty values (type 0) and nested AnyValues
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
        for i in range(14):
            gs[0].records.append(nested_record(i + 14 * b))
        batches.append(gs^)
    _ = rt_logs("logs groups", batches)
    # same without dictionaries (plain columns)
    _ = rt_logs("logs groups plain", batches, dictionaries=False)
    print("OTAP-DEC-001 ok")


def test_logs_dict() raises:
    var batches = List[List[LogGroup]]()
    for b in range(30):
        var g = LogGroup(fixture_resource(), Scope())
        for i in range(20):
            g.records.append(dict_log(b * 20 + i))
        var gs = List[LogGroup]()
        gs.append(g^)
        batches.append(gs^)
    var st = rt_logs("logs dict", batches)
    check(st.resets >= 1, "a schema reset (u8 -> u16 keys) was seen by the decoder")

    # 70000 distinct keys: u8 -> u16 -> plain Utf8
    var enc = OtapLogsEncoder()
    var dst = OtapDecodeState()
    var nxt = 0
    var rows = 0
    while nxt < 70000:
        var recs = List[LogRecord]()
        var cnt = 200 if nxt == 0 else 1000
        for _ in range(cnt):
            var r = LogRecord("x")
            r.attributes.append(KeyValue("pk" + String(nxt), AnyValue(1)))
            recs.append(r^)
            nxt += 1
        var g = LogGroup(fixture_resource(), Scope())
        g.records = recs^
        var gs = List[LogGroup]()
        gs.append(g^)
        var got = decode_logs(wire(enc.encode_groups(gs)), dst)
        same("logs 70000 keys", canon_logs(gs), canon_logs(got))
        rows += len(got[0].records)
    check(rows == nxt, "all rows decoded")
    check(enc.log_attrs.resets == 2, "encoder: two resets (u8->u16->plain)")
    check(dst.resets >= 2, "decoder saw both resets")
    print("OTAP-DEC-002 ok")


def test_logs_idict() raises:
    var batches = List[List[LogGroup]]()
    for b in range(30):
        var g = LogGroup(fixture_resource(), Scope())
        for i in range(20):
            g.records.append(idict_log(b * 20 + i))
        var gs = List[LogGroup]()
        gs.append(g^)
        batches.append(gs^)
    var st = rt_logs("logs idict", batches)
    check(st.resets >= 1, "severity_number dictionary overflowed u8")
    print("OTAP-DEC-003 ok")


def test_traces() raises:
    var batches = List[List[SpanGroup]]()
    for b in range(2):
        batches.append(trace_fixture(b))
    _ = rt_traces("traces", batches)

    # groups with scope attributes, an empty group, empty values
    var gb = List[List[SpanGroup]]()
    for b in range(2):
        var gs = List[SpanGroup]()
        gs.append(SpanGroup(res("a", True), scope("s0", "1", False)))
        gs.append(SpanGroup(res("b"), scope("s1", "2", True)))
        gs.append(SpanGroup(res("c"), scope("unused", "9", True)))
        gs.append(SpanGroup(res("a", True), scope("s2", "3", True)))
        var k = 10 * b
        for g in range(4):
            if g == 2:
                continue
            for _ in range(3 if g != 1 else 2):
                var sp = mk_span(k)
                sp.attributes.append(KeyValue("empty", AnyValue.empty()))
                gs[g].spans.append(sp^)
                k += 1
        gb.append(gs^)
    _ = rt_traces("trace groups", gb)
    print("OTAP-DEC-004 ok")


def test_traces_columns_dict() raises:
    # optional SPANS columns appear mid-stream (new schema id each time)
    var batches = List[List[SpanGroup]]()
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
        batches.append(gs^)
    var st = rt_traces("trace columns", batches)
    check(st.resets >= 1, "schema reset for new optional columns")

    var db = List[List[SpanGroup]]()
    for b in range(30):
        var g = SpanGroup(fixture_resource(), Scope())
        for i in range(20):
            g.spans.append(dict_span(b * 20 + i))
        var gs = List[SpanGroup]()
        gs.append(g^)
        db.append(gs^)
    _ = rt_traces("traces dict", db)

    var ib = List[List[SpanGroup]]()
    for b in range(15):
        var g = SpanGroup(fixture_resource(), Scope())
        for i in range(20):
            g.spans.append(idict_span(b * 20 + i))
        var gs = List[SpanGroup]()
        gs.append(g^)
        ib.append(gs^)
    _ = rt_traces("traces idict", ib)
    print("OTAP-DEC-005 ok")


def metric_group(ms: List[Metric]) -> List[MetricGroup]:
    var g = MetricGroup(fixture_resource(), Scope())
    g.metrics = ms.copy()
    var gs = List[MetricGroup]()
    gs.append(g^)
    return gs^


def test_metrics_basic() raises:
    var batches = List[List[MetricGroup]]()
    for b in range(3):
        batches.append(metric_group(make_metrics(b)))
    _ = rt_metrics("metrics", batches)
    print("OTAP-DEC-006 ok")


def test_metrics_rich() raises:
    var batches = List[List[MetricGroup]]()
    for b in range(3):
        batches.append(metric_group(make_rich_metrics(b)))
    _ = rt_metrics("metrics rich", batches)

    var ab = List[List[MetricGroup]]()
    var ms = make_rich_metrics(0)
    ms[0].metadata.append(KeyValue("unit.hint", AnyValue("s")))
    ms[0].metadata.append(KeyValue("n", AnyValue(4)))
    ms[3].metadata.append(KeyValue("unit.hint", AnyValue("s")))
    ab.append(metric_group(ms))
    _ = rt_metrics("metrics metadata", ab, metric_attrs=True)
    print("OTAP-DEC-007 ok")


def test_metrics_groups_dict() raises:
    var gb = List[List[MetricGroup]]()
    for b in range(2):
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
                m.number_points.append(NumberDataPoint(g * 10 + i + b, UInt64(5)))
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
        gb.append(gs^)
    _ = rt_metrics("metric groups", gb)

    var db = List[List[MetricGroup]]()
    for b in range(30):
        var ms = List[Metric]()
        for i in range(20):
            ms.append(dict_metric(b * 20 + i))
        db.append(metric_group(ms))
    _ = rt_metrics("metrics dict", db)

    var ib = List[List[MetricGroup]]()
    for b in range(40):
        var ms = List[Metric]()
        for i in range(10):
            ms.append(idict_metric(b * 10 + i))
        ib.append(metric_group(ms))
    _ = rt_metrics("metrics idict", ib)
    print("OTAP-DEC-008 ok")


def test_split() raises:
    var gs = List[SpanGroup]()
    gs.append(SpanGroup(res("a"), scope("s0", "1", False)))
    gs.append(SpanGroup(res("b"), scope("s1", "2", True)))
    for i in range(70000):
        gs[i % 2 if i < 69990 else 1].spans.append(mk_span(i))
    var enc = OtapTracesEncoder()
    var bars = enc.encode_all(gs)
    check(len(bars) == 2, "two bars")
    var st = OtapDecodeState()
    var total = 0
    for i in range(len(bars)):
        var got = decode_traces(wire(bars[i]), st)
        for g in range(len(got)):
            total += len(got[g].spans)
    check(total == 70000, "all 70000 spans decoded")
    print("OTAP-DEC-009 ok")


def flip(raw: List[UInt8], seed: Int) -> List[UInt8]:
    var out = raw.copy()
    var x = seed * 2654435761 + 12345
    for _ in range(3):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        var at = (x >> 4) % len(out)
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        out[at] = out[at] ^ UInt8(1 << ((x >> 8) % 8))
    return out^


def test_malformed() raises:
    var enc = OtapLogsEncoder()
    var g = LogGroup(res("a", True), scope("s", "1", True))
    for i in range(6):
        g.records.append(nested_record(i))
    var gs = List[LogGroup]()
    gs.append(g^)
    var bar = enc.encode_groups(gs)
    var errors = 0
    var oks = 0
    # truncated payloads
    for p in range(len(bar.arrow_payloads)):
        var n = len(bar.arrow_payloads[p].record)
        var cut = 0
        while cut < n:
            var bad = bar.copy()
            var rec = List[UInt8]()
            for k in range(cut):
                rec.append(bar.arrow_payloads[p].record[k])
            bad.arrow_payloads[p].record = rec^
            var st = OtapDecodeState()
            try:
                _ = decode_logs(bad, st)
                oks += 1
            except:
                errors += 1
            cut += 1 + n // 40
    # bit flips in every payload
    for seed in range(300):
        var bad = bar.copy()
        var p = seed % len(bad.arrow_payloads)
        bad.arrow_payloads[p].record = flip(bad.arrow_payloads[p].record, seed)
        var st = OtapDecodeState()
        try:
            _ = decode_logs(bad, st)
            oks += 1
        except:
            errors += 1
    check(errors > 100, "malformed payloads are rejected with errors")
    print(
        "OTAP-DEC-010 ok (" + String(errors) + " errors, " + String(oks) + " tolerated)"
    )

    # traces and metrics: the same treatment on a smaller scale
    var tenc = OtapTracesEncoder()
    var tbar = tenc.encode(trace_fixture(0))
    for seed in range(200):
        var bad = tbar.copy()
        var p = seed % len(bad.arrow_payloads)
        bad.arrow_payloads[p].record = flip(bad.arrow_payloads[p].record, seed)
        var st = OtapDecodeState()
        try:
            _ = decode_traces(bad, st)
        except:
            pass
    var menc = OtapMetricsEncoder()
    var mbar = menc.encode_groups(metric_group(make_rich_metrics(0)))
    for seed in range(200):
        var bad = mbar.copy()
        var p = seed % len(bad.arrow_payloads)
        bad.arrow_payloads[p].record = flip(bad.arrow_payloads[p].record, seed)
        var st = OtapDecodeState()
        try:
            _ = decode_metrics(bad, st)
        except:
            pass


def test_state() raises:
    var enc = OtapLogsEncoder()
    var st = OtapDecodeState()
    var gs = List[LogGroup]()
    gs.append(LogGroup(fixture_resource(), Scope()))
    for i in range(3):
        gs[0].records.append(LogRecord("x" + String(i)))
    var bar = enc.encode_groups(gs)
    var raised = False
    # a payload without its schema message (fresh state, second batch)
    _ = decode_logs(bar, st)
    var bar2 = enc.encode_groups(gs)
    var fresh = OtapDecodeState()
    try:
        _ = decode_logs(bar2, fresh)
    except e:
        raised = True
        var s = status_invalid(bar2, String(e))
        check(s.status_code == 3 and s.batch_id == bar2.batch_id, "invalid status")
    check(raised, "a payload without a schema message is an error")
    var ok = status_ok(bar)
    check(ok.status_code == 0 and ok.batch_id == bar.batch_id, "ok status")
    # wrong payload type for the signal
    var wrong = bar.copy()
    wrong.arrow_payloads[0].type = 40
    raised = False
    try:
        var st2 = OtapDecodeState()
        _ = decode_logs(wrong, st2)
    except:
        raised = True
    check(raised, "a traces payload in a logs batch is an error")
    # empty batch
    var empty = BatchArrowRecords()
    var st3 = OtapDecodeState()
    check(len(decode_logs(empty, st3)) == 0, "empty batch decodes to nothing")
    print("OTAP-DEC-011 ok")


def main() raises:
    # `mojo run ... tests/test_otap_decode.mojo [name]` runs one scenario.
    var args = argv()
    var only = String("")
    if len(args) > 1:
        only = String(args[1])
    var all = only.byte_length() == 0
    if all or only == "logs":
        test_logs_groups()
    if all or only == "logs_dict":
        test_logs_dict()
    if all or only == "logs_idict":
        test_logs_idict()
    if all or only == "traces":
        test_traces()
    if all or only == "traces_dict":
        test_traces_columns_dict()
    if all or only == "metrics":
        test_metrics_basic()
    if all or only == "metrics_rich":
        test_metrics_rich()
    if all or only == "metrics_groups":
        test_metrics_groups_dict()
    if all or only == "split":
        test_split()
    if all or only == "malformed":
        test_malformed()
    if all or only == "state":
        test_state()
