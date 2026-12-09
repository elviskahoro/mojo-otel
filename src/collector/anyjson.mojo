"""JSON <-> AnyValue for OTTL (COL-2xx): `ParseJSON` (Go `encoding/json`
semantics: every number is a double, `null` is the empty value, the whole
text must be one value) and the Go `json.Marshal` style rendering used by
`Value.AsString()` (sorted map keys, `<`, `>`, `&` escaped as `\\u00XX`)."""

from std.memory import ArcPointer
from mojo_otel.sdk.types import AnyValue


def _hexd(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return -1


def _put_utf8(mut out: List[UInt8], cp: Int):
    if cp < 0x80:
        out.append(UInt8(cp))
    elif cp < 0x800:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 63)))
    elif cp < 0x10000:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 63)))
        out.append(UInt8(0x80 | (cp & 63)))
    else:
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 63)))
        out.append(UInt8(0x80 | ((cp >> 6) & 63)))
        out.append(UInt8(0x80 | (cp & 63)))


struct _JP:
    var b: List[UInt8]
    var i: Int

    def __init__(out self, s: String):
        self.b = List[UInt8]()
        for c in s.as_bytes():
            self.b.append(c)
        self.i = 0

    def ws(mut self):
        while self.i < len(self.b) and (
            self.b[self.i] == 32
            or self.b[self.i] == 9
            or self.b[self.i] == 10
            or self.b[self.i] == 13
        ):
            self.i += 1

    def fail(self, what: String) -> Error:
        return Error("ParseJSON: " + what + " at offset " + String(self.i))

    def hex4(mut self) raises -> Int:
        if self.i + 4 > len(self.b):
            raise self.fail("bad \\u escape")
        var v = 0
        for k in range(4):
            var d = _hexd(self.b[self.i + k])
            if d < 0:
                raise self.fail("bad \\u escape")
            v = v * 16 + d
        self.i += 4
        return v

    def string(mut self) raises -> String:
        # self.b[self.i] == '"'
        self.i += 1
        var out = List[UInt8]()
        while True:
            if self.i >= len(self.b):
                raise self.fail("unterminated string")
            var c = self.b[self.i]
            if c == 34:
                self.i += 1
                break
            if c < 32:
                raise self.fail("control character in string")
            if c == 92:
                self.i += 1
                if self.i >= len(self.b):
                    raise self.fail("unterminated string")
                var e = self.b[self.i]
                self.i += 1
                if e == 34 or e == 92 or e == 47:
                    out.append(e)
                elif e == 98:
                    out.append(8)
                elif e == 102:
                    out.append(12)
                elif e == 110:
                    out.append(10)
                elif e == 114:
                    out.append(13)
                elif e == 116:
                    out.append(9)
                elif e == 117:
                    var cp = self.hex4()
                    if cp >= 0xD800 and cp < 0xDC00:
                        if (
                            self.i + 1 < len(self.b)
                            and self.b[self.i] == 92
                            and self.b[self.i + 1] == 117
                        ):
                            var save = self.i
                            self.i += 2
                            var lo = self.hex4()
                            if lo >= 0xDC00 and lo < 0xE000:
                                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                            else:
                                self.i = save
                                cp = 0xFFFD
                        else:
                            cp = 0xFFFD
                    elif cp >= 0xDC00 and cp < 0xE000:
                        cp = 0xFFFD
                    _put_utf8(out, cp)
                else:
                    raise self.fail("bad escape")
            else:
                out.append(c)
                self.i += 1
        return String(from_utf8_lossy=Span(out))

    def number(mut self) raises -> AnyValue:
        var start = self.i
        if self.i < len(self.b) and self.b[self.i] == 45:
            self.i += 1
        if self.i >= len(self.b):
            raise self.fail("bad number")
        if self.b[self.i] == 48:
            self.i += 1
        elif self.b[self.i] >= 49 and self.b[self.i] <= 57:
            while (
                self.i < len(self.b) and self.b[self.i] >= 48 and self.b[self.i] <= 57
            ):
                self.i += 1
        else:
            raise self.fail("bad number")
        if self.i < len(self.b) and self.b[self.i] == 46:
            self.i += 1
            var n = 0
            while (
                self.i < len(self.b) and self.b[self.i] >= 48 and self.b[self.i] <= 57
            ):
                self.i += 1
                n += 1
            if n == 0:
                raise self.fail("bad number")
        if self.i < len(self.b) and (self.b[self.i] == 101 or self.b[self.i] == 69):
            self.i += 1
            if self.i < len(self.b) and (self.b[self.i] == 43 or self.b[self.i] == 45):
                self.i += 1
            var n = 0
            while (
                self.i < len(self.b) and self.b[self.i] >= 48 and self.b[self.i] <= 57
            ):
                self.i += 1
                n += 1
            if n == 0:
                raise self.fail("bad number")
        var text = String(from_utf8_lossy=Span(self.b)[start : self.i])
        return AnyValue(Float64(text))

    def literal(mut self, word: String) raises:
        var w = word.as_bytes()
        if self.i + len(w) > len(self.b):
            raise self.fail("bad literal")
        for k in range(len(w)):
            if self.b[self.i + k] != w[k]:
                raise self.fail("bad literal")
        self.i += len(w)

    def value(mut self, depth: Int) raises -> AnyValue:
        if depth > 1000:
            raise self.fail("nesting too deep")
        self.ws()
        if self.i >= len(self.b):
            raise self.fail("unexpected end")
        var c = self.b[self.i]
        if c == 123:
            self.i += 1
            var m = AnyValue.map()
            self.ws()
            if self.i < len(self.b) and self.b[self.i] == 125:
                self.i += 1
                return m^
            while True:
                self.ws()
                if self.i >= len(self.b) or self.b[self.i] != 34:
                    raise self.fail("expected a string key")
                var k = self.string()
                self.ws()
                if self.i >= len(self.b) or self.b[self.i] != 58:
                    raise self.fail("expected ':'")
                self.i += 1
                var v = self.value(depth + 1)
                var found = -1
                for j in range(len(m.keys)):
                    if m.keys[j] == k:
                        found = j
                        break
                if found >= 0:  # duplicate key: last wins
                    m.items[found] = ArcPointer(v^)
                else:
                    m.put(k, v)
                self.ws()
                if self.i < len(self.b) and self.b[self.i] == 44:
                    self.i += 1
                    continue
                if self.i < len(self.b) and self.b[self.i] == 125:
                    self.i += 1
                    break
                raise self.fail("expected ',' or '}'")
            return m^
        if c == 91:
            self.i += 1
            var a = AnyValue.array()
            self.ws()
            if self.i < len(self.b) and self.b[self.i] == 93:
                self.i += 1
                return a^
            while True:
                a.append(self.value(depth + 1))
                self.ws()
                if self.i < len(self.b) and self.b[self.i] == 44:
                    self.i += 1
                    continue
                if self.i < len(self.b) and self.b[self.i] == 93:
                    self.i += 1
                    break
                raise self.fail("expected ',' or ']'")
            return a^
        if c == 34:
            return AnyValue(self.string())
        if c == 116:
            self.literal("true")
            return AnyValue(True)
        if c == 102:
            self.literal("false")
            return AnyValue(False)
        if c == 110:
            self.literal("null")
            return AnyValue.empty()
        return self.number()


def parse_any_json(text: String) raises -> AnyValue:
    var p = _JP(text)
    var v = p.value(0)
    p.ws()
    if p.i != len(p.b):
        raise p.fail("unexpected text after the value")
    return v^


def _go_float(d: Float64) -> String:
    if d == Float64(Int(d)) and d < 1e15 and d > -1e15:
        return String(Int(d))
    return String(d)


def go_json_string(s: String, escape_html: Bool = True) -> String:
    var digits = "0123456789abcdef".as_bytes()
    var out = List[UInt8]()
    out.append(34)
    var b = s.as_bytes()
    var i = 0
    while i < len(b):
        var c = b[i]
        if c == 34 or c == 92:
            out.append(92)
            out.append(c)
        elif c == 10:
            out.append(92)
            out.append(110)
        elif c == 13:
            out.append(92)
            out.append(114)
        elif c == 9:
            out.append(92)
            out.append(116)
        elif c < 32 or (escape_html and (c == 60 or c == 62 or c == 38)):
            for x in "\\u00".as_bytes():
                out.append(x)
            out.append(digits[Int(c >> 4)])
            out.append(digits[Int(c & 15)])
        elif (
            c == 0xE2
            and i + 2 < len(b)
            and b[i + 1] == 0x80
            and (b[i + 2] == 0xA8 or b[i + 2] == 0xA9)
        ):
            for x in ("\\u2028" if b[i + 2] == 0xA8 else "\\u2029").as_bytes():
                out.append(x)
            i += 2
        else:
            out.append(c)
        i += 1
    out.append(34)
    return String(from_utf8_lossy=Span(out))


def _b64(data: List[UInt8]) -> String:
    var t = (
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".as_bytes()
    )
    var out = List[UInt8]()
    var i = 0
    var n = len(data)
    while i < n:
        var b0 = Int(data[i])
        var b1 = Int(data[i + 1]) if i + 1 < n else 0
        var b2 = Int(data[i + 2]) if i + 2 < n else 0
        out.append(t[b0 >> 2])
        out.append(t[((b0 & 3) << 4) | (b1 >> 4)])
        out.append(t[((b1 & 15) << 2) | (b2 >> 6)] if i + 1 < n else 61)
        out.append(t[b2 & 63] if i + 2 < n else 61)
        i += 3
    return String(from_utf8_lossy=Span(out))


def any_to_json(v: AnyValue, escape_html: Bool = True) -> String:
    """`json.Marshal(AsRaw())`: maps with sorted keys, empty -> null."""
    if v.kind == AnyValue.EMPTY:
        return "null"
    if v.kind == AnyValue.STR:
        return go_json_string(v.s, escape_html)
    if v.kind == AnyValue.BOOL:
        return "true" if v.i != 0 else "false"
    if v.kind == AnyValue.INT:
        return String(v.i)
    if v.kind == AnyValue.DOUBLE:
        return _go_float(v.d)
    if v.kind == AnyValue.BYTES:
        return '"' + _b64(v.b) + '"'
    if v.kind == AnyValue.ARRAY:
        var out = String("[")
        for i in range(len(v.items)):
            if i > 0:
                out += ","
            out += any_to_json(v.items[i][], escape_html)
        return out + "]"
    # MAP: sorted by key
    var idx = List[Int]()
    for i in range(len(v.keys)):
        idx.append(i)
    for i in range(1, len(idx)):
        var j = i
        while j > 0 and v.keys[idx[j]] < v.keys[idx[j - 1]]:
            var t = idx[j]
            idx[j] = idx[j - 1]
            idx[j - 1] = t
            j -= 1
    var out = String("{")
    for n in range(len(idx)):
        if n > 0:
            out += ","
        out += (
            go_json_string(v.keys[idx[n]], escape_html)
            + ":"
            + any_to_json(v.items[idx[n]][], escape_html)
        )
    return out + "}"


def any_as_string(v: AnyValue) -> String:
    """`pcommon.Value.AsString()`."""
    if v.kind == AnyValue.STR:
        return v.s
    if v.kind == AnyValue.EMPTY:
        return ""
    if v.kind == AnyValue.BYTES:
        return _b64(v.b)
    return any_to_json(v, False)
