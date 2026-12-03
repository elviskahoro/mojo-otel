"""Minimal CBOR (RFC 8949) encoder for OTAP `ser` columns (OTAP-CBOR-*).

Definite-length items only; integers use the shortest form, floats are always
float64 (0xfb), maps keep insertion order.
"""

from std.memory import bitcast
from mojo_otel.sdk.types import AnyValue


def _head(mut out: List[UInt8], major: Int, n: UInt64):
    var m = UInt8(major << 5)
    if n < 24:
        out.append(m | UInt8(n))
        return
    var w = 1
    var ai = 24
    if n > 0xFFFFFFFF:
        w = 8
        ai = 27
    elif n > 0xFFFF:
        w = 4
        ai = 26
    elif n > 0xFF:
        w = 2
        ai = 25
    out.append(m | UInt8(ai))
    for i in range(w):
        out.append(UInt8((n >> UInt64(8 * (w - 1 - i))) & 0xFF))


def cbor_int(mut out: List[UInt8], v: Int):
    if v >= 0:
        _head(out, 0, UInt64(v))
    else:
        _head(out, 1, UInt64(-1 - v))  # -1-v never overflows for Int


def cbor_float(mut out: List[UInt8], v: Float64):
    out.append(UInt8(0xFB))
    var bits = bitcast[DType.uint64](v)
    for i in range(8):
        out.append(UInt8((bits >> UInt64(8 * (7 - i))) & 0xFF))


def cbor_text(mut out: List[UInt8], s: String):
    var b = s.as_bytes()
    _head(out, 3, UInt64(len(b)))
    for x in b:
        out.append(x)


def cbor_bytes(mut out: List[UInt8], b: List[UInt8]):
    _head(out, 2, UInt64(len(b)))
    for x in b:
        out.append(x)


def cbor_bool(mut out: List[UInt8], v: Bool):
    out.append(UInt8(0xF5) if v else UInt8(0xF4))


def cbor_null(mut out: List[UInt8]):
    out.append(UInt8(0xF6))


def cbor_array_header(mut out: List[UInt8], n: Int):
    _head(out, 4, UInt64(n))


def cbor_map_header(mut out: List[UInt8], n: Int):
    _head(out, 5, UInt64(n))


def cbor_any(mut out: List[UInt8], v: AnyValue):
    """Encode an AnyValue (recursively for ARRAY/MAP)."""
    var k = v.kind
    if k == AnyValue.STR:
        cbor_text(out, v.s)
    elif k == AnyValue.BOOL:
        cbor_bool(out, v.i != 0)
    elif k == AnyValue.INT:
        cbor_int(out, v.i)
    elif k == AnyValue.DOUBLE:
        cbor_float(out, v.d)
    elif k == AnyValue.BYTES:
        cbor_bytes(out, v.b)
    elif k == AnyValue.ARRAY:
        cbor_array_header(out, len(v.items))
        for i in range(len(v.items)):
            cbor_any(out, v.items[i][])
    elif k == AnyValue.MAP:
        cbor_map_header(out, len(v.items))
        for i in range(len(v.items)):
            cbor_text(out, v.keys[i])
            cbor_any(out, v.items[i][])
    else:
        cbor_null(out)


def encode_cbor(v: AnyValue) -> List[UInt8]:
    var out = List[UInt8]()
    cbor_any(out, v)
    return out^
