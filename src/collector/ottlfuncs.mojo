"""Pure helpers for OTTL converters (COL-13xx): hashes, base64, Go durations,
civil time, case conversion, key=value splitting. No dependency on the OTTL
evaluator, so each can be tested alone."""

from mojo_otel.collector.util import from_bytes, hex_of, lower, split_on, sub
from mojo_otel.sdk.logger import now_unix_nano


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
            w[t] = (
                (UInt64(msg[o]) << 24)
                | (UInt64(msg[o + 1]) << 16)
                | (UInt64(msg[o + 2]) << 8)
                | UInt64(msg[o + 3])
            )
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
            m[t] = (
                UInt64(msg[o])
                | (UInt64(msg[o + 1]) << 8)
                | (UInt64(msg[o + 2]) << 16)
                | (UInt64(msg[o + 3]) << 24)
            )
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
        raise Error('invalid duration "' + s + '"')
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
            raise Error('invalid duration "' + s + '"')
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
            raise Error('invalid duration "' + s + '": unknown unit "' + unit + '"')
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
            if (
                (p >= 97 and p <= 122)
                or (p >= 48 and p <= 57)
                or (p >= 65 and p <= 90 and nxt_lower)
            ):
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


# ---------------------------------------------------------------------------
# strptime / strftime (the ctime-like layouts of OTTL Time and FormatTime)


def _month_names() -> List[String]:
    return split_on(
        "January,February,March,April,May,June,July,August,September,October,November,December",
        44,
    )


def _day_names() -> List[String]:
    return split_on("Sunday,Monday,Tuesday,Wednesday,Thursday,Friday,Saturday", 44)


def _pad_int(v: Int, width: Int, fill: String) -> String:
    var s = String(v)
    while s.byte_length() < width:
        s = fill + String(s)
    return s^


def _days_in_month(y: Int, m: Int) -> Int:
    if m == 2:
        return 29 if (y % 4 == 0 and (y % 100 != 0 or y % 400 == 0)) else 28
    if m == 4 or m == 6 or m == 9 or m == 11:
        return 30
    return 31


def _tz_abbrev_offset(name: String) -> Int:
    """Seconds east of UTC for a few abbreviations; unknown names are UTC, as Go does for zones it cannot place.
    """
    if name == "EST":
        return -18000
    if name == "EDT":
        return -14400
    if name == "CST":
        return -21600
    if name == "CDT":
        return -18000
    if name == "MST":
        return -25200
    if name == "MDT":
        return -21600
    if name == "PST":
        return -28800
    if name == "PDT":
        return -25200
    if name == "HST":
        return -36000
    return 0


def strftime(ns: Int, fmt: String) raises -> String:
    var secs = ns // 1000000000
    var nanos = ns - secs * 1000000000
    var days = secs // 86400
    var sod = secs - days * 86400
    var c = civil_from_days(days)
    var y = c[0]
    var mo = c[1]
    var d = c[2]
    var hh = sod // 3600
    var mi = (sod % 3600) // 60
    var ss = sod % 60
    var wd = time_part(ns, "weekday")
    var months = _month_names()
    var dnames = _day_names()
    var b = fmt.as_bytes()
    var out = String("")
    var i = 0
    while i < len(b):
        if b[i] != 37:
            var j = i
            while j < len(b) and b[j] != 37:
                j += 1
            out += sub(fmt, i, j)
            i = j
            continue
        i += 1
        if i >= len(b):
            raise Error("FormatTime: trailing %")
        var ch = String(chr(Int(b[i])))
        i += 1
        if ch == "Y":
            out += _pad_int(y, 4, "0")
        elif ch == "y":
            out += _pad_int(y % 100, 2, "0")
        elif ch == "m":
            out += _pad_int(mo, 2, "0")
        elif ch == "o":
            out += "_" + String(mo)
        elif ch == "q":
            out += String(mo)
        elif ch == "b" or ch == "h":
            out += sub(months[mo - 1], 0, 3)
        elif ch == "B":
            out += months[mo - 1]
        elif ch == "d":
            out += _pad_int(d, 2, "0")
        elif ch == "e":
            out += _pad_int(d, 2, " ")
        elif ch == "g":
            out += String(d)
        elif ch == "a":
            out += sub(dnames[wd], 0, 3)
        elif ch == "A":
            out += dnames[wd]
        elif ch == "H":
            out += _pad_int(hh, 2, "0")
        elif ch == "I":
            out += _pad_int(hh % 12 if hh % 12 != 0 else 12, 2, "0")
        elif ch == "l":
            out += String(hh % 12 if hh % 12 != 0 else 12)
        elif ch == "p":
            out += "AM" if hh < 12 else "PM"
        elif ch == "P":
            out += "am" if hh < 12 else "pm"
        elif ch == "M":
            out += _pad_int(mi, 2, "0")
        elif ch == "S":
            out += _pad_int(ss, 2, "0")
        elif ch == "L":
            out += "999"  # the real FormatTime prints nines here whatever the value
        elif ch == "f":
            out += "999999"
        elif ch == "s":
            out += "999999999"
        elif ch == "z":
            out += "Z"
        elif ch == "Z":
            out += "UTC"
        elif ch == "i":
            out += "+00"
        elif ch == "j":
            out += "+00:00"
        elif ch == "k":
            out += "+00:00:00"
        elif ch == "w":
            out += "+000000"
        elif ch == "D" or ch == "x":
            out += (
                _pad_int(mo, 2, "0")
                + "/"
                + _pad_int(d, 2, "0")
                + "/"
                + _pad_int(y, 4, "0")
            )
        elif ch == "F":
            out += (
                _pad_int(y, 4, "0")
                + "-"
                + _pad_int(mo, 2, "0")
                + "-"
                + _pad_int(d, 2, "0")
            )
        elif ch == "T" or ch == "X":
            out += (
                _pad_int(hh, 2, "0")
                + ":"
                + _pad_int(mi, 2, "0")
                + ":"
                + _pad_int(ss, 2, "0")
            )
        elif ch == "r":
            out += (
                _pad_int(hh % 12 if hh % 12 != 0 else 12, 2, "0")
                + ":"
                + _pad_int(mi, 2, "0")
                + ":"
                + _pad_int(ss, 2, "0")
                + (" am" if hh < 12 else " pm")
            )
        elif ch == "R":
            out += _pad_int(hh, 2, "0") + ":" + _pad_int(mi, 2, "0")
        elif ch == "n":
            out += "\n"
        elif ch == "t":
            out += "\t"
        elif ch == "%":
            out += "%"
        elif ch == "c":
            out += (
                sub(dnames[wd], 0, 3)
                + " "
                + sub(months[mo - 1], 0, 3)
                + " "
                + _pad_int(d, 2, "0")
                + " "
                + _pad_int(hh, 2, "0")
                + ":"
                + _pad_int(mi, 2, "0")
                + ":"
                + _pad_int(ss, 2, "0")
                + " "
                + _pad_int(y, 4, "0")
            )
        else:
            raise Error("FormatTime: unsupported directive %" + ch)
    return out^


def _read_num(
    b: Span[UInt8, _], mut p: Int, minw: Int, maxw: Int, what: String
) raises -> Int:
    var v = 0
    var n = 0
    while p < len(b) and n < maxw and b[p] >= 48 and b[p] <= 57:
        v = v * 10 + Int(b[p] - 48)
        p += 1
        n += 1
    if n < minw:
        raise Error("Time: expected " + what)
    return v


def _read_name(
    text: String, mut p: Int, names: List[String], abbrev: Bool
) raises -> Int:
    for k in range(len(names)):
        var nm = sub(names[k], 0, 3) if abbrev else names[k]
        var n = nm.byte_length()
        if p + n <= text.byte_length() and lower(sub(text, p, p + n)) == lower(nm):
            p += n
            return k
    raise Error("Time: expected a name")


def strptime(text: String, fmt: String) raises -> Int:
    """Parse `text` with an OTTL ctime-like layout; returns Unix nanoseconds. Time zone names other than
    a few common abbreviations are treated as UTC; a `location` is not supported."""
    var tb = text.as_bytes()
    var fb = fmt.as_bytes()
    var p = 0
    var y = 1970
    var mo = 1
    var d = 1
    var hh = 0
    var mi = 0
    var ss = 0
    var nanos = 0
    var pm = -1
    var h12 = False
    var off = 0
    var have_off = False
    var have_y = False
    var have_mo = False
    var have_d = False
    var months = _month_names()
    var dnames = _day_names()
    var i = 0
    while i < len(fb):
        if fb[i] != 37:
            if p >= len(tb) or tb[p] != fb[i]:
                raise Error("Time: the value does not match the format")
            p += 1
            i += 1
            continue
        i += 1
        if i >= len(fb):
            raise Error("Time: trailing %")
        var ch = String(chr(Int(fb[i])))
        i += 1
        if ch == "Y":
            y = _read_num(tb, p, 4, 4, "year")
            have_y = True
        elif ch == "y":
            var yy = _read_num(tb, p, 2, 2, "year")
            y = 1900 + yy if yy >= 69 else 2000 + yy
            have_y = True
        elif ch == "m":
            mo = _read_num(tb, p, 2, 2, "month")
            have_mo = True
        elif ch == "o":
            while p < len(tb) and tb[p] == 32:
                p += 1
            mo = _read_num(tb, p, 1, 2, "month")
            have_mo = True
        elif ch == "q":
            mo = _read_num(tb, p, 1, 2, "month")
            have_mo = True
        elif ch == "b" or ch == "h":
            mo = _read_name(text, p, months, True) + 1
            have_mo = True
        elif ch == "B":
            mo = _read_name(text, p, months, False) + 1
            have_mo = True
        elif ch == "d":
            d = _read_num(tb, p, 2, 2, "day")
            have_d = True
        elif ch == "e":
            while p < len(tb) and tb[p] == 32:
                p += 1
            d = _read_num(tb, p, 1, 2, "day")
            have_d = True
        elif ch == "g":
            d = _read_num(tb, p, 1, 2, "day")
            have_d = True
        elif ch == "a":
            _ = _read_name(text, p, dnames, True)
        elif ch == "A":
            _ = _read_name(text, p, dnames, False)
        elif ch == "H":
            hh = _read_num(tb, p, 2, 2, "hour")
        elif ch == "I":
            hh = _read_num(tb, p, 2, 2, "hour")
            h12 = True
        elif ch == "l":
            while p < len(tb) and tb[p] == 32:
                p += 1
            hh = _read_num(tb, p, 1, 2, "hour")
            h12 = True
        elif ch == "p" or ch == "P":
            if p + 2 > len(tb):
                raise Error("Time: expected AM or PM")
            var ap = lower(sub(text, p, p + 2))
            if ap == "am":
                pm = 0
            elif ap == "pm":
                pm = 1
            else:
                raise Error("Time: expected AM or PM")
            p += 2
        elif ch == "M":
            mi = _read_num(tb, p, 2, 2, "minute")
        elif ch == "S":
            ss = _read_num(tb, p, 2, 2, "second")
        elif ch == "L":
            nanos = _read_num(tb, p, 3, 3, "millisecond") * 1000000
        elif ch == "f":
            nanos = _read_num(tb, p, 6, 6, "microsecond") * 1000
        elif ch == "s":
            nanos = _read_num(tb, p, 9, 9, "nanosecond")
        elif ch == "z" or ch == "i" or ch == "j" or ch == "k" or ch == "w":
            if p < len(tb) and tb[p] == 90:
                p += 1
            else:
                if p >= len(tb) or (tb[p] != 43 and tb[p] != 45):
                    raise Error("Time: expected a UTC offset")
                var sg = -1 if tb[p] == 45 else 1
                p += 1
                var oh = _read_num(tb, p, 2, 2, "offset hours")
                if p < len(tb) and tb[p] == 58:
                    p += 1
                var om = 0
                if p < len(tb) and tb[p] >= 48 and tb[p] <= 57:
                    om = _read_num(tb, p, 2, 2, "offset minutes")
                off = sg * (oh * 3600 + om * 60)
            have_off = True
        elif ch == "Z":
            var st = p
            while p < len(tb) and (
                (tb[p] >= 65 and tb[p] <= 90) or (tb[p] >= 97 and tb[p] <= 122)
            ):
                p += 1
            if p > st and not have_off:
                off = _tz_abbrev_offset(sub(text, st, p))
        elif ch == "D" or ch == "x":
            mo = _read_num(tb, p, 2, 2, "month")
            p += 1
            d = _read_num(tb, p, 2, 2, "day")
            p += 1
            var yy2 = _read_num(tb, p, 2, 2, "year")
            y = 1900 + yy2 if yy2 >= 69 else 2000 + yy2
            have_y = True
            have_mo = True
            have_d = True
        elif ch == "F":
            y = _read_num(tb, p, 4, 4, "year")
            p += 1
            mo = _read_num(tb, p, 2, 2, "month")
            p += 1
            d = _read_num(tb, p, 2, 2, "day")
            have_y = True
            have_mo = True
            have_d = True
        elif ch == "T" or ch == "X":
            hh = _read_num(tb, p, 2, 2, "hour")
            p += 1
            mi = _read_num(tb, p, 2, 2, "minute")
            p += 1
            ss = _read_num(tb, p, 2, 2, "second")
        elif ch == "R":
            hh = _read_num(tb, p, 2, 2, "hour")
            p += 1
            mi = _read_num(tb, p, 2, 2, "minute")
        elif ch == "n" or ch == "t":
            p += 1
        elif ch == "%":
            if p >= len(tb) or tb[p] != 37:
                raise Error("Time: expected %")
            p += 1
        else:
            raise Error("Time: unsupported directive %" + ch)
    if p != len(tb):
        raise Error("Time: extra text after the layout")
    if not have_mo or not have_d:
        raise Error("Time: the layout has no month and day")
    if not have_y:
        y = time_part(Int(now_unix_nano()), "year")
    if h12:
        if hh < 1 or hh > 12:
            raise Error("Time: hour out of range")
        hh = hh % 12 + (12 if pm == 1 else 0)
    if (
        mo < 1
        or mo > 12
        or d < 1
        or d > _days_in_month(y, mo)
        or hh > 24
        or mi > 59
        or ss > 59
    ):
        raise Error("Time: value out of range")
    var secs = days_from_civil(y, mo, d) * 86400 + hh * 3600 + mi * 60 + ss - off
    return secs * 1000000000 + nanos


def truncate_time(ns: Int, dur: Int) raises -> Int:
    """time.Truncate: round down to a multiple of `dur` counted from the zero time (year 1).
    """
    if dur <= 0:
        return ns
    var secs = ns // 1000000000
    var nanos = ns - secs * 1000000000
    var zs = secs + 62135596800
    if dur >= 3000000000 and dur % 1000000000 != 0:
        raise Error("TruncateTime: unsupported duration")
    if dur % 1000000000 == 0:
        var ds = dur // 1000000000
        return (secs - zs % ds) * 1000000000
    var r = (((zs % dur) * (1000000000 % dur)) % dur + nanos % dur) % dur
    return ns - r


def check_layout(fmt: String) raises:
    """Parse-time check of a literal layout: only the documented directives, at most one fractional-second one.
    """
    var b = fmt.as_bytes()
    var frac = 0
    var i = 0
    while i < len(b):
        if b[i] == 37:
            i += 1
            if i >= len(b):
                raise Error("layout ends with %")
            var c = Int(b[i])
            var ok = False
            for k in "YymoqbhBdegaAHIlpPMSLfszZijkwDxFTXrRntc%".as_bytes():
                if Int(k) == c:
                    ok = True
            if not ok:
                raise Error("unsupported layout directive %" + String(chr(c)))
            if c == 76 or c == 102 or c == 115:
                frac += 1
        i += 1
    if frac > 1:
        raise Error("only one fractional second directive is allowed")


# ---------------------------------------------------------------------------
# IP addresses, UUIDs


def parse_ip(s: String) -> List[UInt8]:
    """net.ParseIP for dotted IPv4 (4 bytes) and colon IPv6 with `::` (16 bytes); empty when invalid.
    """
    var out = List[UInt8]()
    var b = s.as_bytes()
    if len(b) == 0:
        return out^
    var has_colon = False
    for c in b:
        if c == 58:
            has_colon = True
    if not has_colon:
        var parts = split_on(s, 46)
        if len(parts) != 4:
            return out^
        for i in range(4):
            var p = parts[i].as_bytes()
            if len(p) == 0 or len(p) > 3 or (len(p) > 1 and p[0] == 48):
                return List[UInt8]()
            var v = 0
            for c in p:
                if c < 48 or c > 57:
                    return List[UInt8]()
                v = v * 10 + Int(c - 48)
            if v > 255:
                return List[UInt8]()
            out.append(UInt8(v))
        return out^
    var dbl = -1
    var i = 0
    var groups = List[Int]()
    var n = len(b)
    var tail4 = List[UInt8]()
    var dot = -1
    for k in range(n):
        if b[k] == 46:
            dot = k
            break
    if dot >= 0:  # IPv6 with an embedded dotted IPv4 tail
        var lc = -1
        for k in range(n):
            if b[k] == 58:
                lc = k
        if lc < 0 or lc > dot:
            return List[UInt8]()
        tail4 = parse_ip(sub(s, lc + 1, n))
        if len(tail4) != 4:
            return List[UInt8]()
        n = lc + 1
        if lc > 0 and b[lc - 1] == 58:
            n = lc + 1  # keep the `::`
        else:
            n = lc  # drop the single `:` before the tail
    while i < n:
        if b[i] == 58 and i + 1 < n and b[i + 1] == 58:
            if dbl >= 0:
                return List[UInt8]()
            dbl = len(groups)
            i += 2
            if i >= n:
                break
            continue
        if b[i] == 58:
            if i == 0:
                return List[UInt8]()
            i += 1
        var v = 0
        var nd = 0
        while i < n and b[i] != 58:
            var c = Int(b[i])
            var d = -1
            if c >= 48 and c <= 57:
                d = c - 48
            elif c >= 97 and c <= 102:
                d = c - 87
            elif c >= 65 and c <= 70:
                d = c - 55
            if d < 0:
                return List[UInt8]()
            v = v * 16 + d
            nd += 1
            i += 1
        if nd == 0 or nd > 4:
            return List[UInt8]()
        groups.append(v)
    if len(tail4) == 4:
        groups.append((Int(tail4[0]) << 8) | Int(tail4[1]))
        groups.append((Int(tail4[2]) << 8) | Int(tail4[3]))
    if dbl < 0 and len(groups) != 8:
        return List[UInt8]()
    if dbl >= 0 and len(groups) > 7:
        return List[UInt8]()
    var full = List[Int]()
    for g in range(len(groups)):
        if g == dbl:
            for _ in range(8 - len(groups)):
                full.append(0)
        full.append(groups[g])
    if dbl == len(groups):
        for _ in range(8 - len(groups)):
            full.append(0)
    if len(full) != 8:
        return List[UInt8]()
    for g in full:
        out.append(UInt8(g >> 8))
        out.append(UInt8(g & 255))
    return out^


def cidr_contains(cidr: String, ip: List[UInt8]) raises -> Bool:
    var at = -1
    var b = cidr.as_bytes()
    for k in range(len(b)):
        if b[k] == 47:
            at = k
    if at < 0:
        raise Error("invalid CIDR address: " + cidr)
    var net = parse_ip(sub(cidr, 0, at))
    var pl = sub(cidr, at + 1, cidr.byte_length()).as_bytes()
    if len(net) == 0 or len(pl) == 0 or len(pl) > 3:
        raise Error("invalid CIDR address: " + cidr)
    var bits = 0
    for c in pl:
        if c < 48 or c > 57:
            raise Error("invalid CIDR address: " + cidr)
        bits = bits * 10 + Int(c - 48)
    if bits > len(net) * 8:
        raise Error("invalid CIDR address: " + cidr)
    if len(net) != len(ip):
        return False
    for k in range(len(net)):
        var take = bits - k * 8
        if take <= 0:
            break
        var mask = 255 if take >= 8 else (255 << (8 - take)) & 255
        if (Int(net[k]) & mask) != (Int(ip[k]) & mask):
            return False
    return True


def splitmix64(x: UInt64) -> UInt64:
    var z = x + UInt64(0x9E3779B97F4A7C15)
    z = (z ^ (z >> 30)) * UInt64(0xBF58476D1CE4E5B9)
    z = (z ^ (z >> 27)) * UInt64(0x94D049BB133111EB)
    return z ^ (z >> 31)


def format_uuid(hi: UInt64, lo: UInt64, version: Int) -> String:
    var raw = List[UInt8]()
    for k in range(8):
        raw.append(UInt8((hi >> UInt64(56 - 8 * k)) & 0xFF))
    for k in range(8):
        raw.append(UInt8((lo >> UInt64(56 - 8 * k)) & 0xFF))
    raw[6] = (raw[6] & 0x0F) | UInt8(version << 4)
    raw[8] = (raw[8] & 0x3F) | 0x80
    var h = hex_of(raw)
    return (
        sub(h, 0, 8)
        + "-"
        + sub(h, 8, 12)
        + "-"
        + sub(h, 12, 16)
        + "-"
        + sub(h, 16, 20)
        + "-"
        + sub(h, 20, 32)
    )


# ---------------------------------------------------------------------------
# CSV row (parseutils.ReadCSVRow)


def _csv_line(
    line: String, delim: UInt8, lazy: Bool, ignore_quotes: Bool
) raises -> List[String]:
    var out = List[String]()
    var b = line.as_bytes()
    var n = len(b)
    var i = 0
    while True:
        var cur = List[UInt8]()
        if not ignore_quotes and i < n and b[i] == 34:
            i += 1
            var closed = False
            while i < n:
                if b[i] == 34:
                    if i + 1 < n and b[i + 1] == 34:
                        cur.append(34)
                        i += 2
                        continue
                    if i + 1 >= n or b[i + 1] == delim:
                        closed = True
                        i += 1
                        break
                    if lazy:
                        cur.append(34)
                        i += 1
                        continue
                    raise Error('parse error: extraneous or missing " in quoted-field')
                cur.append(b[i])
                i += 1
            if not closed:
                if lazy:
                    out.append(from_bytes(cur))
                    return out^
                raise Error('parse error: extraneous or missing " in quoted-field')
        else:
            while i < n and b[i] != delim:
                if b[i] == 34 and not lazy and not ignore_quotes:
                    raise Error('parse error: bare " in non-quoted field')
                cur.append(b[i])
                i += 1
        out.append(from_bytes(cur))
        if i >= n:
            return out^
        i += 1  # the delimiter
        if i >= n:
            out.append(String(""))
            return out^


def read_csv_row(
    row: String, delim: UInt8, lazy: Bool, ignore_quotes: Bool
) raises -> List[String]:
    """One logical row; extra physical lines continue the last field (joined with a newline).
    """
    var lines = List[List[String]]()
    var parts = split_on(row, 10)
    var k = 0
    while k < len(parts):
        var ln = parts[k]
        # a quoted field may span lines: keep appending while the quotes are unbalanced
        if not ignore_quotes:
            var q = 0
            for c in ln.as_bytes():
                if c == 34:
                    q += 1
            while q % 2 == 1 and k + 1 < len(parts):
                k += 1
                ln += "\n" + parts[k]
                for c in parts[k].as_bytes():
                    if c == 34:
                        q += 1
        if ln.byte_length() > 0 and ln.as_bytes()[ln.byte_length() - 1] == 13:
            ln = sub(ln, 0, ln.byte_length() - 1)
        if ln.byte_length() > 0:
            lines.append(_csv_line(ln, delim, lazy, ignore_quotes))
        k += 1
    if len(lines) == 0:
        raise Error("no csv lines found")
    var joined = lines[0].copy()
    for li in range(1, len(lines)):
        joined[len(joined) - 1] = joined[len(joined) - 1] + "\n" + lines[li][0]
        for f in range(1, len(lines[li])):
            joined.append(lines[li][f])
    return joined^


# ---------------------------------------------------------------------------
# MurmurHash3 (seed 0): x86_32 and x64_128


def _rotl64(x: UInt64, r: Int) -> UInt64:
    return (x << UInt64(r)) | (x >> UInt64(64 - r))


def _fmix64(k0: UInt64) -> UInt64:
    var k = k0
    k = (k ^ (k >> 33)) * UInt64(0xFF51AFD7ED558CCD)
    k = (k ^ (k >> 33)) * UInt64(0xC4CEB9FE1A85EC53)
    return k ^ (k >> 33)


def murmur3_32(data: Span[UInt8, _]) -> UInt32:
    var h = UInt64(0)
    var n = len(data)
    var nblocks = n // 4
    var c1 = UInt64(0xCC9E2D51)
    var c2 = UInt64(0x1B873593)
    for i in range(nblocks):
        var k = (
            UInt64(data[4 * i])
            | (UInt64(data[4 * i + 1]) << 8)
            | (UInt64(data[4 * i + 2]) << 16)
            | (UInt64(data[4 * i + 3]) << 24)
        )
        k = (k * c1) & _M32
        k = _rotl32(k, 15)
        k = (k * c2) & _M32
        h = h ^ k
        h = _rotl32(h, 13)
        h = (h * 5 + 0xE6546B64) & _M32
    var tail = nblocks * 4
    var k1 = UInt64(0)
    var rem = n & 3
    if rem >= 3:
        k1 = k1 ^ (UInt64(data[tail + 2]) << 16)
    if rem >= 2:
        k1 = k1 ^ (UInt64(data[tail + 1]) << 8)
    if rem >= 1:
        k1 = k1 ^ UInt64(data[tail])
        k1 = (k1 * c1) & _M32
        k1 = _rotl32(k1, 15)
        k1 = (k1 * c2) & _M32
        h = h ^ k1
    h = h ^ UInt64(n)
    h = h ^ (h >> 16)
    h = (h * 0x85EBCA6B) & _M32
    h = h ^ (h >> 13)
    h = (h * 0xC2B2AE35) & _M32
    h = h ^ (h >> 16)
    return UInt32(h)


def murmur3_128(data: Span[UInt8, _]) -> List[UInt64]:
    var c1 = UInt64(0x87C37B91114253D5)
    var c2 = UInt64(0x4CF5AD432745937F)
    var h1 = UInt64(0)
    var h2 = UInt64(0)
    var n = len(data)
    var nblocks = n // 16
    for i in range(nblocks):
        var k1 = UInt64(0)
        var k2 = UInt64(0)
        for b in range(8):
            k1 = k1 | (UInt64(data[16 * i + b]) << UInt64(8 * b))
            k2 = k2 | (UInt64(data[16 * i + 8 + b]) << UInt64(8 * b))
        k1 = k1 * c1
        k1 = _rotl64(k1, 31)
        k1 = k1 * c2
        h1 = h1 ^ k1
        h1 = _rotl64(h1, 27)
        h1 = h1 + h2
        h1 = h1 * 5 + 0x52DCE729
        k2 = k2 * c2
        k2 = _rotl64(k2, 33)
        k2 = k2 * c1
        h2 = h2 ^ k2
        h2 = _rotl64(h2, 31)
        h2 = h2 + h1
        h2 = h2 * 5 + 0x38495AB5
    var tail = nblocks * 16
    var rem = n & 15
    var k1 = UInt64(0)
    var k2 = UInt64(0)
    for b in range(rem - 1, 7, -1):
        k2 = k2 ^ (UInt64(data[tail + b]) << UInt64(8 * (b - 8)))
    if rem > 8:
        k2 = k2 * c2
        k2 = _rotl64(k2, 33)
        k2 = k2 * c1
        h2 = h2 ^ k2
    var top = rem if rem < 8 else 8
    for b in range(top - 1, -1, -1):
        k1 = k1 ^ (UInt64(data[tail + b]) << UInt64(8 * b))
    if rem > 0:
        k1 = k1 * c1
        k1 = _rotl64(k1, 31)
        k1 = k1 * c2
        h1 = h1 ^ k1
    h1 = h1 ^ UInt64(n)
    h2 = h2 ^ UInt64(n)
    h1 = h1 + h2
    h2 = h2 + h1
    h1 = _fmix64(h1)
    h2 = _fmix64(h2)
    h1 = h1 + h2
    h2 = h2 + h1
    var out = List[UInt64]()
    out.append(h1)
    out.append(h2)
    return out^


# ---------------------------------------------------------------------------
# Community ID (v1) flow hash, as the OTTL CommunityID converter


def _is_v4_mapped(ip: List[UInt8]) -> Bool:
    for i in range(10):
        if ip[i] != 0:
            return False
    return ip[10] == 255 and ip[11] == 255


def _tail4(ip: List[UInt8]) -> List[UInt8]:
    var o = List[UInt8]()
    for i in range(12, 16):
        o.append(ip[i])
    return o^


def community_id(
    src_ip: String,
    src_port: Int,
    dst_ip: String,
    dst_port: Int,
    protocol: String,
    seed: Int,
) raises -> String:
    if src_port < 0 or src_port > 65535:
        raise Error(
            "ottl: CommunityID: source port must be between 0 and 65535, got "
            + String(src_port)
        )
    var sip = parse_ip(src_ip)
    if len(sip) == 0:
        raise Error("ottl: CommunityID: invalid source IP: " + src_ip)
    if dst_port < 0 or dst_port > 65535:
        raise Error(
            "ottl: CommunityID: destination port must be between 0 and 65535, got "
            + String(dst_port)
        )
    var dip = parse_ip(dst_ip)
    if len(dip) == 0:
        raise Error("ottl: CommunityID: invalid destination IP: " + dst_ip)
    var proto = 6
    if protocol == "TCP":
        proto = 6
    elif protocol == "ICMP":
        proto = 1
    elif protocol == "UDP":
        proto = 17
    elif protocol == "RSVP":
        proto = 46
    elif protocol == "ICMP6":
        proto = 58
    elif protocol == "SCTP":
        proto = 132
    else:
        raise Error("ottl: CommunityID: unsupported protocol: " + protocol)
    if seed < 0 or seed > 65535:
        raise Error(
            "ottl: CommunityID: seed must be between 0 and 65535, got " + String(seed)
        )
    if len(sip) == 16 and _is_v4_mapped(sip):
        sip = _tail4(sip)
    if len(dip) == 16 and _is_v4_mapped(dip):
        dip = _tail4(dip)
    var sp = src_port
    var dp = dst_port
    var swap = False
    if len(sip) != len(dip):
        swap = len(sip) > len(dip)
    else:
        var cmp = 0
        for i in range(len(sip)):
            if sip[i] != dip[i]:
                cmp = 1 if sip[i] > dip[i] else -1
                break
        if cmp > 0:
            swap = True
        elif cmp == 0 and sp > dp:
            swap = True
    var a = sip.copy()
    var b = dip.copy()
    if swap:
        a = dip.copy()
        b = sip.copy()
        var t = sp
        sp = dp
        dp = t
    var tuple = List[UInt8]()
    tuple.append(UInt8(seed >> 8))
    tuple.append(UInt8(seed & 255))
    for x in a:
        tuple.append(x)
    for x in b:
        tuple.append(x)
    tuple.append(UInt8(proto))
    tuple.append(0)
    tuple.append(UInt8(sp >> 8))
    tuple.append(UInt8(sp & 255))
    tuple.append(UInt8(dp >> 8))
    tuple.append(UInt8(dp & 255))
    return "1:" + base64_encode(sha1(tuple), False, True)
