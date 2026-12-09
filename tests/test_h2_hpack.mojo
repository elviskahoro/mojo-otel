"""H2-001..H2-004: HPACK per RFC 7541 (Huffman, integers, tables)."""

from mojo_otel.h2.hpack import *


def hexs(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var d = digits.as_bytes()
    var o = List[UInt8]()
    for i in range(len(b)):
        o.append(d[Int(b[i]) >> 4])
        o.append(d[Int(b[i]) & 15])
    return String(unsafe_from_utf8=Span(o))


def unhex(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - (97 - 10 if b[i] >= 97 else 48)
        var lo = Int(b[i + 1]) - (97 - 10 if b[i + 1] >= 97 else 48)
        o.append(UInt8(hi * 16 + lo))
        i += 2
    return o^


def check(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def test_h2_001_huffman() raises:
    """H2-001: Huffman RFC 7541 C.4.1 vector and full byte-range round trip."""
    var h = Huffman()
    var out = List[UInt8]()
    h.encode(String("www.example.com").as_bytes(), out)
    check(
        hexs(out) == "f1e3c2e5f23a6ba0ab90f4ff", "encode www.example.com " + hexs(out)
    )
    var dec = h.decode(Span(out))
    check(String(unsafe_from_utf8=Span(dec)) == "www.example.com", "decode")
    var all = List[UInt8]()
    for i in range(256):
        all.append(UInt8(i))
    var enc = List[UInt8]()
    h.encode(Span(all), enc)
    var back = h.decode(Span(enc))
    check(len(back) == 256, "len")
    for i in range(256):
        check(back[i] == UInt8(i), "byte " + String(i))
    var bad = unhex("ff")  # padding too long / not valid
    var raised = False
    try:
        _ = h.decode(Span(bad))
    except:
        raised = True
    check(raised, "bad padding must raise")


def test_h2_002_integers() raises:
    """H2-002: HPACK integer coding (RFC 7541 C.1)."""
    var o = List[UInt8]()
    encode_int(o, 10, 5, 0)
    check(hexs(o) == "0a", "10/5")
    o = List[UInt8]()
    encode_int(o, 1337, 5, 0)
    check(hexs(o) == "1f9a0a", "1337/5")
    var p = 0
    check(decode_int(Span(o), p, 5) == 1337, "dec 1337")
    o = List[UInt8]()
    encode_int(o, 42, 8, 0)
    check(hexs(o) == "2a", "42/8")


def test_h2_003_rfc_c3_requests() raises:
    """H2-003: RFC 7541 C.3 request sequence without Huffman, dynamic table."""
    var d = HpackDecoder()
    var r1 = d.decode(Span(unhex("828684410f7777772e6578616d706c652e636f6d")))
    check(len(r1) == 4, "r1 len")
    check(r1[0].name == ":method" and r1[0].value == "GET", "r1[0]")
    check(r1[3].name == ":authority" and r1[3].value == "www.example.com", "r1[3]")
    check(d.table.size == 57, "table size 57")
    var r2 = d.decode(Span(unhex("828684be58086e6f2d6361636865")))
    check(len(r2) == 5, "r2 len")
    check(r2[3].value == "www.example.com", "r2 indexed dyn")
    check(r2[4].name == "cache-control" and r2[4].value == "no-cache", "r2[4]")
    check(d.table.size == 110, "table size 110")
    # C.4.1 with Huffman
    var d2 = HpackDecoder()
    var r3 = d2.decode(Span(unhex("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    check(r3[3].value == "www.example.com", "huffman authority")


def test_h2_004_encoder_roundtrip() raises:
    """H2-004: encoder output decodes identically; dynamic table eviction."""
    var e = HpackEncoder(256)
    var d = HpackDecoder(256)
    for round in range(5):
        var hs = List[Header]()
        hs.append(Header(":method", "POST"))
        hs.append(Header(":scheme", "https"))
        hs.append(
            Header(
                ":path",
                "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs",
            )
        )
        hs.append(Header("content-type", "application/grpc"))
        hs.append(Header("x-custom-" + String(round), "value-" + String(round * 1000)))
        hs.append(Header("te", "trailers"))
        var enc = e.encode(hs)
        var dec = d.decode(Span(enc))
        check(len(dec) == len(hs), "count")
        for i in range(len(hs)):
            check(
                dec[i].name == hs[i].name and dec[i].value == hs[i].value,
                "hdr " + hs[i].name,
            )
        check(d.table.size == e.table.size, "table sync")
    check(e.table.size <= 256, "evicted")


def main() raises:
    test_h2_001_huffman()
    test_h2_002_integers()
    test_h2_003_rfc_c3_requests()
    test_h2_004_encoder_roundtrip()
    print("test_h2_hpack: all passed")
