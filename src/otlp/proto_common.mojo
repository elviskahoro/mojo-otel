"""OTLP protobuf codec, shared part (OTLP-PB-*): wire cursor helpers, the
common messages (AnyValue, KeyValue, Resource, InstrumentationScope) and the
Export*ServiceResponse / partial_success message.

Decoding works on a borrowed `Span[UInt8]` with an explicit `[pos, end)` window
(no copies of nested messages). Every read is bounds checked and raises a
plain `Error` on malformed input; nothing indexes out of range. Rules:

- unknown fields (any wire type except groups) are skipped;
- a known field number sent with the wrong wire type is skipped as unknown
  (protobuf runtime behaviour), except repeated numeric fields, which accept
  both the packed (LEN) and the unpacked (single element) form;
- strings must be valid UTF-8;
- AnyValue nesting is limited to `MAX_DEPTH` and a request to `MAX_MESSAGE`
  bytes; a length prefix that exceeds the remaining bytes raises.

Encoders emit fields in ascending field-number order with proto3 default
omission (the same bytes the Python protobuf runtime serializes).
"""

from std.memory import ArcPointer, bitcast

from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope, id_is_set, norm_id
from mojo_otel.proto.wire import (
    WT_VARINT,
    WT_I64,
    WT_LEN,
    WT_I32,
    put_varint,
    put_tag,
)

comptime MAX_DEPTH = 64
"""Maximum nesting of AnyValue arrays/kvlists (decode raises, encode truncates
deeper values to the empty value)."""

comptime MAX_MESSAGE = 268435456
"""Largest request accepted by the decoders (256 MiB)."""


# ----------------------------------------------------------------- encoding


def i2u(v: Int) -> UInt64:
    """Two's complement reinterpretation (int64 -> uint64)."""
    return Int64(v).cast[DType.uint64]()


def u2i(v: UInt64) -> Int:
    return Int(v.cast[DType.int64]())


def u2i32(v: UInt64) -> Int:
    """Low 32 bits as a signed int32 (protobuf int32/enum decoding)."""
    return Int(UInt32(v & 0xFFFFFFFF).cast[DType.int32]())


def f2u(v: Float64) -> UInt64:
    return bitcast[DType.uint64](v)


def u2f(v: UInt64) -> Float64:
    return bitcast[DType.float64](v)


def put_fixed64(mut buf: List[UInt8], v: UInt64):
    for i in range(8):
        buf.append(UInt8((v >> UInt64(8 * i)) & 0xFF))


def put_fixed32(mut buf: List[UInt8], v: UInt32):
    for i in range(4):
        buf.append(UInt8((v >> UInt32(8 * i)) & 0xFF))


def pb_fixed64(mut buf: List[UInt8], field: Int, v: UInt64):
    """fixed64 / sfixed64: omitted when zero."""
    if v == 0:
        return
    put_tag(buf, field, WT_I64)
    put_fixed64(buf, v)


def pb_fixed64_always(mut buf: List[UInt8], field: Int, v: UInt64):
    put_tag(buf, field, WT_I64)
    put_fixed64(buf, v)


def pb_fixed32(mut buf: List[UInt8], field: Int, v: UInt32):
    if v == 0:
        return
    put_tag(buf, field, WT_I32)
    put_fixed32(buf, v)


def pb_double(mut buf: List[UInt8], field: Int, v: Float64):
    """double: omitted when +0.0 (bit pattern zero)."""
    var b = f2u(v)
    if b == 0:
        return
    put_tag(buf, field, WT_I64)
    put_fixed64(buf, b)


def pb_double_always(mut buf: List[UInt8], field: Int, v: Float64):
    put_tag(buf, field, WT_I64)
    put_fixed64(buf, f2u(v))


def pb_varint(mut buf: List[UInt8], field: Int, v: UInt64):
    """uint64/uint32/bool: omitted when zero."""
    if v == 0:
        return
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, v)


def pb_varint_always(mut buf: List[UInt8], field: Int, v: UInt64):
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, v)


def pb_int(mut buf: List[UInt8], field: Int, v: Int):
    """int32/int64/enum: omitted when zero, negatives take 10 bytes."""
    if v == 0:
        return
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, i2u(v))


def pb_uint32(mut buf: List[UInt8], field: Int, v: Int):
    """uint32 stored in an Int (negative values clamp to 0)."""
    if v <= 0:
        return
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, UInt64(v) & 0xFFFFFFFF)


def zigzag32(v: Int) -> UInt64:
    var z = (v << 1) ^ (v >> 31)
    return i2u(z) & 0xFFFFFFFF


def unzigzag32(u: UInt64) -> Int:
    var x = u & 0xFFFFFFFF
    return Int(x >> 1) ^ (-Int(x & 1))


def pb_sint32(mut buf: List[UInt8], field: Int, v: Int):
    if v == 0:
        return
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, zigzag32(v))


def pb_bytes(mut buf: List[UInt8], field: Int, data: List[UInt8]):
    """bytes: omitted when empty."""
    if len(data) == 0:
        return
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(len(data)))
    buf.extend(Span(data))


def pb_id(mut buf: List[UInt8], field: Int, data: List[UInt8]):
    """trace / span id: omitted when empty or all zero (the Collector's rule)."""
    if id_is_set(data):
        pb_bytes(buf, field, data)


def pb_string(mut buf: List[UInt8], field: Int, s: String):
    """string: omitted when empty."""
    var n = s.byte_length()
    if n == 0:
        return
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(n))
    var b = s.as_bytes()
    for i in range(n):
        buf.append(b[i])


def pb_string_always(mut buf: List[UInt8], field: Int, s: String):
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(s.byte_length()))
    var b = s.as_bytes()
    for i in range(s.byte_length()):
        buf.append(b[i])


def pb_msg(mut buf: List[UInt8], field: Int, sub: List[UInt8]):
    """Embedded message / repeated element: always written, even if empty."""
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(len(sub)))
    buf.extend(Span(sub))


def pb_packed_fixed64(mut buf: List[UInt8], field: Int, v: List[UInt64]):
    if len(v) == 0:
        return
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(8 * len(v)))
    for i in range(len(v)):
        put_fixed64(buf, v[i])


def pb_packed_double(mut buf: List[UInt8], field: Int, v: List[Float64]):
    if len(v) == 0:
        return
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(8 * len(v)))
    for i in range(len(v)):
        put_fixed64(buf, f2u(v[i]))


def pb_packed_varint(mut buf: List[UInt8], field: Int, v: List[UInt64]):
    if len(v) == 0:
        return
    var body = List[UInt8]()
    for i in range(len(v)):
        put_varint(body, v[i])
    pb_msg(buf, field, body)


def encode_any_value(v: AnyValue, depth: Int = 0) -> List[UInt8]:
    """AnyValue body (the oneof member, empty for the empty value)."""
    var o = List[UInt8]()
    var k = v.kind
    if k == AnyValue.STR:
        pb_string_always(o, 1, v.s)
    elif k == AnyValue.BOOL:
        pb_varint_always(o, 2, UInt64(1) if v.i != 0 else UInt64(0))
    elif k == AnyValue.INT:
        pb_varint_always(o, 3, i2u(v.i))
    elif k == AnyValue.DOUBLE:
        pb_double_always(o, 4, v.d)
    elif k == AnyValue.BYTES:
        put_tag(o, 7, WT_LEN)
        put_varint(o, UInt64(len(v.b)))
        o.extend(Span(v.b))
    elif (k == AnyValue.ARRAY or k == AnyValue.MAP) and depth < MAX_DEPTH:
        var inner = List[UInt8]()
        for i in range(len(v.items)):
            if k == AnyValue.ARRAY:
                pb_msg(inner, 1, encode_any_value(v.items[i][], depth + 1))
            else:
                var kv = List[UInt8]()
                pb_string(kv, 1, v.keys[i])
                pb_msg(kv, 2, encode_any_value(v.items[i][], depth + 1))
                pb_msg(inner, 1, kv)
        pb_msg(o, 5 if k == AnyValue.ARRAY else 6, inner)
    return o^


def encode_key_value(kv: KeyValue) -> List[UInt8]:
    var o = List[UInt8]()
    pb_string(o, 1, kv.key)
    pb_msg(o, 2, encode_any_value(kv.value))
    return o^


def pb_attrs(mut buf: List[UInt8], field: Int, attrs: List[KeyValue]):
    for i in range(len(attrs)):
        pb_msg(buf, field, encode_key_value(attrs[i]))


def encode_resource(r: Resource) -> List[UInt8]:
    """Resource body (schema_url lives on the enclosing Resource* message)."""
    var o = List[UInt8]()
    pb_attrs(o, 1, r.attributes)
    pb_uint32(o, 2, r.dropped_attributes_count)
    return o^


def encode_scope(s: Scope) -> List[UInt8]:
    """InstrumentationScope body (schema_url lives on the Scope* message)."""
    var o = List[UInt8]()
    pb_string(o, 1, s.name)
    pb_string(o, 2, s.version)
    pb_attrs(o, 3, s.attributes)
    pb_uint32(o, 4, s.dropped_attributes_count)
    return o^


# ----------------------------------------------------------------- decoding


def rd_varint(data: Span[UInt8, _], mut pos: Int, end: Int) raises -> UInt64:
    var result = UInt64(0)
    var shift = 0
    while True:
        if pos >= end:
            raise Error("otlp-pb: truncated varint")
        if shift >= 64:
            raise Error("otlp-pb: varint too long")
        var b = data[pos]
        pos += 1
        result |= UInt64(b & 0x7F) << UInt64(shift)
        if (b & 0x80) == 0:
            return result
        shift += 7


def rd_tag(
    data: Span[UInt8, _], mut pos: Int, end: Int, mut field: Int, mut wt: Int
) raises:
    var t = rd_varint(data, pos, end)
    if (t >> 3) == 0 or (t >> 3) > 0x1FFFFFFF:
        raise Error("otlp-pb: invalid field number")
    field = Int(t >> 3)
    wt = Int(t & 7)


def rd_len(
    data: Span[UInt8, _], mut pos: Int, end: Int, mut s: Int, mut e: Int
) raises:
    """Read a length prefix; the payload window is `[s, e)` and `pos` moves
    past it."""
    var n = rd_varint(data, pos, end)
    if n > UInt64(end - pos):
        raise Error("otlp-pb: length-delimited field exceeds message")
    s = pos
    e = pos + Int(n)
    pos = e


def rd_fixed64(data: Span[UInt8, _], mut pos: Int, end: Int) raises -> UInt64:
    if end - pos < 8:
        raise Error("otlp-pb: truncated fixed64")
    var v = UInt64(0)
    for i in range(8):
        v |= UInt64(data[pos + i]) << UInt64(8 * i)
    pos += 8
    return v


def rd_fixed32(data: Span[UInt8, _], mut pos: Int, end: Int) raises -> UInt32:
    if end - pos < 4:
        raise Error("otlp-pb: truncated fixed32")
    var v = UInt32(0)
    for i in range(4):
        v |= UInt32(data[pos + i]) << UInt32(8 * i)
    pos += 4
    return v


def rd_skip(data: Span[UInt8, _], mut pos: Int, end: Int, wt: Int) raises:
    if wt == WT_VARINT:
        _ = rd_varint(data, pos, end)
    elif wt == WT_I64:
        _ = rd_fixed64(data, pos, end)
    elif wt == WT_I32:
        _ = rd_fixed32(data, pos, end)
    elif wt == WT_LEN:
        var s = 0
        var e = 0
        rd_len(data, pos, end, s, e)
    else:
        raise Error("otlp-pb: unsupported wire type " + String(wt))


def rd_id(data: Span[UInt8, _], s: Int, e: Int) -> List[UInt8]:
    """trace / span id: an all-zero id decodes as absent (empty)."""
    return norm_id(rd_bytes(data, s, e))


def rd_bytes(data: Span[UInt8, _], s: Int, e: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=e - s)
    for i in range(s, e):
        out.append(data[i])
    return out^


def valid_utf8(data: Span[UInt8, _], s: Int, e: Int) -> Bool:
    var i = s
    while i < e:
        var c = Int(data[i])
        if c < 0x80:
            i += 1
            continue
        var n: Int
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            n = 1
        elif c == 0xE0:
            n = 2
            lo = 0xA0
        elif c == 0xED:
            n = 2
            hi = 0x9F
        elif c >= 0xE1 and c <= 0xEF:
            n = 2
        elif c == 0xF0:
            n = 3
            lo = 0x90
        elif c == 0xF4:
            n = 3
            hi = 0x8F
        elif c >= 0xF1 and c <= 0xF3:
            n = 3
        else:
            return False
        if i + n >= e:
            return False
        var b1 = Int(data[i + 1])
        if b1 < lo or b1 > hi:
            return False
        for j in range(2, n + 1):
            var b = Int(data[i + j])
            if b < 0x80 or b > 0xBF:
                return False
        i += n + 1
    return True


def rd_string(data: Span[UInt8, _], s: Int, e: Int) raises -> String:
    # BENCH-054: one validating construction (stdlib SIMD validator) instead of
    # a byte loop here plus a second validation inside the String constructor.
    try:
        return String(from_utf8=data[s:e])
    except:
        raise Error("otlp-pb: invalid UTF-8 in string field")


def rd_packed_fixed64(
    data: Span[UInt8, _], mut pos: Int, end: Int, wt: Int, mut out: List[UInt64]
) raises:
    """One occurrence of a repeated fixed64 field (packed or single)."""
    if wt == WT_LEN:
        var s = 0
        var e = 0
        rd_len(data, pos, end, s, e)
        if (e - s) % 8 != 0:
            raise Error("otlp-pb: packed fixed64 length not a multiple of 8")
        var p = s
        while p < e:
            out.append(rd_fixed64(data, p, e))
    else:
        out.append(rd_fixed64(data, pos, end))


def rd_packed_double(
    data: Span[UInt8, _], mut pos: Int, end: Int, wt: Int, mut out: List[Float64]
) raises:
    if wt == WT_LEN:
        var s = 0
        var e = 0
        rd_len(data, pos, end, s, e)
        if (e - s) % 8 != 0:
            raise Error("otlp-pb: packed double length not a multiple of 8")
        var p = s
        while p < e:
            out.append(u2f(rd_fixed64(data, p, e)))
    else:
        out.append(u2f(rd_fixed64(data, pos, end)))


def rd_packed_varint(
    data: Span[UInt8, _], mut pos: Int, end: Int, wt: Int, mut out: List[UInt64]
) raises:
    if wt == WT_LEN:
        var s = 0
        var e = 0
        rd_len(data, pos, end, s, e)
        var p = s
        while p < e:
            out.append(rd_varint(data, p, e))
    else:
        out.append(rd_varint(data, pos, end))


def decode_any_value(
    data: Span[UInt8, _], s: Int, e: Int, depth: Int
) raises -> AnyValue:
    """AnyValue message in `[s, e)`; the last oneof member wins."""
    if depth > MAX_DEPTH:
        raise Error("otlp-pb: AnyValue nesting deeper than limit")
    var v = AnyValue.empty()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            v = AnyValue(rd_string(data, a, b))
        elif f == 2 and wt == WT_VARINT:
            v = AnyValue(rd_varint(data, pos, e) != 0)
        elif f == 3 and wt == WT_VARINT:
            v = AnyValue(u2i(rd_varint(data, pos, e)))
        elif f == 4 and wt == WT_I64:
            v = AnyValue(u2f(rd_fixed64(data, pos, e)))
        elif f == 5 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            v = AnyValue.array()
            var p = a
            while p < b:
                var f2 = 0
                var w2 = 0
                rd_tag(data, p, b, f2, w2)
                if f2 == 1 and w2 == WT_LEN:
                    var c = 0
                    var d = 0
                    rd_len(data, p, b, c, d)
                    v.items.append(
                        ArcPointer(decode_any_value(data, c, d, depth + 1))
                    )
                else:
                    rd_skip(data, p, b, w2)
        elif f == 6 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            v = AnyValue.map()
            var p = a
            while p < b:
                var f2 = 0
                var w2 = 0
                rd_tag(data, p, b, f2, w2)
                if f2 == 1 and w2 == WT_LEN:
                    var c = 0
                    var d = 0
                    rd_len(data, p, b, c, d)
                    var kv = decode_key_value(data, c, d, depth + 1)
                    v.keys.append(kv.key.copy())
                    v.items.append(ArcPointer(kv.value.copy()))
                else:
                    rd_skip(data, p, b, w2)
        elif f == 7 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            v = AnyValue(rd_bytes(data, a, b))
        else:
            rd_skip(data, pos, e, wt)
    return v^


def decode_key_value(
    data: Span[UInt8, _], s: Int, e: Int, depth: Int = 0
) raises -> KeyValue:
    var key = String("")
    var val = AnyValue.empty()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            key = rd_string(data, a, b)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            val = decode_any_value(data, a, b, depth)
        else:
            rd_skip(data, pos, e, wt)
    return KeyValue(key=key^, value=val^)


def decode_attr(
    data: Span[UInt8, _],
    mut pos: Int,
    end: Int,
    wt: Int,
    mut attrs: List[KeyValue],
) raises:
    """One occurrence of a repeated KeyValue field; `wt` must be LEN (else the
    field is skipped as unknown)."""
    if wt != WT_LEN:
        rd_skip(data, pos, end, wt)
        return
    var a = 0
    var b = 0
    rd_len(data, pos, end, a, b)
    attrs.append(decode_key_value(data, a, b))


def decode_resource(
    data: Span[UInt8, _], s: Int, e: Int, mut r: Resource
) raises:
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1:
            decode_attr(data, pos, e, wt, r.attributes)
        elif f == 2 and wt == WT_VARINT:
            r.dropped_attributes_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        else:
            rd_skip(data, pos, e, wt)


def decode_scope(data: Span[UInt8, _], s: Int, e: Int) raises -> Scope:
    var sc = Scope("", "")
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sc.name = rd_string(data, a, b)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sc.version = rd_string(data, a, b)
        elif f == 3:
            decode_attr(data, pos, e, wt, sc.attributes)
        elif f == 4 and wt == WT_VARINT:
            sc.dropped_attributes_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        else:
            rd_skip(data, pos, e, wt)
    return sc^


def check_request_size(data: Span[UInt8, _]) raises:
    if len(data) > MAX_MESSAGE:
        raise Error("otlp-pb: request larger than " + String(MAX_MESSAGE) + " bytes")


# --------------------------------------------------------------- responses


struct ExportResponse(Copyable, Movable):
    """Export{Logs,Traces,Metrics}ServiceResponse: `rejected` is
    rejected_log_records / rejected_spans / rejected_data_points."""

    var has_partial_success: Bool
    var rejected: Int
    var error_message: String

    def __init__(out self):
        self.has_partial_success = False
        self.rejected = 0
        self.error_message = ""


def encode_export_response(rejected: Int, error_message: String) -> List[UInt8]:
    """Empty bytes (full success) when nothing was rejected and there is no
    message, else `partial_success { rejected, error_message }`."""
    var o = List[UInt8]()
    if rejected == 0 and error_message.byte_length() == 0:
        return o^
    var ps = List[UInt8]()
    pb_int(ps, 1, rejected)
    pb_string(ps, 2, error_message)
    pb_msg(o, 1, ps)
    return o^


def decode_export_response(data: Span[UInt8, _]) raises -> ExportResponse:
    check_request_size(data)
    var r = ExportResponse()
    var pos = 0
    var end = len(data)
    while pos < end:
        var f = 0
        var wt = 0
        rd_tag(data, pos, end, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, end, a, b)
            r.has_partial_success = True
            var p = a
            while p < b:
                var f2 = 0
                var w2 = 0
                rd_tag(data, p, b, f2, w2)
                if f2 == 1 and w2 == WT_VARINT:
                    r.rejected = u2i(rd_varint(data, p, b))
                elif f2 == 2 and w2 == WT_LEN:
                    var c = 0
                    var d = 0
                    rd_len(data, p, b, c, d)
                    r.error_message = rd_string(data, c, d)
                else:
                    rd_skip(data, p, b, w2)
        else:
            rd_skip(data, pos, end, wt)
    return r^
