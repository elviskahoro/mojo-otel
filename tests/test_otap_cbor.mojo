"""OTAP-CBOR-001: CBOR encoder matches RFC 8949 Appendix A vectors byte for byte.
OTAP-CBOR-002: nested map/array attributes and bodies encode to OTAP `ser`
columns that pyarrow reads and a CBOR decoder maps back to the input; map/slice
rows are never quasi-delta encoded; non-string bodies use body.int/double/bool/bytes.
OTAP-CBOR-003: OTLP/JSON arrayValue/kvlistValue."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.cbor import *
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otlp.json import encode_logs
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope
from tests.pyref.anyvalue_data import nested_record


def hexs(b: List[UInt8]) -> String:
    var d = "0123456789abcdef"
    var o = String()
    for x in b:
        o += String(d[byte = Int(x >> 4)])
        o += String(d[byte = Int(x & 15)])
    return o^


def expect(got: List[UInt8], want: String) raises:
    var g = hexs(got)
    if g != want:
        raise Error("cbor mismatch: got " + g + " want " + want)


def main() raises:
    # RFC 8949 Appendix A
    var o = List[UInt8]()
    cbor_int(o, 0)
    expect(o, "00")
    o = List[UInt8]()
    cbor_int(o, 23)
    expect(o, "17")
    o = List[UInt8]()
    cbor_int(o, 24)
    expect(o, "1818")
    o = List[UInt8]()
    cbor_int(o, 100)
    expect(o, "1864")
    o = List[UInt8]()
    cbor_int(o, 1000)
    expect(o, "1903e8")
    o = List[UInt8]()
    cbor_int(o, 1000000)
    expect(o, "1a000f4240")
    o = List[UInt8]()
    cbor_int(o, 1000000000000)
    expect(o, "1b000000e8d4a51000")
    o = List[UInt8]()
    cbor_int(o, -1)
    expect(o, "20")
    o = List[UInt8]()
    cbor_int(o, -10)
    expect(o, "29")
    o = List[UInt8]()
    cbor_int(o, -100)
    expect(o, "3863")
    o = List[UInt8]()
    cbor_int(o, -1000)
    expect(o, "3903e7")
    o = List[UInt8]()
    cbor_float(o, 1.1)
    expect(o, "fb3ff199999999999a")
    o = List[UInt8]()
    cbor_float(o, -4.1)
    expect(o, "fbc010666666666666")
    o = List[UInt8]()
    cbor_float(o, 1.0e300)
    expect(o, "fb7e37e43c8800759c")
    o = List[UInt8]()
    cbor_bool(o, False)
    cbor_bool(o, True)
    cbor_null(o)
    expect(o, "f4f5f6")
    o = List[UInt8]()
    cbor_text(o, "")
    cbor_text(o, "a")
    cbor_text(o, "IETF")
    cbor_text(o, "ü")
    cbor_text(o, "水")
    expect(o, "60" + "6161" + "6449455446" + "62c3bc" + "63e6b0b4")
    var raw = List[UInt8]()
    for i in range(1, 5):
        raw.append(UInt8(i))
    o = List[UInt8]()
    cbor_bytes(o, raw)
    expect(o, "4401020304")
    # [1, [2, 3], [4, 5]]
    var a = AnyValue.array()
    a.append(AnyValue(1))
    var a2 = AnyValue.array()
    a2.append(AnyValue(2))
    a2.append(AnyValue(3))
    a.append(a2)
    var a3 = AnyValue.array()
    a3.append(AnyValue(4))
    a3.append(AnyValue(5))
    a.append(a3)
    expect(encode_cbor(a), "8301820203820405")
    # {"a": 1, "b": [2, 3]}
    var m = AnyValue.map()
    m.put("a", AnyValue(1))
    m.put("b", a2)
    expect(encode_cbor(m), "a26161016162820203")
    expect(encode_cbor(AnyValue.array()), "80")
    expect(encode_cbor(AnyValue.map()), "a0")
    # 25 elements: array header 0x98 0x19
    var big = AnyValue.array()
    for i in range(25):
        big.append(AnyValue(i))
    var bb = encode_cbor(big)
    expect(List[UInt8](bb[0:2]), "9819")
    print("OTAP-CBOR-001 ok")

    # OTAP-CBOR-002: pyarrow + decoder
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    var enc = OtapLogsEncoder()
    var recs = List[LogRecord]()
    for i in range(14):
        recs.append(nested_record(i))
    var bar = enc.encode(res, Scope(), recs)
    write_file("/tmp/otap_cbor_bar.pb", bar.encode())
    run_checker("check_otap_cbor.py", "/tmp/otap_cbor_bar.pb", "14")

    # OTAP-CBOR-003: OTLP/JSON
    var js = encode_logs(res, Scope(), recs)
    write_file("/tmp/otap_cbor_json.json", List[UInt8](js.as_bytes()))
    run_checker("check_otap_cbor.py", "/tmp/otap_cbor_json.json", "json14")
    print("OTAP-CBOR-002/003 ok")
