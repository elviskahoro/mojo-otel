"""PROTO-001..PROTO-006: protobuf wire codec and Arrow service messages,
cross-checked byte-for-byte against the Python protobuf runtime."""

from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    BatchStatus,
    PAYLOAD_LOGS,
    PAYLOAD_SPAN_LINK_ATTRS,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_NUMBER_DATA_POINTS,
    STATUS_UNAVAILABLE,
)
from mojo_otel.proto.wire import Reader, put_varint
from tests.pyref.harness import check, payload, read_text, same, sh


def hexs(b: List[UInt8]) -> String:
    if len(b) == 0:
        return "-"
    var d = String("0123456789abcdef").as_bytes()
    var o = List[UInt8]()
    for i in range(len(b)):
        o.append(d[Int(b[i]) >> 4])
        o.append(d[Int(b[i]) & 15])
    return String(unsafe_from_utf8=Span(o))


def lookup(refs: String, name: String) raises -> String:
    for line in refs.split("\n"):
        var parts = line.split(" ")
        if len(parts) == 2 and String(parts[0]) == name:
            return String(parts[1])
    raise Error("no reference for " + name)


def unhex(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    if s == "-":
        return o^
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - (87 if b[i] >= 97 else 48)
        var lo = Int(b[i + 1]) - (87 if b[i + 1] >= 97 else 48)
        o.append(UInt8(hi * 16 + lo))
        i += 2
    return o^


def mk_payload(sid: String, t: Int, n: Int, seed: Int) -> ArrowPayload:
    return ArrowPayload(sid, t, payload(n, seed))


def test_001_varint() raises:
    """PROTO-001: varint encode/decode edge values."""
    var vals = [
        UInt64(0),
        1,
        127,
        128,
        300,
        16383,
        16384,
        (UInt64(1) << 63),
        UInt64.max_finite,
    ]
    for i in range(len(vals)):
        var b = List[UInt8]()
        put_varint(b, vals[i])
        var r = Reader(Span(b))
        check(r.read_varint() == vals[i], "varint " + String(vals[i]))
        check(r.at_end(), "consumed")
    var b = List[UInt8]()
    put_varint(b, 300)
    check(hexs(b) == "ac02", "300 -> ac02")


def test_002_truncated() raises:
    """PROTO-002: truncated/invalid input raises, never reads out of bounds."""
    var cases = ["80", "0a05616263", "0a", "10", "0805ff"]
    var n_raised = 0
    for i in range(len(cases)):
        var raised = False
        try:
            _ = BatchArrowRecords.decode(Span(unhex(cases[i])))
        except:
            raised = True
        if raised:
            n_raised += 1
    # "0805ff" is valid (field 1 = 5, then dangling 0xff tag) -> invalid too
    check(n_raised == 5, "all malformed inputs raise, got " + String(n_raised))


def test_003_encode_matches_python(refs: String) raises:
    """PROTO-003: BatchArrowRecords/ArrowPayload/BatchStatus encodings equal protobuf's.
    """
    var e = BatchArrowRecords()
    check(hexs(e.encode()) == lookup(refs, "bar_empty"), "bar_empty")

    var b = BatchArrowRecords()
    b.batch_id = 1
    b.arrow_payloads.append(mk_payload("schema-1", PAYLOAD_LOGS, 5, 1))
    check(hexs(b.encode()) == lookup(refs, "bar_one"), "bar_one")

    var m = BatchArrowRecords()
    m.batch_id = -1
    m.headers = payload(20, 9)
    m.arrow_payloads.append(mk_payload("a", PAYLOAD_RESOURCE_ATTRS, 300, 0))
    m.arrow_payloads.append(mk_payload("logs/v2", PAYLOAD_LOGS, 0, 1))
    m.arrow_payloads.append(mk_payload("zz" * 70, PAYLOAD_SPAN_LINK_ATTRS, 129, 2))
    check(hexs(m.encode()) == lookup(refs, "bar_multi"), "bar_multi")

    var i1 = BatchArrowRecords()
    i1.batch_id = (Int64(1) << 62) + 12345
    check(hexs(i1.encode()) == lookup(refs, "bar_bigid"), "bar_bigid")
    var i2 = BatchArrowRecords()
    i2.batch_id = Int64.min_finite
    check(hexs(i2.encode()) == lookup(refs, "bar_minid"), "bar_minid")

    var g = BatchArrowRecords()
    g.batch_id = 3
    g.arrow_payloads.append(ArrowPayload())
    g.arrow_payloads.append(mk_payload("x", PAYLOAD_NUMBER_DATA_POINTS, 70000, 4))
    check(hexs(g.encode()) == lookup(refs, "bar_big"), "bar_big")

    var s0 = BatchStatus()
    check(hexs(s0.encode()) == lookup(refs, "st_ok"), "st_ok")
    var s1 = BatchStatus()
    s1.batch_id = 7
    s1.status_code = STATUS_UNAVAILABLE
    s1.status_message = "unavailable: slow é"
    check(hexs(s1.encode()) == lookup(refs, "st_err"), "st_err")
    var s2 = BatchStatus()
    s2.batch_id = 123456789012
    s2.status_code = 16
    s2.status_message = "m"
    check(hexs(s2.encode()) == lookup(refs, "st_all_codes"), "st_all")

    var p = ArrowPayload("s", 26, [UInt8(0), UInt8(255)])
    check(hexs(p.encode()) == lookup(refs, "pl_basic"), "pl_basic")


def test_004_decode_python_bytes(refs: String) raises:
    """PROTO-004: decoding Python-produced bytes recovers every field."""
    var raw = unhex(lookup(refs, "bar_multi"))
    var d = BatchArrowRecords.decode(Span(raw))
    check(d.batch_id == -1, "batch_id")
    check(same(d.headers, payload(20, 9)), "headers")
    check(len(d.arrow_payloads) == 3, "payload count")
    check(d.arrow_payloads[0].schema_id == "a" and d.arrow_payloads[0].type == 1, "p0")
    check(same(d.arrow_payloads[0].record, payload(300, 0)), "p0 record")
    check(d.arrow_payloads[1].type == 30 and len(d.arrow_payloads[1].record) == 0, "p1")
    check(
        d.arrow_payloads[2].schema_id == "zz" * 70 and d.arrow_payloads[2].type == 45,
        "p2",
    )
    check(same(d.arrow_payloads[2].record, payload(129, 2)), "p2 record")
    check(hexs(d.encode()) == lookup(refs, "bar_multi"), "re-encode identical")

    var mn = BatchArrowRecords.decode(Span(unhex(lookup(refs, "bar_minid"))))
    check(mn.batch_id == Int64.min_finite, "min id")
    var big = BatchArrowRecords.decode(Span(unhex(lookup(refs, "bar_big"))))
    check(
        len(big.arrow_payloads) == 2 and len(big.arrow_payloads[1].record) == 70000,
        "big",
    )

    var st = BatchStatus.decode(Span(unhex(lookup(refs, "st_err"))))
    check(st.batch_id == 7 and st.status_code == 14, "status fields")
    check(st.status_message == "unavailable: slow é", "status msg")
    var ok = BatchStatus.decode(Span(unhex(lookup(refs, "st_ok"))))
    check(ok.batch_id == 0 and ok.status_code == 0 and ok.status_message == "", "ok")


def test_005_unknown_fields_skipped() raises:
    """PROTO-005: unknown fields of every wire type are skipped."""
    var s = BatchStatus()
    s.batch_id = 9
    s.status_message = "hi"
    var raw = s.encode()
    # field 15 varint=1, field 14 fixed32, field 13 fixed64, field 12 len(2)
    var extra = unhex(
        "7801" + "75" + "01020304" + "69" + "0102030405060708" + "620201ff"
    )
    for i in range(len(extra)):
        raw.append(extra[i])
    var d = BatchStatus.decode(Span(raw))
    check(d.batch_id == 9 and d.status_message == "hi", "known fields survive")


def test_006_field_numbers() raises:
    """PROTO-006: enum values and field numbers match arrow_service.proto."""
    var p = ArrowPayload("", 45, List[UInt8]())
    check(hexs(p.encode()) == "102d", "type field 2 = 45")
    var b = BatchArrowRecords()
    b.headers = [UInt8(1)]
    check(hexs(b.encode()) == "1a0101", "headers is field 3")
    var s = BatchStatus()
    s.status_message = "x"
    check(hexs(s.encode()) == "1a0178", "status_message is field 3")


def main() raises:
    check(
        sh("python3 tests/pyref/proto_ref.py > /tmp/mojo_otel_proto_ref.txt") == 0,
        "run proto_ref.py",
    )
    var refs = read_text("/tmp/mojo_otel_proto_ref.txt")
    test_001_varint()
    test_002_truncated()
    test_003_encode_matches_python(refs)
    test_004_decode_python_bytes(refs)
    test_005_unknown_fields_skipped()
    test_006_field_numbers()
    print("test_proto_codec: all passed")
