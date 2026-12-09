"""Prometheus text exposition parser (COL-500..COL-509).

Parses the 0.0.4 text format plus the OpenMetrics subset used by scrapers:
`# HELP`, `# TYPE`, `# UNIT`, `# EOF`, labels with `\\\\ \\" \\n` escapes,
`NaN`/`+Inf`/`-Inf`, optional millisecond timestamps (an OpenMetrics
fractional-seconds timestamp is accepted too) and trailing exemplars, which are
ignored. A malformed line raises (the scrape then counts as failed).
"""

from mojo_otel.collector.util import from_bytes


struct PSample(Copyable, Movable):
    var name: String
    var keys: List[String]
    var vals: List[String]
    var value: Float64
    var has_ts: Bool
    var ts_ms: Int

    def __init__(out self):
        self.name = ""
        self.keys = List[String]()
        self.vals = List[String]()
        self.value = 0.0
        self.has_ts = False
        self.ts_ms = 0

    def label(self, k: String) -> Optional[String]:
        for i in range(len(self.keys)):
            if self.keys[i] == k:
                return self.vals[i]
        return None


struct PText(Movable):
    var samples: List[PSample]
    var type_names: List[String]
    var type_vals: List[String]
    var help_names: List[String]
    var help_vals: List[String]
    var unit_names: List[String]
    var unit_vals: List[String]
    var eof: Bool

    def __init__(out self):
        self.samples = List[PSample]()
        self.type_names = List[String]()
        self.type_vals = List[String]()
        self.help_names = List[String]()
        self.help_vals = List[String]()
        self.unit_names = List[String]()
        self.unit_vals = List[String]()
        self.eof = False

    def type_of(self, name: String) -> String:
        for i in range(len(self.type_names)):
            if self.type_names[i] == name:
                return self.type_vals[i]
        return ""

    def help_of(self, name: String) -> String:
        for i in range(len(self.help_names)):
            if self.help_names[i] == name:
                return self.help_vals[i]
        return ""

    def unit_of(self, name: String) -> String:
        for i in range(len(self.unit_names)):
            if self.unit_names[i] == name:
                return self.unit_vals[i]
        return ""


def _is_ws(c: UInt8) -> Bool:
    return c == 32 or c == 9


def _name_char(c: UInt8) -> Bool:
    return (
        (c >= 97 and c <= 122)
        or (c >= 65 and c <= 90)
        or (c >= 48 and c <= 57)
        or c == 95
        or c == 58
        or c >= 128
    )


def parse_prom_float(t: String) raises -> Float64:
    var l = t.lower()
    if l == "nan":
        return Float64("nan")
    if l == "+inf" or l == "inf" or l == "+infinity" or l == "infinity":
        return Float64("inf")
    if l == "-inf" or l == "-infinity":
        return Float64("-inf")
    return Float64(t)


def _unescape_help(s: String) -> String:
    var out = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i < len(b):
        if b[i] == 92 and i + 1 < len(b):
            if b[i + 1] == 92:
                out.append(92)
                i += 2
                continue
            if b[i + 1] == 110:
                out.append(10)
                i += 2
                continue
        out.append(b[i])
        i += 1
    return from_bytes(out)


def _meta(mut p: PText, rest: List[UInt8], kind: String):
    """`rest` is the text after `# HELP `/`# TYPE `/`# UNIT `."""
    var i = 0
    var n = len(rest)
    while i < n and _is_ws(rest[i]):
        i += 1
    var s = i
    while i < n and not _is_ws(rest[i]):
        i += 1
    var name = from_bytes(List[UInt8](rest[s:i]))
    while i < n and _is_ws(rest[i]):
        i += 1
    var val = from_bytes(List[UInt8](rest[i:n]))
    if kind == "TYPE":
        p.type_names.append(name)
        p.type_vals.append(val.strip().lower())
    elif kind == "HELP":
        p.help_names.append(name)
        p.help_vals.append(_unescape_help(val))
    else:
        p.unit_names.append(name)
        p.unit_vals.append(String(val.strip()))


def parse_prom_text(text: String) raises -> PText:
    var p = PText()
    var b = text.as_bytes()
    var n = len(b)
    var i = 0
    var lineno = 0
    while i < n:
        var j = i
        while j < n and b[j] != 10:
            j += 1
        var e = j
        if e > i and b[e - 1] == 13:
            e -= 1
        lineno += 1
        var k = i
        i = j + 1
        while k < e and _is_ws(b[k]):
            k += 1
        if k >= e:
            continue
        if b[k] == 35:  # '#'
            k += 1
            while k < e and _is_ws(b[k]):
                k += 1
            var w = k
            while w < e and not _is_ws(b[w]):
                w += 1
            var word = from_bytes(List[UInt8](b[k:w]))
            if word == "EOF":
                p.eof = True
                break
            if word == "HELP" or word == "TYPE" or word == "UNIT":
                _meta(p, List[UInt8](b[w:e]), word)
            continue
        var s = PSample()
        var q = k
        while q < e and _name_char(b[q]):
            q += 1
        s.name = from_bytes(List[UInt8](b[k:q]))
        var err = "prometheus text line " + String(lineno) + ": "
        if q == k and not (q < e and b[q] == 123):
            raise Error(err + "missing metric name")
        if q < e and b[q] == 123:  # '{'
            q += 1
            while True:
                while q < e and (_is_ws(b[q]) or b[q] == 44):
                    q += 1
                if q >= e:
                    raise Error(err + "unterminated label set")
                if b[q] == 125:
                    q += 1
                    break
                var ls = q
                var quoted_name = False
                if b[q] == 34:  # {"metric.name", ...} utf8 form
                    quoted_name = True
                    q += 1
                    ls = q
                    while q < e and b[q] != 34:
                        q += 1
                else:
                    while q < e and _name_char(b[q]):
                        q += 1
                var lname = from_bytes(List[UInt8](b[ls:q]))
                if quoted_name:
                    q += 1
                while q < e and _is_ws(b[q]):
                    q += 1
                if (
                    q < e
                    and (b[q] == 44 or b[q] == 125)
                    and quoted_name
                    and s.name == ""
                ):
                    s.name = lname
                    continue
                if q >= e or b[q] != 61:
                    raise Error(err + "expected '=' after label name")
                q += 1
                while q < e and _is_ws(b[q]):
                    q += 1
                if q >= e or b[q] != 34:
                    raise Error(err + "label value must be quoted")
                q += 1
                var v = List[UInt8]()
                var closed = False
                while q < e:
                    var c = b[q]
                    if c == 92 and q + 1 < e:
                        var d = b[q + 1]
                        if d == 110:
                            v.append(10)
                        elif d == 34 or d == 92:
                            v.append(d)
                        else:
                            v.append(92)
                            v.append(d)
                        q += 2
                        continue
                    if c == 34:
                        closed = True
                        q += 1
                        break
                    v.append(c)
                    q += 1
                if not closed:
                    raise Error(err + "unterminated label value")
                s.keys.append(lname)
                s.vals.append(from_bytes(v))
        if s.name == "":
            raise Error(err + "missing metric name")
        while q < e and _is_ws(b[q]):
            q += 1
        var vs = q
        while q < e and not _is_ws(b[q]):
            q += 1
        if q == vs:
            raise Error(err + "missing value")
        try:
            s.value = parse_prom_float(from_bytes(List[UInt8](b[vs:q])))
        except:
            raise Error(err + "bad value '" + from_bytes(List[UInt8](b[vs:q])) + "'")
        while q < e and _is_ws(b[q]):
            q += 1
        if q < e and b[q] != 35:
            var ts = q
            while q < e and not _is_ws(b[q]):
                q += 1
            var tt = from_bytes(List[UInt8](b[ts:q]))
            try:
                if Bool(tt.find(".")) or Bool(tt.find("e")):
                    s.ts_ms = Int(Float64(tt) * 1000.0)  # OpenMetrics seconds
                else:
                    s.ts_ms = Int(tt)
            except:
                raise Error(err + "bad timestamp '" + tt + "'")
            s.has_ts = True
        p.samples.append(s^)
    return p^
