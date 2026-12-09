"""XXH3 (64 and 128 bit, seed 0, default secret) for the OTTL XXH3 / XXH128
converters; ported from the xxHash specification and checked against the real
collector (zeebo/xxh3) by the OTTL differential corpus."""

comptime _P32_1 = UInt64(2654435761)
comptime _P32_2 = UInt64(2246822519)
comptime _P32_3 = UInt64(3266489917)
comptime _P64_1 = UInt64(11400714785074694791)
comptime _P64_2 = UInt64(14029467366897019727)
comptime _P64_3 = UInt64(1609587929392839161)
comptime _P64_4 = UInt64(9650029242287828579)
comptime _P64_5 = UInt64(2870177450012600261)
comptime _SECRET_HEX = "b8fe6c3923a44bbe7c01812cf721ad1cded46de9839097db7240a4a4b7b3671fcb79e64eccc0e578825ad07dccff7221b8084674f743248ee03590e6813a264c3c2852bb91c300cb88d0658b1b532ea371644897a20df94e3819ef46a9deacd8a8fa763fe39c343ff9dcbbc7c70b4f1d8a51e04bcdb45931c89f7ec9d9787364eac5ac8334d3ebc3c581a0fffa1363eb170ddd51b7f0da49d316552629d4689e2b16be587d47a1fc8ff8b8d17ad031ce45cb3a8f95160428afd7fbcabb4b407e"


def _hexval(c: UInt8) -> Int:
    if c >= 97:
        return Int(c) - 87
    return Int(c) - 48


def _secret() -> List[UInt8]:
    var s = List[UInt8]()
    var h = String(_SECRET_HEX)
    var b = h.as_bytes()
    for i in range(192):
        s.append(UInt8(_hexval(b[2 * i]) * 16 + _hexval(b[2 * i + 1])))
    return s^


def _r64(b: Span[UInt8, _], o: Int) -> UInt64:
    var v = UInt64(0)
    for i in range(8):
        v = v | (UInt64(b[o + i]) << UInt64(8 * i))
    return v


def _r32(b: Span[UInt8, _], o: Int) -> UInt64:
    var v = UInt64(0)
    for i in range(4):
        v = v | (UInt64(b[o + i]) << UInt64(8 * i))
    return v


def _rotl(x: UInt64, r: Int) -> UInt64:
    return (x << UInt64(r)) | (x >> UInt64(64 - r))


def _swap64(x: UInt64) -> UInt64:
    var v = UInt64(0)
    for i in range(8):
        v = (v << 8) | ((x >> UInt64(8 * i)) & 0xFF)
    return v


def _swap32(x: UInt64) -> UInt64:
    var v = UInt64(0)
    for i in range(4):
        v = (v << 8) | ((x >> UInt64(8 * i)) & 0xFF)
    return v


def _mul128(a: UInt64, b: UInt64) -> Tuple[UInt64, UInt64]:
    """(low, high) of the 128-bit product."""
    var m = UInt64(0xFFFFFFFF)
    var a0 = a & m
    var a1 = a >> 32
    var b0 = b & m
    var b1 = b >> 32
    var p00 = a0 * b0
    var p01 = a0 * b1
    var p10 = a1 * b0
    var p11 = a1 * b1
    var mid = (p00 >> 32) + (p01 & m) + (p10 & m)
    var lo = (p00 & m) | (mid << 32)
    var hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32)
    return (lo, hi)


def _fold(a: UInt64, b: UInt64) -> UInt64:
    var p = _mul128(a, b)
    return p[0] ^ p[1]


def _aval(h0: UInt64) -> UInt64:
    var h = h0
    h = h ^ (h >> 37)
    h = h * UInt64(0x165667919E3779F9)
    return h ^ (h >> 32)


def _aval64(h0: UInt64) -> UInt64:
    var h = h0
    h = h ^ (h >> 33)
    h = h * _P64_2
    h = h ^ (h >> 29)
    h = h * _P64_3
    return h ^ (h >> 32)


def _mix16(d: Span[UInt8, _], o: Int, s: Span[UInt8, _], so: Int) -> UInt64:
    return _fold(_r64(d, o) ^ _r64(s, so), _r64(d, o + 8) ^ _r64(s, so + 8))


def _acc512(
    mut acc: List[UInt64], d: Span[UInt8, _], o: Int, s: Span[UInt8, _], so: Int
):
    for i in range(8):
        var dv = _r64(d, o + 8 * i)
        var dk = dv ^ _r64(s, so + 8 * i)
        acc[i ^ 1] = acc[i ^ 1] + dv
        acc[i] = acc[i] + (dk & 0xFFFFFFFF) * (dk >> 32)


def _long_acc(d: Span[UInt8, _], s: Span[UInt8, _]) -> List[UInt64]:
    var n = len(d)
    var acc = List[UInt64]()
    acc.append(_P32_3)
    acc.append(_P64_1)
    acc.append(_P64_2)
    acc.append(_P64_3)
    acc.append(_P64_4)
    acc.append(_P32_2)
    acc.append(_P64_5)
    acc.append(_P32_1)
    var nb = (n - 1) // 1024
    for blk in range(nb):
        for st in range(16):
            _acc512(acc, d, blk * 1024 + st * 64, s, st * 8)
        for i in range(8):
            var a = acc[i]
            a = a ^ (a >> 47)
            a = a ^ _r64(s, 192 - 64 + 8 * i)
            acc[i] = a * _P32_1
    var nst = ((n - 1) - 1024 * nb) // 64
    for st in range(nst):
        _acc512(acc, d, nb * 1024 + st * 64, s, st * 8)
    _acc512(acc, d, n - 64, s, 192 - 64 - 7)
    return acc^


def _merge(acc: List[UInt64], s: Span[UInt8, _], so: Int, start: UInt64) -> UInt64:
    var r = start
    for i in range(4):
        r = r + _fold(
            acc[2 * i] ^ _r64(s, so + 16 * i), acc[2 * i + 1] ^ _r64(s, so + 16 * i + 8)
        )
    return _aval(r)


def _rrmxmx(h0: UInt64, n: Int) -> UInt64:
    var h = h0
    h = h ^ (_rotl(h, 49) ^ _rotl(h, 24))
    h = h * UInt64(0x9FB21C651E98DF25)
    h = h ^ ((h >> 35) + UInt64(n))
    h = h * UInt64(0x9FB21C651E98DF25)
    return h ^ (h >> 28)


def xxh3_64(d: Span[UInt8, _]) -> UInt64:
    var sl = _secret()
    var s = Span(sl)
    var n = len(d)
    if n == 0:
        return _aval64(_r64(s, 56) ^ _r64(s, 64))
    if n <= 3:
        var c1 = UInt64(d[0])
        var c2 = UInt64(d[n >> 1])
        var c3 = UInt64(d[n - 1])
        var comb = (c1 << 16) | (c2 << 24) | c3 | (UInt64(n) << 8)
        return _aval64(comb ^ (_r32(s, 0) ^ _r32(s, 4)))
    if n <= 8:
        var in1 = _r32(d, 0)
        var in2 = _r32(d, n - 4)
        var bf = _r64(s, 8) ^ _r64(s, 16)
        return _rrmxmx((in2 + (in1 << 32)) ^ bf, n)
    if n <= 16:
        var bf1 = _r64(s, 24) ^ _r64(s, 32)
        var bf2 = _r64(s, 40) ^ _r64(s, 48)
        var lo = _r64(d, 0) ^ bf1
        var hi = _r64(d, n - 8) ^ bf2
        return _aval(UInt64(n) + _swap64(lo) + hi + _fold(lo, hi))
    if n <= 128:
        var acc = UInt64(n) * _P64_1
        if n > 32:
            if n > 64:
                if n > 96:
                    acc = acc + _mix16(d, 48, s, 96) + _mix16(d, n - 64, s, 112)
                acc = acc + _mix16(d, 32, s, 64) + _mix16(d, n - 48, s, 80)
            acc = acc + _mix16(d, 16, s, 32) + _mix16(d, n - 32, s, 48)
        acc = acc + _mix16(d, 0, s, 0) + _mix16(d, n - 16, s, 16)
        return _aval(acc)
    if n <= 240:
        var acc = UInt64(n) * _P64_1
        for i in range(8):
            acc = acc + _mix16(d, 16 * i, s, 16 * i)
        acc = _aval(acc)
        for i in range(8, n // 16):
            acc = acc + _mix16(d, 16 * i, s, 16 * (i - 8) + 3)
        acc = acc + _mix16(d, n - 16, s, 136 - 17)
        return _aval(acc)
    var acc = _long_acc(d, s)
    return _merge(acc, s, 11, UInt64(n) * _P64_1)


def _mix32(
    mut lo: UInt64,
    mut hi: UInt64,
    d: Span[UInt8, _],
    o1: Int,
    o2: Int,
    s: Span[UInt8, _],
    so: Int,
):
    lo = lo + _mix16(d, o1, s, so)
    lo = lo ^ (_r64(d, o2) + _r64(d, o2 + 8))
    hi = hi + _mix16(d, o2, s, so + 16)
    hi = hi ^ (_r64(d, o1) + _r64(d, o1 + 8))


def xxh3_128(d: Span[UInt8, _]) -> List[UInt64]:
    """[low, high]"""
    var sl = _secret()
    var s = Span(sl)
    var n = len(d)
    var lo = UInt64(0)
    var hi = UInt64(0)
    if n == 0:
        lo = _aval64(_r64(s, 64) ^ _r64(s, 72))
        hi = _aval64(_r64(s, 80) ^ _r64(s, 88))
    elif n <= 3:
        var c1 = UInt64(d[0])
        var c2 = UInt64(d[n >> 1])
        var c3 = UInt64(d[n - 1])
        var cl = (c1 << 16) | (c2 << 24) | c3 | (UInt64(n) << 8)
        var sw = _swap32(cl)
        var ch = ((sw << 13) | (sw >> 19)) & 0xFFFFFFFF
        lo = _aval64(cl ^ (_r32(s, 0) ^ _r32(s, 4)))
        hi = _aval64(ch ^ (_r32(s, 8) ^ _r32(s, 12)))
    elif n <= 8:
        var il = _r32(d, 0)
        var ih = _r32(d, n - 4)
        var i64 = il + (ih << 32)
        var bf = _r64(s, 16) ^ _r64(s, 24)
        var keyed = i64 ^ bf
        var m = _mul128(keyed, _P64_1 + (UInt64(n) << 2))
        var ml = m[0]
        var mh = m[1]
        mh = mh + (ml << 1)
        ml = ml ^ (mh >> 3)
        ml = ml ^ (ml >> 35)
        ml = ml * UInt64(0x9FB21C651E98DF25)
        ml = ml ^ (ml >> 28)
        lo = ml
        hi = _aval(mh)
    elif n <= 16:
        var bfl = _r64(s, 32) ^ _r64(s, 40)
        var bfh = _r64(s, 48) ^ _r64(s, 56)
        var il = _r64(d, 0)
        var ih = _r64(d, n - 8)
        var m = _mul128(il ^ ih ^ bfl, _P64_1)
        var ml = m[0] + (UInt64(n - 1) << 54)
        var mh = m[1]
        ih = ih ^ bfh
        mh = mh + ih + (ih & 0xFFFFFFFF) * (_P32_2 - 1)
        ml = ml ^ _swap64(mh)
        var h = _mul128(ml, _P64_2)
        lo = _aval(h[0])
        hi = _aval(h[1] + mh * _P64_2)
    elif n <= 128:
        var al = UInt64(n) * _P64_1
        var ah = UInt64(0)
        if n > 32:
            if n > 64:
                if n > 96:
                    _mix32(al, ah, d, 48, n - 64, s, 96)
                _mix32(al, ah, d, 32, n - 48, s, 64)
            _mix32(al, ah, d, 16, n - 32, s, 32)
        _mix32(al, ah, d, 0, n - 16, s, 0)
        lo = _aval(al + ah)
        hi = UInt64(0) - _aval(al * _P64_1 + ah * _P64_4 + UInt64(n) * _P64_2)
    elif n <= 240:
        var al = UInt64(n) * _P64_1
        var ah = UInt64(0)
        for i in range(4):
            _mix32(al, ah, d, 32 * i, 32 * i + 16, s, 32 * i)
        al = _aval(al)
        ah = _aval(ah)
        for i in range(4, n // 32):
            _mix32(al, ah, d, 32 * i, 32 * i + 16, s, 3 + 32 * (i - 4))
        _mix32(al, ah, d, n - 16, n - 32, s, 136 - 17 - 16)
        lo = _aval(al + ah)
        hi = UInt64(0) - _aval(al * _P64_1 + ah * _P64_4 + UInt64(n) * _P64_2)
    else:
        var acc = _long_acc(d, s)
        lo = _merge(acc, s, 11, UInt64(n) * _P64_1)
        hi = _merge(acc, s, 192 - 64 - 11, ~(UInt64(n) * _P64_2))
    var out = List[UInt64]()
    out.append(lo)
    out.append(hi)
    return out^
