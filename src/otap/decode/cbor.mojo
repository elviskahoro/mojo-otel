"""CBOR (RFC 8949) decoder for OTAP `ser` columns (OTAP-DEC-*): inverse of
`otap/cbor.mojo`, also reads what the Go encoder writes (indefinite-length
maps and arrays, shortest floats, tags are skipped).

Maps need text keys (like the reference decoder); unsigned integers above
Int64.MAX, negative ones below Int64.MIN and unsupported simple values raise.
"""

from std.math import inf, nan
from std.memory import bitcast
from mojo_otel.sdk.types import AnyValue

comptime _MAX_DEPTH = 64
comptime _MAX_ITEMS = 1 << 24


struct _Cur(Movable):
    var d: List[UInt8]
    var pos: Int

    def __init__(out self, var d: List[UInt8]):
        self.d = d^
        self.pos = 0

    def need(self, n: Int) raises:
        if n < 0 or n > len(self.d) - self.pos:
            raise Error("cbor: truncated item")

    def byte(mut self) raises -> Int:
        self.need(1)
        var b = Int(self.d[self.pos])
        self.pos += 1
        return b

    def uint(mut self, n: Int) raises -> UInt64:
        self.need(n)
        var v = UInt64(0)
        for _ in range(n):
            v = (v << 8) | UInt64(self.d[self.pos])
            self.pos += 1
        return v

    def take(mut self, n: Int) raises -> List[UInt8]:
        self.need(n)
        var out = List[UInt8](capacity=n)
        for i in range(n):
            out.append(self.d[self.pos + i])
        self.pos += n
        return out^


def _arg(mut c: _Cur, ai: Int) raises -> UInt64:
    """Argument of an initial byte (additional information `ai` < 31)."""
    if ai < 24:
        return UInt64(ai)
    if ai == 24:
        return c.uint(1)
    if ai == 25:
        return c.uint(2)
    if ai == 26:
        return c.uint(4)
    if ai == 27:
        return c.uint(8)
    raise Error("cbor: reserved additional information " + String(ai))


def _half(h: Int) -> Float64:
    var sign = -1.0 if (h >> 15) & 1 == 1 else 1.0
    var exp = (h >> 10) & 0x1F
    var frac = h & 0x3FF
    if exp == 0:
        return sign * Float64(frac) * 5.960464477539063e-08  # 2^-24
    if exp == 31:
        if frac == 0:
            return sign * inf[DType.float64]()
        return nan[DType.float64]()
    var m = 1.0 + Float64(frac) / 1024.0
    var e = exp - 15
    var r = m
    if e >= 0:
        for _ in range(e):
            r *= 2.0
    else:
        for _ in range(-e):
            r /= 2.0
    return sign * r


def _is_break(c: _Cur) -> Bool:
    return c.pos < len(c.d) and c.d[c.pos] == 0xFF


def _text(mut c: _Cur, ai: Int) raises -> String:
    var bytes = List[UInt8]()
    if ai == 31:
        while True:
            var b = c.byte()
            if b == 0xFF:
                break
            if (b >> 5) != 3 or (b & 31) == 31:
                raise Error("cbor: bad chunk in indefinite text")
            bytes.extend(c.take(Int(_arg(c, b & 31))))
    else:
        bytes = c.take(_len(_arg(c, ai)))
    # validate UTF-8 (keys and values must be text)
    var i = 0
    var n = len(bytes)
    while i < n:
        var x = Int(bytes[i])
        var extra = 0
        if x < 0x80:
            extra = 0
        elif x >= 0xC2 and x <= 0xDF:
            extra = 1
        elif x >= 0xE0 and x <= 0xEF:
            extra = 2
        elif x >= 0xF0 and x <= 0xF4:
            extra = 3
        else:
            raise Error("cbor: invalid UTF-8 text")
        if i + extra >= n and extra > 0:
            raise Error("cbor: invalid UTF-8 text")
        for k in range(extra):
            var y = Int(bytes[i + 1 + k])
            if y < 0x80 or y > 0xBF:
                raise Error("cbor: invalid UTF-8 text")
        i += extra + 1
    return String(unsafe_from_utf8=Span(bytes))


def _len(n: UInt64) raises -> Int:
    if n > UInt64(_MAX_ITEMS * 64):
        raise Error("cbor: length too large")
    return Int(n)


def _item(mut c: _Cur, depth: Int) raises -> AnyValue:
    if depth > _MAX_DEPTH:
        raise Error("cbor: nesting too deep")
    var ib = c.byte()
    var major = ib >> 5
    var ai = ib & 31
    if major == 0:
        var n = _arg(c, ai)
        if n > UInt64(9223372036854775807):
            raise Error("cbor: integer exceeds Int64")
        return AnyValue(Int(n))
    if major == 1:
        var n = _arg(c, ai)
        if n > UInt64(9223372036854775807):
            raise Error("cbor: integer below Int64.MIN")
        return AnyValue(-1 - Int(n))
    if major == 2:
        var out = List[UInt8]()
        if ai == 31:
            while True:
                var b = c.byte()
                if b == 0xFF:
                    break
                if (b >> 5) != 2 or (b & 31) == 31:
                    raise Error("cbor: bad chunk in indefinite bytes")
                out.extend(c.take(_len(_arg(c, b & 31))))
        else:
            out = c.take(_len(_arg(c, ai)))
        return AnyValue(out^)
    if major == 3:
        return AnyValue(_text(c, ai))
    if major == 4:
        var v = AnyValue.array()
        if ai == 31:
            var count = 0
            while not _is_break(c):
                v.append(_item(c, depth + 1))
                count += 1
                if count > _MAX_ITEMS:
                    raise Error("cbor: too many items")
            _ = c.byte()
        else:
            var n = _len(_arg(c, ai))
            if n > len(c.d) - c.pos:
                raise Error("cbor: array longer than the data")
            for _ in range(n):
                v.append(_item(c, depth + 1))
        return v^
    if major == 5:
        var v = AnyValue.map()
        if ai == 31:
            var count = 0
            while not _is_break(c):
                var kv = _item(c, depth + 1)
                if kv.kind != AnyValue.STR:
                    raise Error("cbor: map key is not text")
                v.put(kv.s, _item(c, depth + 1))
                count += 1
                if count > _MAX_ITEMS:
                    raise Error("cbor: too many items")
            _ = c.byte()
        else:
            var n = _len(_arg(c, ai))
            if n > len(c.d) - c.pos:
                raise Error("cbor: map longer than the data")
            for _ in range(n):
                var kv = _item(c, depth + 1)
                if kv.kind != AnyValue.STR:
                    raise Error("cbor: map key is not text")
                v.put(kv.s, _item(c, depth + 1))
        return v^
    if major == 6:
        _ = _arg(c, ai)  # tag number: ignored, the tagged item is the value
        return _item(c, depth + 1)
    # major 7
    if ai == 20:
        return AnyValue(False)
    if ai == 21:
        return AnyValue(True)
    if ai == 22 or ai == 23:
        return AnyValue.empty()
    if ai == 25:
        return AnyValue(_half(Int(c.uint(2))))
    if ai == 26:
        var bits = UInt32(c.uint(4))
        return AnyValue(Float64(bitcast[DType.float32](bits)))
    if ai == 27:
        return AnyValue(bitcast[DType.float64](c.uint(8)))
    raise Error("cbor: unsupported simple value / break")


def decode_cbor(data: List[UInt8]) raises -> AnyValue:
    """Decode one CBOR item covering all of `data`."""
    var c = _Cur(data.copy())
    var v = _item(c, 0)
    if c.pos != len(c.d):
        raise Error("cbor: trailing bytes after the item")
    return v^
