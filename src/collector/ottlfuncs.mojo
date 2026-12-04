"""Pure helpers for OTTL converters (COL-13xx): hashes, base64, Go durations,
civil time, case conversion, key=value splitting. No dependency on the OTTL
evaluator, so each can be tested alone."""

from mojo_otel.collector.util import from_bytes, hex_of, sub


# ---------------------------------------------------------------------------
# hashes (all return the raw digest)

comptime _M32 = UInt64(0xFFFFFFFF)


def _rotl32(x: UInt64, n: Int) -> UInt64:
    return ((x << UInt64(n)) | (x >> UInt64(32 - n))) & _M32


def _pad(data: Span[UInt8, _], big_endian: Bool) -> List[UInt8]:
    var msg = List[UInt8]()
    for c in data:
        msg.append(c)
    var bitlen = UInt64(len(data)) * 8
    msg.append(0x80)
    while len(msg) % 64 != 56:
        msg.append(0)
    for i in range(8):
        if big_endian:
            msg.append(UInt8((bitlen >> UInt64(56 - 8 * i)) & 0xFF))
        else:
            msg.append(UInt8((bitlen >> UInt64(8 * i)) & 0xFF))
    return msg^


def sha1(data: Span[UInt8, _]) -> List[UInt8]:
    var h0 = UInt64(0x67452301)
    var h1 = UInt64(0xEFCDAB89)
    var h2 = UInt64(0x98BADCFE)
    var h3 = UInt64(0x10325476)
    var h4 = UInt64(0xC3D2E1F0)
    var msg = _pad(data, True)
    var w = List[UInt64](length=80, fill=0)
    for blk in range(len(msg) // 64):
        for t in range(16):
            var o = blk * 64 + t * 4
            w[t] = (UInt64(msg[o]) << 24) | (UInt64(msg[o + 1]) << 16) | (UInt64(msg[o + 2]) << 8) | UInt64(msg[o + 3])
        for t in range(16, 80):
            w[t] = _rotl32(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1)
        var a = h0
        var b = h1
        var c = h2
        var d = h3
        var e = h4
        for t in range(80):
            var f = UInt64(0)
            var k = UInt64(0)
            if t < 20:
                f = (b & c) | ((~b & _M32) & d)
                k = 0x5A827999
            elif t < 40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            elif t < 60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            else:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            var tmp = (_rotl32(a, 5) + f + e + k + w[t]) & _M32
            e = d
            d = c
            c = _rotl32(b, 30)
            b = a
            a = tmp
        h0 = (h0 + a) & _M32
        h1 = (h1 + b) & _M32
        h2 = (h2 + c) & _M32
        h3 = (h3 + d) & _M32
        h4 = (h4 + e) & _M32
    var out = List[UInt8]()
    var hs = List[UInt64]()
    hs.append(h0)
    hs.append(h1)
    hs.append(h2)
    hs.append(h3)
    hs.append(h4)
    for i in range(5):
        for k in range(4):
            out.append(UInt8((hs[i] >> UInt64(24 - 8 * k)) & 0xFF))
    return out^


def md5(data: Span[UInt8, _]) -> List[UInt8]:
    var s = List[Int]()
    var shifts = List[Int]()
    shifts.append(7)
    shifts.append(12)
    shifts.append(17)
    shifts.append(22)
    shifts.append(5)
    shifts.append(9)
    shifts.append(14)
    shifts.append(20)
    shifts.append(4)
    shifts.append(11)
    shifts.append(16)
    shifts.append(23)
    shifts.append(6)
    shifts.append(10)
    shifts.append(15)
    shifts.append(21)
    # K[i] = floor(2^32 * abs(sin(i + 1))) computed once from the standard table
    var kt = List[UInt64]()
    kt.append(0xD76AA478)
    kt.append(0xE8C7B756)
    kt.append(0x242070DB)
    kt.append(0xC1BDCEEE)
    kt.append(0xF57C0FAF)
    kt.append(0x4787C62A)
    kt.append(0xA8304613)
    kt.append(0xFD469501)
    kt.append(0x698098D8)
    kt.append(0x8B44F7AF)
    kt.append(0xFFFF5BB1)
    kt.append(0x895CD7BE)
    kt.append(0x6B901122)
    kt.append(0xFD987193)
    kt.append(0xA679438E)
    kt.append(0x49B40821)
    kt.append(0xF61E2562)
    kt.append(0xC040B340)
    kt.append(0x265E5A51)
    kt.append(0xE9B6C7AA)
    kt.append(0xD62F105D)
    kt.append(0x02441453)
    kt.append(0xD8A1E681)
    kt.append(0xE7D3FBC8)
    kt.append(0x21E1CDE6)
    kt.append(0xC33707D6)
    kt.append(0xF4D50D87)
    kt.append(0x455A14ED)
    kt.append(0xA9E3E905)
    kt.append(0xFCEFA3F8)
    kt.append(0x676F02D9)
    kt.append(0x8D2A4C8A)
    kt.append(0xFFFA3942)
    kt.append(0x8771F681)
    kt.append(0x6D9D6122)
    kt.append(0xFDE5380C)
    kt.append(0xA4BEEA44)
    kt.append(0x4BDECFA9)
    kt.append(0xF6BB4B60)
    kt.append(0xBEBFBC70)
    kt.append(0x289B7EC6)
    kt.append(0xEAA127FA)
    kt.append(0xD4EF3085)
    kt.append(0x04881D05)
    kt.append(0xD9D4D039)
    kt.append(0xE6DB99E5)
    kt.append(0x1FA27CF8)
    kt.append(0xC4AC5665)
    kt.append(0xF4292244)
    kt.append(0x432AFF97)
    kt.append(0xAB9423A7)
    kt.append(0xFC93A039)
    kt.append(0x655B59C3)
    kt.append(0x8F0CCC92)
    kt.append(0xFFEFF47D)
    kt.append(0x85845DD1)
    kt.append(0x6FA87E4F)
    kt.append(0xFE2CE6E0)
    kt.append(0xA3014314)
    kt.append(0x4E0811A1)
    kt.append(0xF7537E82)
    kt.append(0xBD3AF235)
    kt.append(0x2AD7D2BB)
    kt.append(0xEB86D391)
    var a0 = UInt64(0x67452301)
    var b0 = UInt64(0xEFCDAB89)
    var c0 = UInt64(0x98BADCFE)
    var d0 = UInt64(0x10325476)
    var msg = _pad(data, False)
    for blk in range(len(msg) // 64):
        var m = List[UInt64](length=16, fill=0)
        for t in range(16):
            var o = blk * 64 + t * 4
            m[t] = UInt64(msg[o]) | (UInt64(msg[o + 1]) << 8) | (UInt64(msg[o + 2]) << 16) | (UInt64(msg[o + 3]) << 24)
        var a = a0
        var b = b0
        var c = c0
        var d = d0
        for i in range(64):
            var f = UInt64(0)
            var g = 0
            if i < 16:
                f = (b & c) | ((~b & _M32) & d)
                g = i
            elif i < 32:
                f = (d & b) | ((~d & _M32) & c)
                g = (5 * i + 1) % 16
            elif i < 48:
                f = b ^ c ^ d
                g = (3 * i + 5) % 16
            else:
                f = c ^ (b | (~d & _M32))
                g = (7 * i) % 16
            f = (f + a + kt[i] + m[g]) & _M32
            a = d
            d = c
            c = b
            b = (b + _rotl32(f, shifts[(i // 16) * 4 + (i % 4)])) & _M32
        a0 = (a0 + a) & _M32
        b0 = (b0 + b) & _M32
        c0 = (c0 + c) & _M32
        d0 = (d0 + d) & _M32
    var out = List[UInt8]()
    var hs = List[UInt64]()
    hs.append(a0)
    hs.append(b0)
    hs.append(c0)
    hs.append(d0)
    for i in range(4):
        for k in range(4):
            out.append(UInt8((hs[i] >> UInt64(8 * k)) & 0xFF))
    return out^


def fnv64a(data: Span[UInt8, _]) -> Int:
    """FNV-1a 64 as a signed int (Go: int64(hash.Sum64()))."""
    var h = UInt64(0xCBF29CE484222325)
    for c in data:
        h = (h ^ UInt64(c)) * UInt64(0x100000001B3)
    return Int(Int64(h))


# ---------------------------------------------------------------------------
# base64

comptime _B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
comptime _B64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


def base64_encode(data: Span[UInt8, _], url: Bool, pad: Bool) -> String:
    var alpha = _B64URL.as_bytes() if url else _B64.as_bytes()
    var out = List[UInt8]()
    var i = 0
    var n = len(data)
    while i < n:
        var b0 = Int(data[i])
        var b1 = Int(data[i + 1]) if i + 1 < n else 0
        var b2 = Int(data[i + 2]) if i + 2 < n else 0
        out.append(alpha[b0 >> 2])
        out.append(alpha[((b0 & 3) << 4) | (b1 >> 4)])
        if i + 1 < n:
            out.append(alpha[((b1 & 15) << 2) | (b2 >> 6)])
        elif pad:
            out.append(61)
        if i + 2 < n:
            out.append(alpha[b2 & 63])
        elif pad:
            out.append(61)
        i += 3
    return from_bytes(out)


def base64_decode(s: String, url: Bool, pad: Bool) raises -> List[UInt8]:
    var bits = 0
    var nb = 0
    var out = List[UInt8]()
    var b = s.as_bytes()
    var n = len(b)
    var end = n
    var npad = 0
    while end > 0 and b[end - 1] == 61:
        end -= 1
        npad += 1
    if pad:
        if (end + npad) % 4 != 0 or npad > 2:
            raise Error("illegal base64 data")
    elif npad > 0:
        raise Error("illegal base64 data")
    if end % 4 == 1:
        raise Error("illegal base64 data")
    for i in range(end):
        var c = Int(b[i])
        var v = -1
        if c >= 65 and c <= 90:
            v = c - 65
        elif c >= 97 and c <= 122:
            v = c - 71
        elif c >= 48 and c <= 57:
            v = c + 4
        elif c == (45 if url else 43):
            v = 62
        elif c == (95 if url else 47):
            v = 63
        if v < 0:
            raise Error("illegal base64 data at input byte " + String(i))
        bits = (bits << 6) | v
        nb += 6
        if nb >= 8:
            nb -= 8
            out.append(UInt8((bits >> nb) & 0xFF))
            bits = bits & ((1 << nb) - 1)
    return out^


# ---------------------------------------------------------------------------
# Go durations and civil time

def parse_go_duration(s: String) raises -> Int:
    """time.ParseDuration: e.g. "1h30m", "-1.5s", "300ms". Returns nanoseconds."""
    var b = s.as_bytes()
    var n = len(b)
    var i = 0
    var neg = False
    if n > 0 and (b[0] == 45 or b[0] == 43):
        neg = b[0] == 45
        i = 1
    if i >= n:
        raise Error("invalid duration \"" + s + "\"")
    if n - i == 1 and b[i] == 48:
        return 0
    var total = Float64(0)
    var itotal = 0
    var exact = True
    while i < n:
        var ip = 0
        var fp = Float64(0)
        var scale = Float64(1)
        var digits = 0
        while i < n and b[i] >= 48 and b[i] <= 57:
            ip = ip * 10 + Int(b[i] - 48)
            i += 1
            digits += 1
        if i < n and b[i] == 46:
            i += 1
            while i < n and b[i] >= 48 and b[i] <= 57:
                scale = scale / 10.0
                fp += Float64(Int(b[i] - 48)) * scale
                i += 1
                digits += 1
        if digits == 0:
            raise Error("invalid duration \"" + s + "\"")
        var u = i
        while i < n and not (b[i] >= 48 and b[i] <= 57) and b[i] != 46:
            i += 1
        var unit = sub(s, u, i)
        var mult = 0
        if unit == "ns":
            mult = 1
        elif unit == "us" or unit == "µs" or unit == "μs":
            mult = 1000
        elif unit == "ms":
            mult = 1000000
        elif unit == "s":
            mult = 1000000000
        elif unit == "m":
            mult = 60000000000
        elif unit == "h":
            mult = 3600000000000
        else:
            raise Error("invalid duration \"" + s + "\": unknown unit \"" + unit + "\"")
        itotal += ip * mult
        total += fp * Float64(mult)
    var r = itotal + Int(total)
    return -r if neg else r


def days_from_civil(y0: Int, m: Int, d: Int) -> Int:
    var y = y0 - (1 if m <= 2 else 0)
    var era = (y if y >= 0 else y - 399) // 400
    var yoe = y - era * 400
    var mp = (m + 9) % 12
    var doy = (153 * mp + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def civil_from_days(z0: Int) -> List[Int]:
    """[year, month, day] for days since 1970-01-01."""
    var z = z0 + 719468
    var era = (z if z >= 0 else z - 146096) // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var d = doy - (153 * mp + 2) // 5 + 1
    var m = mp + 3 if mp < 10 else mp - 9
    var out = List[Int]()
    out.append(y + (1 if m <= 2 else 0))
    out.append(m)
    out.append(d)
    return out^


def _floordiv(a: Int, b: Int) -> Int:
    var q = a // b
    return q


def time_part(ns: Int, part: String) -> Int:
    var secs = _floordiv(ns, 1000000000)
    var nanos = ns - secs * 1000000000
    var days = _floordiv(secs, 86400)
    var sod = secs - days * 86400
    var c = civil_from_days(days)
    if part == "year":
        return c[0]
    if part == "month":
        return c[1]
    if part == "day":
        return c[2]
    if part == "hour":
        return sod // 3600
    if part == "minute":
        return (sod % 3600) // 60
    if part == "second":
        return sod % 60
    if part == "nanosecond":
        return nanos
    # weekday: 0 = Sunday (1970-01-01 was a Thursday)
    return (days + 4) % 7 if (days + 4) >= 0 else ((days + 4) % 7 + 7) % 7


# ---------------------------------------------------------------------------
# case conversion

def _is_alnum(c: UInt8) -> Bool:
    return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)


def split_words(s: String) -> List[String]:
    """Word split used by ToSnakeCase / ToCamelCase: runs of letters and digits,
    split before an upper-case letter that follows a lower-case letter or digit."""
    var b = s.as_bytes()
    var out = List[String]()
    var cur = List[UInt8]()
    for i in range(len(b)):
        var c = b[i]
        if not _is_alnum(c) and c < 128:
            if len(cur) > 0:
                out.append(from_bytes(cur))
                cur = List[UInt8]()
            continue
        if c >= 65 and c <= 90 and len(cur) > 0:
            var p = cur[len(cur) - 1]
            var nxt_lower = i + 1 < len(b) and b[i + 1] >= 97 and b[i + 1] <= 122
            if (p >= 97 and p <= 122) or (p >= 48 and p <= 57) or (p >= 65 and p <= 90 and nxt_lower):
                out.append(from_bytes(cur))
                cur = List[UInt8]()
        cur.append(c)
    if len(cur) > 0:
        out.append(from_bytes(cur))
    return out^


# ---------------------------------------------------------------------------
# splitting

def split_quoted(s: String, delim: String) raises -> List[String]:
    """parseutils.SplitString: split on `delim` outside quotes; quotes are
    dropped, empty fields skipped."""
    var out = List[String]()
    var b = s.as_bytes()
    var d = delim.as_bytes()
    var n = len(b)
    var m = len(d)
    var cur = List[UInt8]()
    var quote = UInt8(0)
    var escaped = False
    var i = 0
    while i < n:
        if quote == 0 and i + m <= n:
            var ok = True
            for k in range(m):
                if b[i + k] != d[k]:
                    ok = False
                    break
            if ok:
                if len(cur) > 0:
                    out.append(from_bytes(cur))
                    cur = List[UInt8]()
                i += m
                continue
        if not escaped:
            if quote == 0 and (b[i] == 34 or b[i] == 39):
                quote = b[i]
                i += 1
                continue
            if b[i] == quote:
                quote = 0
                i += 1
                continue
            escaped = b[i] == 92
        else:
            escaped = False
        cur.append(b[i])
        i += 1
    if quote != 0:
        raise Error("never reached the end of a quoted value")
    if len(cur) > 0:
        out.append(from_bytes(cur))
    return out^
