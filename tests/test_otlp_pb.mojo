"""OTLP-PB-001..012: OTLP protobuf codec (logs, traces, metrics) against the
official Python `opentelemetry-proto` package.

001 Mojo-encoded fixtures equal Python's bytes exactly (all AnyValue kinds,
    every signal field, all metric kinds, exemplars, min/max, metadata).
002 Python-encoded fixtures decode to the expected model and re-encode to the
    same bytes.
003 Service responses (partial_success) encode/decode like Python.
004 Fuzz: Python-generated random requests (fixed seed) decode in Mojo and the
    Mojo re-encoding parses in Python to an equal message.
005 Round trip decode(encode(x)) == x for generated models; Mojo output is
    canonical (Python re-serializes it byte-identically).
006 Packed and unpacked repeated numeric fields (and mixes) decode.
007 Unknown fields of every wire type are skipped at every nesting level.
008 Malformed input raises (truncation at every byte, bit flips, bad lengths,
    bad UTF-8, group wire types, field number 0, over-long varint).
009 AnyValue depth limit.
010 Wrong wire type on a known field is skipped like an unknown field.
011 Last oneof member wins (AnyValue, metric data, number value).
012 Empty request, absent scope/resource.
"""

from std.memory import bitcast

from mojo_otel.otlp.proto_common import (
    MAX_DEPTH,
    decode_export_response,
    pb_msg,
    pb_varint_always,
    pb_fixed64_always,
    pb_string_always,
    put_fixed32,
)
from mojo_otel.otlp.proto_logs import (
    decode_logs_request,
    decode_logs_response,
    encode_logs_request,
    encode_logs_response,
)
from mojo_otel.otlp.proto_metrics import (
    decode_metrics_request,
    decode_metrics_response,
    encode_metrics_request,
    encode_metrics_response,
)
from mojo_otel.otlp.proto_traces import (
    decode_traces_request,
    decode_traces_response,
    encode_traces_request,
    encode_traces_response,
)
from mojo_otel.proto.wire import put_tag, put_varint
from mojo_otel.sdk.metrics import MetricKind
from mojo_otel.sdk.types import AnyValue
from tests.otlp_pb_util import *
from tests.pyref.harness import check, read_text, sh


def dump_of(kind: String, raw: List[UInt8]) raises -> String:
    if kind == "logs":
        return d_logs(decode_logs_request(Span(raw)))
    if kind == "traces":
        return d_traces(decode_traces_request(Span(raw)))
    return d_metrics(decode_metrics_request(Span(raw)))


def reencode(kind: String, raw: List[UInt8]) raises -> List[UInt8]:
    if kind == "logs":
        return encode_logs_request(decode_logs_request(Span(raw)))
    if kind == "traces":
        return encode_traces_request(decode_traces_request(Span(raw)))
    return encode_metrics_request(decode_metrics_request(Span(raw)))


def encode_fixture(kind: String) -> List[UInt8]:
    if kind == "logs":
        return encode_logs_request(logs_fixture())
    if kind == "traces":
        return encode_traces_request(traces_fixture())
    return encode_metrics_request(metrics_fixture())


def fixture_dump(kind: String) -> String:
    if kind == "logs":
        return d_logs(logs_fixture())
    if kind == "traces":
        return d_traces(traces_fixture())
    return d_metrics(metrics_fixture())


def decodes(kind: String, raw: List[UInt8]) -> Bool:
    """True if the decoder accepts `raw` (it must never crash)."""
    try:
        _ = dump_of(kind, raw)
        return True
    except:
        return False


def test_001_002(refs: String) raises:
    var kinds = ["logs", "traces", "metrics"]
    for i in range(3):
        var k = String(kinds[i])
        var want = lookup(refs, k)
        var mine = encode_fixture(k)
        check(hexs(mine) == want, "OTLP-PB-001 " + k + " bytes differ from Python")
        var py = unhex(want)
        check(
            dump_of(k, py) == fixture_dump(k),
            "OTLP-PB-002 "
            + k
            + " decoded model differs:\n"
            + dump_of(k, py)
            + "\n---\n"
            + fixture_dump(k),
        )
        check(hexs(reencode(k, py)) == want, "OTLP-PB-002 " + k + " re-encode differs")


def test_003(refs: String) raises:
    var lr = encode_logs_response(3, "bad hé")
    check(hexs(lr) == lookup(refs, "logs_resp"), "OTLP-PB-003 logs response bytes")
    var d = decode_logs_response(Span(unhex(lookup(refs, "logs_resp"))))
    check(
        d.has_partial_success and d.rejected == 3 and d.error_message == "bad hé",
        "003 logs decode",
    )
    var mr = encode_metrics_response(1099511627776)
    check(
        hexs(mr) == lookup(refs, "metrics_resp"), "OTLP-PB-003 metrics response bytes"
    )
    var dm = decode_metrics_response(Span(mr))
    check(dm.rejected == 1099511627776 and dm.error_message == "", "003 metrics decode")
    var tr = encode_traces_response(0, "warn")
    check(hexs(tr) == lookup(refs, "traces_resp"), "OTLP-PB-003 traces response bytes")
    var dt = decode_traces_response(Span(tr))
    check(dt.rejected == 0 and dt.error_message == "warn", "003 traces decode")
    var ok = decode_export_response(Span(encode_logs_response()))
    check(not ok.has_partial_success and ok.rejected == 0, "003 full success is empty")
    check(len(encode_logs_response()) == 0, "003 empty bytes for success")
    # negative rejected count (int64) survives
    var neg = decode_export_response(Span(encode_logs_response(-2, "")))
    check(neg.rejected == -2, "003 negative rejected")


def test_004() raises:
    check(sh("python3 tests/pyref/otlp_pb_ref.py fuzzgen 20240607 60") == 0, "fuzzgen")
    var kinds = ["logs", "traces", "metrics"]
    var total = 0
    for i in range(3):
        var k = String(kinds[i])
        var ls = lines(read_text("/tmp/otlp_pb_fuzz_" + k + ".in"))
        var out = String("")
        for j in range(len(ls)):
            var raw = unhex(ls[j])
            var re = reencode(k, raw)
            out += hexs(re) + "\n"
            # decode(re-encode) is the same model (idempotent)
            check(
                dump_of(k, re) == dump_of(k, raw),
                "OTLP-PB-004 " + k + " #" + String(j) + " unstable",
            )
            total += 1
        with open("/tmp/otlp_pb_fuzz_" + k + ".out", "w") as f:
            f.write(out)
    check(total == 180, "fuzz count " + String(total))
    check(
        sh("python3 tests/pyref/otlp_pb_ref.py fuzzcheck") == 0,
        "OTLP-PB-004 python comparison",
    )


def test_005() raises:
    var logs_hex = String("")
    var traces_hex = String("")
    var metrics_hex = String("")
    for seed in range(1, 151):
        var r = Rng(seed)
        var lg = gen_logs(r)
        var le = encode_logs_request(lg)
        check(
            d_logs(decode_logs_request(Span(le))) == d_logs(lg),
            "OTLP-PB-005 logs seed " + String(seed),
        )
        logs_hex += hexs(le) + "\n"
        var tg = gen_traces(r)
        var te = encode_traces_request(tg)
        check(
            d_traces(decode_traces_request(Span(te))) == d_traces(tg),
            "OTLP-PB-005 traces seed " + String(seed),
        )
        traces_hex += hexs(te) + "\n"
        var mg = gen_metrics(r)
        var me = encode_metrics_request(mg)
        check(
            d_metrics(decode_metrics_request(Span(me))) == d_metrics(mg),
            "OTLP-PB-005 metrics seed " + String(seed),
        )
        check(hexs(reencode("metrics", me)) == hexs(me), "005 metrics re-encode")
        metrics_hex += hexs(me) + "\n"
    for name in ["logs", "traces", "metrics"]:
        var body = logs_hex if name == "logs" else (
            traces_hex if name == "traces" else metrics_hex
        )
        with open("/tmp/otlp_pb_rt_" + String(name) + ".hex", "w") as f:
            f.write(body)
        check(
            sh(
                "python3 tests/pyref/otlp_pb_ref.py parsecheck "
                + String(name)
                + " /tmp/otlp_pb_rt_"
                + String(name)
                + ".hex"
            )
            == 0,
            "OTLP-PB-005 python parse/canonical " + String(name),
        )


# ---- raw message builders for the hand-made cases


def add(mut o: List[UInt8], x: List[UInt8]):
    o.extend(Span(x))


def sb(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    var b = s.as_bytes()
    for i in range(len(b)):
        o.append(b[i])
    return o^


def wrap(field: Int, body: List[UInt8]) -> List[UInt8]:
    var o = List[UInt8]()
    pb_msg(o, field, body)
    return o^


def fx64(field: Int, v: UInt64) -> List[UInt8]:
    var o = List[UInt8]()
    pb_fixed64_always(o, field, v)
    return o^


def vi(field: Int, v: UInt64) -> List[UInt8]:
    var o = List[UInt8]()
    pb_varint_always(o, field, v)
    return o^


def fbits(x: Float64) -> UInt64:
    return bitcast[DType.uint64](x)


def request_with_metric(metric: List[UInt8]) -> List[UInt8]:
    return wrap(1, wrap(2, wrap(2, metric)))


def request_with_log(rec: List[UInt8]) -> List[UInt8]:
    return wrap(1, wrap(2, wrap(2, rec)))


def packed_doubles(field: Int, vs: List[Float64]) -> List[UInt8]:
    var body = List[UInt8]()
    for v in vs:
        var b = fbits(v)
        for i in range(8):
            body.append(UInt8((b >> UInt64(8 * i)) & 0xFF))
    return wrap(field, body)


def packed_u64(field: Int, vs: List[UInt64]) -> List[UInt8]:
    var body = List[UInt8]()
    for v in vs:
        for i in range(8):
            body.append(UInt8((v >> UInt64(8 * i)) & 0xFF))
    return wrap(field, body)


def packed_varints(field: Int, vs: List[Int]) -> List[UInt8]:
    var body = List[UInt8]()
    for v in vs:
        put_varint(body, UInt64(v))
    return wrap(field, body)


def test_006() raises:
    # histogram: bucket_counts as unpacked fixed64 elements and a packed run
    var dp = List[UInt8]()
    add(dp, fx64(6, 10))
    add(dp, fx64(6, 20))
    add(dp, packed_u64(6, [UInt64(30), 40]))
    add(dp, fx64(7, fbits(1.5)))
    add(dp, fx64(7, fbits(2.5)))
    add(dp, packed_doubles(7, [3.5, 4.5]))
    var m = wrap(9, wrap(1, dp))
    var groups = decode_metrics_request(Span(request_with_metric(m)))
    ref hp = groups[0].metrics[0].histogram_points[0]
    check(groups[0].metrics[0].kind == MetricKind.HISTOGRAM, "006 kind")
    check(
        d_u64s(hp.bucket_counts) == "[10,20,30,40,]",
        "OTLP-PB-006 bucket_counts " + d_u64s(hp.bucket_counts),
    )
    check(
        d_floats(hp.explicit_bounds) == "[1.5,2.5,3.5,4.5,]",
        "OTLP-PB-006 bounds " + d_floats(hp.explicit_bounds),
    )
    # exponential histogram buckets: unpacked varints then packed; sint32 offset
    var buckets = List[UInt8]()
    add(buckets, vi(1, 7))
    add(buckets, vi(2, 5))
    add(buckets, vi(2, 300))
    add(buckets, packed_varints(2, [1, 128]))
    var m2 = wrap(10, wrap(1, wrap(8, buckets)))
    var g2 = decode_metrics_request(Span(request_with_metric(m2)))
    ref ep = g2[0].metrics[0].exp_histogram_points[0]
    check(ep.positive.offset == -4, "006 zigzag offset " + String(ep.positive.offset))
    check(
        d_u64s(ep.positive.bucket_counts) == "[5,300,1,128,]",
        "OTLP-PB-006 exp buckets " + d_u64s(ep.positive.bucket_counts),
    )
    # malformed packed length (not a multiple of 8) raises
    var bm = wrap(9, wrap(1, wrap(6, List[UInt8](length=5, fill=1))))
    check(
        not decodes("metrics", request_with_metric(bm)), "OTLP-PB-006 bad packed length"
    )


def unknowns() -> List[UInt8]:
    """Unknown fields 90..93 of every legal wire type."""
    var o = List[UInt8]()
    put_tag(o, 90, 0)
    put_varint(o, 123456789)
    put_tag(o, 91, 1)
    o.extend(Span(ids(8, 1)))
    put_tag(o, 92, 2)
    put_varint(o, 3)
    o.extend(Span(ids(3, 1)))
    put_tag(o, 93, 5)
    put_fixed32(o, 77)
    return o^


def test_007() raises:
    var u = unknowns()
    var rec = List[UInt8]()
    add(rec, u)
    add(rec, wrap(5, wrap(1, sb("hi"))))
    add(rec, u)
    add(rec, vi(2, 9))
    var req = request_with_log(rec)
    add(req, u)
    var gs = decode_logs_request(Span(req))
    check(len(gs) == 1 and len(gs[0].records) == 1, "007 shape")
    check(
        gs[0].records[0].body == "hi" and gs[0].records[0].severity_number == 9,
        "OTLP-PB-007 log fields survive",
    )
    # unknown fields at the top level of every fixture and in an extra
    # ResourceX that holds nothing else
    var kinds = ["logs", "traces", "metrics"]
    for i in range(3):
        var k = String(kinds[i])
        var raw = encode_fixture(k)
        var with_tail = raw.copy()
        add(with_tail, u)
        check(dump_of(k, with_tail) == fixture_dump(k), "OTLP-PB-007 top-level " + k)
        var extra = wrap(1, u)
        add(extra, raw)
        check(dump_of(k, extra) == fixture_dump(k), "OTLP-PB-007 resource-level " + k)


def test_008() raises:
    var kinds = ["logs", "traces", "metrics"]
    var raised = 0
    for i in range(3):
        var k = String(kinds[i])
        var raw = encode_fixture(k)
        for n in range(len(raw)):
            var cut = List[UInt8]()
            for j in range(n):
                cut.append(raw[j])
            if not decodes(k, cut):
                raised += 1
        # bit flips and byte replacement, deterministic
        var r = Rng(99 + i)
        for _ in range(3000):
            var m = raw.copy()
            for _ in range(1 + r.next(3)):
                var p = r.next(len(m))
                if r.next(2) == 0:
                    m[p] = m[p] ^ UInt8(1 << r.next(8))
                else:
                    m[p] = UInt8(r.next(256))
            _ = decodes(k, m)
        for _ in range(500):
            var g = List[UInt8]()
            for _ in range(r.next(64)):
                g.append(UInt8(r.next(256)))
            _ = decodes(k, g)
    check(raised > 100, "OTLP-PB-008 truncations raise (" + String(raised) + ")")
    var cases = [
        "0a",  # length missing
        "0a05",  # length exceeds buffer
        "0aff",  # varint truncated
        "08",  # varint field truncated
        "0a0a0a",  # nested length too long
        "ffffffffffffffffffff01",  # varint too long
        "00",  # field number 0
        "0b",  # start group (wire type 3)
        "0c",  # end group
        "0e",  # wire type 6
        "0f",  # wire type 7
        "090000",  # fixed64 truncated
        "0d0000",  # fixed32 truncated
        "0a808080808080808080ff01",  # length > 2^63
        "0affffffff0f",  # 4 GiB length
    ]
    for i in range(len(cases)):
        for j in range(3):
            var k = String(kinds[j])
            check(
                not decodes(k, unhex(cases[i])),
                "OTLP-PB-008 malformed '" + String(cases[i]) + "' accepted by " + k,
            )
    check(
        not decodes("logs", request_with_log(wrap(3, bl([0xC3, 0x28])))),
        "OTLP-PB-008 bad utf8",
    )
    check(
        not decodes("logs", request_with_log(wrap(3, bl([0xC0, 0x80])))),
        "OTLP-PB-008 overlong utf8",
    )
    check(
        not decodes("logs", request_with_log(wrap(3, bl([0xED, 0xA0, 0x80])))),
        "OTLP-PB-008 surrogate utf8",
    )
    check(
        not decodes("logs", request_with_log(wrap(3, bl([0xF0, 0x9F, 0x98])))),
        "OTLP-PB-008 truncated utf8",
    )
    check(
        not decodes("logs", request_with_log(wrap(3, bl([0xF4, 0x90, 0x80, 0x80])))),
        "OTLP-PB-008 > U+10FFFF",
    )
    check(
        decodes("logs", request_with_log(wrap(3, bl([0xF0, 0x9F, 0x98, 0x80, 0x41])))),
        "OTLP-PB-008 valid 4-byte utf8",
    )


def nested_array(n: Int) -> List[UInt8]:
    """AnyValue body with `n` levels of array nesting around an int."""
    var v = vi(3, 1)
    for _ in range(n):
        v = wrap(5, wrap(1, v))
    return v^


def test_009() raises:
    check(
        decodes("logs", request_with_log(wrap(5, nested_array(MAX_DEPTH)))),
        "OTLP-PB-009 depth at limit accepted",
    )
    check(
        not decodes("logs", request_with_log(wrap(5, nested_array(MAX_DEPTH + 1)))),
        "OTLP-PB-009 depth over limit rejected",
    )
    check(
        not decodes("logs", request_with_log(wrap(5, nested_array(20000)))),
        "OTLP-PB-009 depth bomb rejected",
    )
    var v = vi(3, 1)
    for _ in range(MAX_DEPTH + 5):
        var kv = List[UInt8]()
        add(kv, wrap(1, sb("k")))
        add(kv, wrap(2, v))
        v = wrap(6, wrap(1, kv))
    check(not decodes("logs", request_with_log(wrap(5, v))), "OTLP-PB-009 kvlist depth")
    # the encoder truncates over-deep values instead of overflowing the stack
    var deep = AnyValue(1)
    for _ in range(MAX_DEPTH + 10):
        var a = AnyValue.array()
        a.append(deep)
        deep = a^
    var g = logs_fixture()
    g[0].records[0].set_body(deep)
    check(
        decodes("logs", encode_logs_request(g)),
        "OTLP-PB-009 deep model encodes and decodes",
    )


def test_010_011_012() raises:
    # 010: severity_text sent as a varint is skipped like an unknown field
    var rec = List[UInt8]()
    add(rec, vi(3, 5))
    add(rec, vi(2, 17))
    var gs = decode_logs_request(Span(request_with_log(rec)))
    check(
        gs[0].records[0].severity_text == "" and gs[0].records[0].severity_number == 17,
        "OTLP-PB-010 wrong wire type skipped",
    )
    # 011: AnyValue with two members: last wins
    var any2 = List[UInt8]()
    add(any2, wrap(1, sb("a")))
    add(any2, vi(3, 42))
    var g2 = decode_logs_request(Span(request_with_log(wrap(5, any2))))
    check(
        g2[0].records[0].has_body_value and g2[0].records[0].body_value.i == 42,
        "OTLP-PB-011 anyvalue last wins",
    )
    # metric with gauge then sum: sum wins, gauge points dropped
    var metric = wrap(5, wrap(1, fx64(6, 5)))
    var sumbody = List[UInt8]()
    add(sumbody, wrap(1, fx64(6, 7)))
    add(sumbody, vi(2, 1))
    add(sumbody, vi(3, 1))
    add(metric, wrap(7, sumbody))
    var g3 = decode_metrics_request(Span(request_with_metric(metric)))
    ref mt = g3[0].metrics[0]
    check(
        mt.kind == MetricKind.SUM
        and len(mt.number_points) == 1
        and mt.number_points[0].int_value == 7,
        "OTLP-PB-011 metric data last wins",
    )
    check(mt.temporality == 1 and mt.is_monotonic, "011 sum fields")
    # as_double then as_int in one point: int wins
    var dp = fx64(4, fbits(1.5))
    add(dp, fx64(6, 9))
    var g4 = decode_metrics_request(Span(request_with_metric(wrap(5, wrap(1, dp)))))
    check(
        g4[0].metrics[0].number_points[0].is_int
        and g4[0].metrics[0].number_points[0].int_value == 9,
        "011 number oneof",
    )
    # 012: empty request, ResourceLogs without scope/resource
    check(
        len(decode_logs_request(Span(List[UInt8]()))) == 0, "OTLP-PB-012 empty request"
    )
    check(len(decode_traces_request(Span(List[UInt8]()))) == 0, "012 empty traces")
    check(len(decode_metrics_request(Span(List[UInt8]()))) == 0, "012 empty metrics")
    var g5 = decode_logs_request(Span(wrap(1, wrap(2, List[UInt8]()))))
    check(
        len(g5) == 1 and len(g5[0].records) == 0 and g5[0].scope.name == "",
        "012 absent scope is empty (not the SDK default)",
    )
    check(
        len(decode_logs_request(Span(wrap(1, List[UInt8]())))) == 0,
        "012 resource without scopes",
    )


def main() raises:
    check(
        sh(
            "python3 tests/pyref/otlp_pb_ref.py ref > /tmp/otlp_pb_ref.txt && python3"
            " tests/pyref/otlp_pb_ref.py resp >> /tmp/otlp_pb_ref.txt"
        )
        == 0,
        "run otlp_pb_ref.py",
    )
    var refs = read_text("/tmp/otlp_pb_ref.txt")
    test_001_002(refs)
    print("OTLP-PB-001/002 ok")
    test_003(refs)
    print("OTLP-PB-003 ok")
    test_004()
    print("OTLP-PB-004 ok")
    test_005()
    print("OTLP-PB-005 ok")
    test_006()
    print("OTLP-PB-006 ok")
    test_007()
    print("OTLP-PB-007 ok")
    test_008()
    print("OTLP-PB-008 ok")
    test_009()
    print("OTLP-PB-009 ok")
    test_010_011_012()
    print("OTLP-PB-010/011/012 ok")
    print("test_otlp_pb: all passed")
