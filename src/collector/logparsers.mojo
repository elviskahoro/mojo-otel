"""Log-context message parsers of the transform processor: ParseCEF, ParseCLF, ParseELF and
ParseLEEF (processor/transformprocessor/internal/logparsingfuncs, contrib v0.166.0). Each returns
the same map shape as the real function. Whitespace trimming is ASCII only (Go's TrimSpace also
trims Unicode spaces such as U+00A0)."""

from std.memory import ArcPointer

from mojo_otel.collector.regex import Regex
from mojo_otel.collector.util import find_at, from_bytes, split_on, starts_with, sub
from mojo_otel.sdk.types import AnyValue


def _put(mut m: AnyValue, key: String, v: AnyValue):
    """pcommon.Map.Put*: replace the value of an existing key, else append."""
    for i in range(len(m.keys)):
        if m.keys[i] == key:
            m.items[i] = ArcPointer(v.copy())
            return
    m.put(key, v)


def _put_str(mut m: AnyValue, key: String, v: String):
    _put(m, key, AnyValue(v))


def _is_sp(c: UInt8) -> Bool:
    return c == 32 or (c >= 9 and c <= 13)


def _trim_space(s: String) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and _is_sp(b[lo]):
        lo += 1
    while hi > lo and _is_sp(b[hi - 1]):
        hi -= 1
    return sub(s, lo, hi)


def _bytes(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    for c in s.as_bytes():
        o.append(c)
    return o^


# ---------------------------------------------------------------- CEF


def _cef_key_char(c: UInt8) -> Bool:
    return (
        (c >= 65 and c <= 90)
        or (c >= 97 and c <= 122)
        or (c >= 48 and c <= 57)
        or c == 95
    )


def _cef_key_len(ext: Span[UInt8, _], i: Int) -> Int:
    var j = i
    var n = len(ext)
    while j < n and _cef_key_char(ext[j]):
        j += 1
    if j > i and j < n and ext[j] == 61:
        return j - i
    return 0


def _cef_unescape_header(s: String) -> String:
    var b = s.as_bytes()
    var o = List[UInt8]()
    var i = 0
    var n = len(b)
    while i < n:
        var c = b[i]
        if c == 92 and i + 1 < n and (b[i + 1] == 124 or b[i + 1] == 92):
            o.append(b[i + 1])
            i += 2
            continue
        o.append(c)
        i += 1
    return from_bytes(o)


def _cef_unescape_value(s: String) -> String:
    var b = s.as_bytes()
    var o = List[UInt8]()
    var i = 0
    var n = len(b)
    while i < n:
        var c = b[i]
        if c == 92 and i + 1 < n:
            var nx = b[i + 1]
            if nx == 92:
                o.append(92)
                i += 2
                continue
            if nx == 61:
                o.append(61)
                i += 2
                continue
            if nx == 110:
                o.append(10)
                i += 2
                continue
            if nx == 114:
                o.append(13)
                i += 2
                continue
        o.append(c)
        i += 1
    return from_bytes(o)


def _rtrim_spaces(s: String) -> String:
    var b = s.as_bytes()
    var hi = len(b)
    while hi > 0 and b[hi - 1] == 32:
        hi -= 1
    return sub(s, 0, hi)


def parse_cef(message: String) raises -> AnyValue:
    var start = find_at(message, "CEF:")
    if start < 0:
        raise Error("invalid CEF message: 'CEF:' not found")
    var msg = sub(message, start, message.byte_length())
    var mb = msg.as_bytes()
    var fields = List[String]()
    var cur = List[UInt8]()
    var i = 0
    var n = len(mb)
    var done = False
    while i < n:
        var c = mb[i]
        if c == 92 and i + 1 < n and (mb[i + 1] == 124 or mb[i + 1] == 92):
            cur.append(c)
            cur.append(mb[i + 1])
            i += 2
            continue
        if c == 124:
            fields.append(from_bytes(cur))
            cur = List[UInt8]()
            if len(fields) == 7:
                fields.append(sub(msg, i + 1, n))
                done = True
                break
            i += 1
            continue
        cur.append(c)
        i += 1
    if not done:
        fields.append(from_bytes(cur))
        if len(fields) < 7:
            raise Error(
                "invalid CEF header: expected at least 7 pipe-delimited fields, got "
                + String(len(fields))
            )
    var version = fields[0]
    if starts_with(version, "CEF:"):
        version = sub(version, 4, version.byte_length())
    if version.byte_length() == 0:
        raise Error("invalid CEF message: missing version")
    var res = AnyValue.map()
    res.put("cef.version", AnyValue(version))
    res.put("cef.device_vendor", AnyValue(_cef_unescape_header(fields[1])))
    res.put("cef.device_product", AnyValue(_cef_unescape_header(fields[2])))
    res.put("cef.device_version", AnyValue(_cef_unescape_header(fields[3])))
    res.put("cef.device_event_class_id", AnyValue(_cef_unescape_header(fields[4])))
    res.put("cef.name", AnyValue(_cef_unescape_header(fields[5])))
    res.put("cef.severity", AnyValue(_cef_unescape_header(fields[6])))
    var ext = AnyValue.map()
    if len(fields) == 8 and fields[7].byte_length() > 0:
        var e = fields[7]
        var eb = e.as_bytes()
        var have = False
        var key = String("")
        var vstart = 0
        var k = 0
        var en = len(eb)
        while k < en:
            if k == 0 or eb[k - 1] == 32:
                var kl = _cef_key_len(eb, k)
                if kl > 0:
                    if have:
                        _put_str(
                            ext,
                            key,
                            _cef_unescape_value(_rtrim_spaces(sub(e, vstart, k))),
                        )
                    key = sub(e, k, k + kl)
                    vstart = k + kl + 1
                    have = True
                    k = vstart
                    continue
            k += 1
        if have:
            _put_str(ext, key, _cef_unescape_value(_rtrim_spaces(sub(e, vstart, en))))
    res.put("cef.extensions", ext^)
    return res^


# ---------------------------------------------------------------- CLF

comptime _CLF_Q = '"((?:[^"\\\\]|\\\\.)*)"'


def _hexv(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return -1


def _clf_unescape(s: String) -> String:
    var b = s.as_bytes()
    var n = len(b)
    var o = List[UInt8]()
    var i = 0
    while i < n:
        var c = b[i]
        if c != 92 or i + 1 == n:
            o.append(c)
            i += 1
            continue
        i += 1
        var nx = b[i]
        if nx == 92 or nx == 34:
            o.append(nx)
        elif nx == 110:
            o.append(10)
        elif nx == 116:
            o.append(9)
        elif nx == 114:
            o.append(13)
        elif nx == 98:
            o.append(8)
        elif nx == 102:
            o.append(12)
        elif nx == 118:
            o.append(11)
        elif nx == 120:
            if i + 2 < n and _hexv(b[i + 1]) >= 0 and _hexv(b[i + 2]) >= 0:
                o.append(UInt8(_hexv(b[i + 1]) * 16 + _hexv(b[i + 2])))
                i += 3
                continue
            o.append(92)
            o.append(120)
        else:
            o.append(92)
            o.append(nx)
        i += 1
    return from_bytes(o)


def _parse_int64(s: String, what: String) raises -> Int:
    var b = s.as_bytes()
    var i = 0
    var neg = False
    if len(b) > 0 and (b[0] == 45 or b[0] == 43):
        neg = b[0] == 45
        i = 1
    if i >= len(b) or len(b) - i > 18:
        raise Error("invalid " + what + " " + s)
    var v = 0
    while i < len(b):
        if b[i] < 48 or b[i] > 57:
            raise Error("invalid " + what + " " + s)
        v = v * 10 + Int(b[i] - 48)
        i += 1
    return -v if neg else v


def parse_clf(message: String, combined: Bool) raises -> AnyValue:
    var pat = (
        String("^(\\S+) (\\S+) (\\S+) \\[([^\\]]+)\\] ") + _CLF_Q + " (\\S+) (\\S+)"
    )
    if combined:
        pat += " " + _CLF_Q + " " + _CLF_Q
    pat += "$"
    var rx = Regex(pat)
    var text = _trim_space(message)
    if not rx.search(text):
        raise Error("invalid CLF message: does not match expected format")
    var g = List[String]()
    for k in range(10 if combined else 8):
        var t = rx.group(text, k)
        g.append(t.value() if t else String(""))
    var res = AnyValue.map()
    _put_str(res, "clf.remote_host", g[1])
    _put_str(res, "clf.rfc931", g[2])
    _put_str(res, "clf.auth_user", g[3])
    _put_str(res, "clf.timestamp", g[4])
    var request = _clf_unescape(g[5])
    _put_str(res, "clf.request", request)
    var parts = List[String]()
    var rb = request.as_bytes()
    var st = 0
    for q in range(len(rb)):
        if rb[q] == 32 and len(parts) < 2:
            parts.append(sub(request, st, q))
            st = q + 1
    parts.append(sub(request, st, len(rb)))
    if len(parts) == 3:
        _put_str(res, "clf.method", parts[0])
        _put_str(res, "clf.request_uri", parts[1])
        _put_str(res, "clf.protocol", parts[2])
    _put(res, "clf.status", AnyValue(_parse_int64(g[6], "status code")))
    if g[7] != "-":
        _put(res, "clf.bytes", AnyValue(_parse_int64(g[7], "bytes value")))
    if combined:
        _put_str(res, "clf.referer", _clf_unescape(g[8]))
        _put_str(res, "clf.user_agent", _clf_unescape(g[9]))
    return res^


# ---------------------------------------------------------------- ELF


def _elf_lines(s: String) -> List[String]:
    """Non-empty trimmed lines (\\r\\n, \\r and \\n endings)."""
    var b = s.as_bytes()
    var n = len(b)
    var out = List[String]()
    var off = 0
    while off < n:
        var end = off
        while end < n and b[end] != 10 and b[end] != 13:
            end += 1
        var raw = _trim_space(sub(s, off, end))
        if end < n and b[end] == 13:
            end += 1
        if end < n and b[end] == 10:
            end += 1
        off = end
        if raw.byte_length() > 0:
            out.append(raw)
    return out^


def _fields(s: String) -> List[String]:
    var b = s.as_bytes()
    var out = List[String]()
    var i = 0
    var n = len(b)
    while i < n:
        while i < n and _is_sp(b[i]):
            i += 1
        if i >= n:
            break
        var st = i
        while i < n and not _is_sp(b[i]):
            i += 1
        out.append(sub(s, st, i))
    return out^


def _eq_fold(a: String, b: String) -> Bool:
    var x = a.as_bytes()
    var y = b.as_bytes()
    if len(x) != len(y):
        return False
    for i in range(len(x)):
        var p = x[i]
        var q = y[i]
        if p >= 65 and p <= 90:
            p += 32
        if q >= 65 and q <= 90:
            q += 32
        if p != q:
            return False
    return True


def _elf_data_line(line: String) raises -> List[String]:
    var b = line.as_bytes()
    var n = len(b)
    var vals = List[String]()
    var i = 0
    while i < n:
        while i < n and (b[i] == 32 or b[i] == 9):
            i += 1
        if i >= n:
            break
        if b[i] != 34:
            var st = i
            while i < n and b[i] != 32 and b[i] != 9:
                i += 1
            vals.append(sub(line, st, i))
            continue
        i += 1
        var o = List[UInt8]()
        var closed = False
        while i < n:
            if b[i] != 34:
                o.append(b[i])
                i += 1
                continue
            if i + 1 < n and b[i + 1] == 34:
                o.append(34)
                i += 2
                continue
            i += 1
            closed = True
            break
        if not closed:
            raise Error("invalid ELF: unterminated quoted value in data line: " + line)
        vals.append(from_bytes(o))
    return vals^


def parse_elf(input: String) raises -> AnyValue:
    var res = AnyValue.map()
    var entries = AnyValue.array()
    var has_version = False
    var current = List[String]()
    var last = List[String]()
    for line in _elf_lines(input):
        if starts_with(line, "#"):
            var body = sub(line, 1, line.byte_length())
            var colon = find_at(body, ":")
            if colon < 0:
                var tr = _trim_space(body)
                if tr.byte_length() >= 6 and _eq_fold(sub(tr, 0, 6), "fields"):
                    raise Error("invalid ELF: malformed #Fields directive " + line)
                continue
            var key = _trim_space(sub(body, 0, colon))
            var value = _trim_space(sub(body, colon + 1, body.byte_length()))
            if _eq_fold(key, "version"):
                has_version = True
                _put_str(res, "elf.version", value)
            elif _eq_fold(key, "fields"):
                current = _fields(value)
                last = current.copy()
            elif _eq_fold(key, "software"):
                _put_str(res, "elf.software", value)
            elif _eq_fold(key, "date"):
                _put_str(res, "elf.date", value)
            elif _eq_fold(key, "start-date"):
                _put_str(res, "elf.start_date", value)
            elif _eq_fold(key, "end-date"):
                _put_str(res, "elf.end_date", value)
            elif _eq_fold(key, "remark"):
                _put_str(res, "elf.remark", value)
            continue
        if len(current) == 0:
            raise Error("invalid ELF: data entry found before #Fields directive")
        var values = _elf_data_line(line)
        var m = AnyValue.map()
        for f in range(len(current)):
            _put_str(m, current[f], values[f] if f < len(values) else String("-"))
        entries.append(m^)
    if not has_version:
        raise Error("invalid ELF: missing #Version directive")
    # the real map holds elf.entries first (created up front), then the directives, then elf.fields
    var out = AnyValue.map()
    out.put("elf.entries", entries^)
    for i in range(len(res.keys)):
        out.put(res.keys[i], res.items[i][].copy())
    var fl = AnyValue.array()
    for f in last:
        fl.append(AnyValue(f))
    out.put("elf.fields", fl^)
    return out^


# ---------------------------------------------------------------- LEEF


def _split_n(s: String, sep: String, n: Int) -> List[String]:
    """strings.SplitN(s, sep, n) for n > 0."""
    var out = List[String]()
    var st = 0
    while len(out) < n - 1:
        var at = find_at(s, sep, st)
        if at < 0:
            break
        out.append(sub(s, st, at))
        st = at + sep.byte_length()
    out.append(sub(s, st, s.byte_length()))
    return out^


def _leef_delim(spec: String) raises -> String:
    if spec.byte_length() == 0:
        return "\t"
    if starts_with(spec, "0x") or starts_with(spec, "0X"):
        var h = sub(spec, 2, spec.byte_length())
        var hb = h.as_bytes()
        if len(hb) == 0:
            raise Error("invalid LEEF 2.0 delimiter: empty hex value")
        for c in hb:
            if _hexv(c) < 0:
                raise Error("invalid LEEF 2.0 delimiter: invalid hex delimiter " + spec)
        if len(hb) % 2 != 0:
            raise Error("invalid LEEF 2.0 delimiter: invalid hex delimiter " + spec)
        if len(hb) != 2:
            raise Error(
                "invalid LEEF 2.0 delimiter: hex delimiter must decode to a single byte"
            )
        var one = List[UInt8]()
        one.append(UInt8(_hexv(hb[0]) * 16 + _hexv(hb[1])))
        return from_bytes(one)
    if spec.byte_length() != 1:
        raise Error(
            "invalid LEEF 2.0 delimiter: delimiter must be a single character or"
            " 0x-prefixed hex value"
        )
    return spec


def parse_leef(message: String) raises -> AnyValue:
    var start = find_at(message, "LEEF:")
    if start < 0:
        raise Error("invalid LEEF message: 'LEEF:' not found")
    var msg = sub(message, start, message.byte_length())
    var bar = find_at(msg, "|")
    if bar < 0:
        raise Error("invalid LEEF message: missing pipe delimiter in header")
    var version = sub(msg, 5, bar)
    if version != "1.0" and version != "2.0":
        raise Error("unsupported LEEF version: " + version)
    var remainder = sub(msg, bar + 1, msg.byte_length())
    var vendor = String("")
    var pname = String("")
    var pver = String("")
    var eid = String("")
    var delim = String("\t")
    var attrs = String("")
    if version == "1.0":
        var parts = _split_n(remainder, "|", 5)
        if len(parts) < 4:
            raise Error("invalid LEEF 1.0 header")
        vendor = parts[0]
        pname = parts[1]
        pver = parts[2]
        eid = parts[3]
        if len(parts) == 5:
            attrs = parts[4]
    else:
        var parts = _split_n(remainder, "|", 6)
        if len(parts) < 4:
            raise Error("invalid LEEF 2.0 header")
        vendor = parts[0]
        pname = parts[1]
        pver = parts[2]
        eid = parts[3]
        if len(parts) > 4:
            if find_at(parts[4], "=") >= 0:
                var ap = _split_n(remainder, "|", 5)
                if len(ap) == 5:
                    attrs = ap[4]
            else:
                delim = _leef_delim(parts[4])
                if len(parts) == 6:
                    attrs = parts[5]
    var amap = AnyValue.map()
    if attrs.byte_length() > 0:
        var st = 0
        var dl = delim.byte_length()
        var pieces = List[String]()
        while True:
            var at = find_at(attrs, delim, st)
            if at < 0:
                pieces.append(sub(attrs, st, attrs.byte_length()))
                break
            pieces.append(sub(attrs, st, at))
            st = at + dl
        for p in pieces:
            if p.byte_length() == 0:
                continue
            var eq = find_at(p, "=")
            if eq <= 0:
                continue
            _put_str(amap, sub(p, 0, eq), sub(p, eq + 1, p.byte_length()))
    var res = AnyValue.map()
    res.put("leef.version", AnyValue(version))
    res.put("leef.vendor", AnyValue(vendor))
    res.put("leef.product.name", AnyValue(pname))
    res.put("leef.product.version", AnyValue(pver))
    res.put("leef.event.id", AnyValue(eid))
    res.put("leef.attributes", amap^)
    return res^
