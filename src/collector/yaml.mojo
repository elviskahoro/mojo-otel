"""YAML-subset parser for collector configs (COL-010..COL-019).

Supported: block maps and sequences (a sequence may sit at its key's indent),
nested `- key: v` items, flow `[a, b]` / `{k: v}`, plain / 'single' / "double"
quoted scalars, plain scalars continued over deeper-indented lines (the real
collector configs fold OTTL statements that way), `|` and `>` block scalars
(`-` chomping), `#` comments, a leading `---`, and `${env:VAR}` / `${VAR}` /
`${env:VAR:-default}` / `$$` expansion in scalars. Not supported (errors):
anchors/aliases/tags, multi-document streams, tabs as indentation, complex
keys. Errors carry the 1-based line number.
"""

from std.memory import ArcPointer

from mojo_otel.collector.util import (
    find_at,
    getenv_opt,
    is_space,
    lower,
    from_bytes,
    split_on,
    starts_with,
    sub,
    trim,
)


struct Node(Copyable, Movable):
    comptime NULL = 0
    comptime SCALAR = 1
    comptime MAP = 2
    comptime SEQ = 3
    var kind: Int
    var text: String
    var quoted: Bool
    var line: Int
    var keys: List[String]
    var items: List[ArcPointer[Node]]

    def __init__(
        out self, kind: Int = 0, text: String = "", quoted: Bool = False, line: Int = 0
    ):
        self.kind = kind
        self.text = text
        self.quoted = quoted
        self.line = line
        self.keys = List[String]()
        self.items = List[ArcPointer[Node]]()

    def is_null(self) -> Bool:
        return self.kind == Self.NULL

    def is_scalar(self) -> Bool:
        return self.kind == Self.SCALAR

    def is_map(self) -> Bool:
        return self.kind == Self.MAP

    def is_seq(self) -> Bool:
        return self.kind == Self.SEQ

    def kind_name(self) -> String:
        if self.kind == Self.NULL:
            return "null"
        if self.kind == Self.SCALAR:
            return "scalar"
        if self.kind == Self.MAP:
            return "map"
        return "list"

    def find(self, key: String) -> Int:
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                return i
        return -1

    def has(self, key: String) -> Bool:
        return self.kind == Self.MAP and self.find(key) >= 0

    def get(self, key: String) -> Node:
        """Child by key; a NULL node if absent."""
        var i = self.find(key) if self.kind == Self.MAP else -1
        if i < 0:
            return Node()
        return self.items[i][].copy()

    def at(self, i: Int) -> Node:
        return self.items[i][].copy()

    def size(self) -> Int:
        return len(self.items)

    def put(mut self, key: String, var v: Node):
        self.keys.append(key)
        self.items.append(ArcPointer(v^))

    def push(mut self, var v: Node):
        self.items.append(ArcPointer(v^))

    # ---- typed scalar access; `default` when the key is absent or null ----

    def _scalar(self, key: String) raises -> Optional[Node]:
        if not self.has(key):
            return None
        var n = self.get(key)
        if n.kind == Self.NULL:
            return None
        if n.kind != Self.SCALAR:
            raise Error(
                "line "
                + String(n.line)
                + ": '"
                + key
                + "' must be a scalar, got a "
                + n.kind_name()
            )
        return n^

    def str_(self, key: String, default: String = "") raises -> String:
        var n = self._scalar(key)
        if not n:
            return default
        return n.value().text

    def int_(self, key: String, default: Int = 0) raises -> Int:
        var n = self._scalar(key)
        if not n:
            return default
        return scalar_int(n.value(), key)

    def float_(self, key: String, default: Float64 = 0.0) raises -> Float64:
        var n = self._scalar(key)
        if not n:
            return default
        return scalar_float(n.value(), key)

    def bool_(self, key: String, default: Bool = False) raises -> Bool:
        var n = self._scalar(key)
        if not n:
            return default
        return scalar_bool(n.value(), key)

    def dur_ms(self, key: String, default: Int = 0) raises -> Int:
        """A Go duration (`200ms`, `5s`, `1m30s`, `0`) in milliseconds."""
        var n = self._scalar(key)
        if not n:
            return default
        return parse_duration_ms(n.value().text, key, n.value().line)

    def str_list(self, key: String) raises -> List[String]:
        var out = List[String]()
        if not self.has(key):
            return out^
        var n = self.get(key)
        if n.kind == Self.NULL:
            return out^
        if n.kind != Self.SEQ:
            raise Error(
                "line "
                + String(n.line)
                + ": '"
                + key
                + "' must be a list, got a "
                + n.kind_name()
            )
        for i in range(len(n.items)):
            ref c = n.items[i][]
            if c.kind != Self.SCALAR:
                raise Error(
                    "line " + String(c.line) + ": '" + key + "' items must be strings"
                )
            out.append(c.text)
        return out^


def scalar_int(n: Node, what: String) raises -> Int:
    var t = n.text
    if n.quoted or t.byte_length() == 0:
        raise Error(
            "line "
            + String(n.line)
            + ": '"
            + what
            + "' expects an integer, got '"
            + t
            + "'"
        )
    var b = t.as_bytes()
    var i = 0
    var neg = False
    if b[0] == 45 or b[0] == 43:
        neg = b[0] == 45
        i = 1
    if i >= len(b):
        raise Error(
            "line "
            + String(n.line)
            + ": '"
            + what
            + "' expects an integer, got '"
            + t
            + "'"
        )
    var v = 0
    while i < len(b):
        if b[i] < 48 or b[i] > 57:
            raise Error(
                "line "
                + String(n.line)
                + ": '"
                + what
                + "' expects an integer, got '"
                + t
                + "'"
            )
        v = v * 10 + Int(b[i] - 48)
        i += 1
    return -v if neg else v


def parse_float(t: String) -> Optional[Float64]:
    """Decimal float (`1`, `-1.5`, `2e3`); None if not numeric."""
    var b = t.as_bytes()
    var n = len(b)
    if n == 0:
        return None
    var i = 0
    var neg = False
    if b[0] == 45 or b[0] == 43:
        neg = b[0] == 45
        i = 1
    var digits = 0
    var v = Float64(0)
    while i < n and b[i] >= 48 and b[i] <= 57:
        v = v * 10.0 + Float64(Int(b[i] - 48))
        i += 1
        digits += 1
    if i < n and b[i] == 46:
        i += 1
        var scale = 0.1
        while i < n and b[i] >= 48 and b[i] <= 57:
            v += Float64(Int(b[i] - 48)) * scale
            scale /= 10.0
            i += 1
            digits += 1
    if digits == 0:
        return None
    if i < n and (b[i] == 101 or b[i] == 69):
        i += 1
        var eneg = False
        if i < n and (b[i] == 45 or b[i] == 43):
            eneg = b[i] == 45
            i += 1
        var e = 0
        var ed = 0
        while i < n and b[i] >= 48 and b[i] <= 57:
            e = e * 10 + Int(b[i] - 48)
            i += 1
            ed += 1
        if ed == 0:
            return None
        for _ in range(e):
            v = v / 10.0 if eneg else v * 10.0
    if i != n:
        return None
    # the digits above only validate the syntax; the accumulated value is inexact (0.75 became
    # 0.7500000000000001), so convert with the correctly rounding parser
    try:
        return atof(t)
    except:
        return -v if neg else v


def scalar_float(n: Node, what: String) raises -> Float64:
    var f = parse_float(n.text)
    if n.quoted or not f:
        raise Error(
            "line "
            + String(n.line)
            + ": '"
            + what
            + "' expects a number, got '"
            + n.text
            + "'"
        )
    return f.value()


def scalar_bool(n: Node, what: String) raises -> Bool:
    var t = n.text
    if not n.quoted and t == "true":
        return True
    if not n.quoted and t == "false":
        return False
    raise Error(
        "line "
        + String(n.line)
        + ": '"
        + what
        + "' expects true or false, got '"
        + t
        + "'"
    )


def parse_duration_ms(text: String, what: String, line: Int = 0) raises -> Int:
    """Go duration -> ms: sequences of `<number><unit>` with ns/us/ms/s/m/h; a
    bare `0` is zero."""
    var t = trim(text)
    var msg = (
        "line "
        + String(line)
        + ": '"
        + what
        + "' expects a duration like 200ms or 5s, got '"
        + text
        + "'"
    )
    if t == "0":
        return 0
    var b = t.as_bytes()
    var n = len(b)
    if n == 0:
        raise Error(msg)
    var total = Float64(0)
    var i = 0
    while i < n:
        var j = i
        while j < n and ((b[j] >= 48 and b[j] <= 57) or b[j] == 46):
            j += 1
        if j == i:
            raise Error(msg)
        var f = parse_float(sub(t, i, j))
        if not f:
            raise Error(msg)
        var k = j
        while k < n and not ((b[k] >= 48 and b[k] <= 57) or b[k] == 46):
            k += 1
        var unit = sub(t, j, k)
        var mult = Float64(0)
        if unit == "ms":
            mult = 1.0
        elif unit == "s":
            mult = 1000.0
        elif unit == "m":
            mult = 60000.0
        elif unit == "h":
            mult = 3600000.0
        elif unit == "us":
            mult = 0.001
        elif unit == "ns":
            mult = 0.000001
        else:
            raise Error(msg)
        total += f.value() * mult
        i = k
    return Int(total)


# ---------------------------------------------------------------------------
# env expansion


def expand_env(s: String) raises -> String:
    """Expand `${env:VAR}`, `${VAR}`, `${env:VAR:-default}`; `$$` is a `$`."""
    if find_at(s, "$") < 0:
        return s
    var b = s.as_bytes()
    var n = len(b)
    var out = List[UInt8]()
    var i = 0
    while i < n:
        if b[i] == 36 and i + 1 < n and b[i + 1] == 36:
            out.append(36)
            i += 2
        elif b[i] == 36 and i + 1 < n and b[i + 1] == 123:
            var end = find_at(s, "}", i + 2)
            if end < 0:
                raise Error("unterminated ${ in '" + s + "'")
            var inner = sub(s, i + 2, end)
            var name = inner
            var dflt = String("")
            var has_default = False
            var d = find_at(inner, ":-")
            if d >= 0:
                name = sub(inner, 0, d)
                dflt = sub(inner, d + 2, inner.byte_length())
                has_default = True
            if starts_with(name, "env:"):
                name = sub(name, 4, name.byte_length())
            if name.byte_length() == 0:
                raise Error("empty variable name in '" + s + "'")
            var v = getenv_opt(name)
            var val = String("")
            if v and v.value().byte_length() > 0:
                val = v.value()
            elif has_default:
                val = dflt
            for c in val.as_bytes():
                out.append(c)
            i = end + 1
        else:
            out.append(b[i])
            i += 1
    return from_bytes(out)


def _expand_node(mut n: Node) raises:
    if n.kind == Node.SCALAR:
        try:
            n.text = expand_env(n.text)
        except e:
            raise Error("line " + String(n.line) + ": " + String(e))
    elif n.kind == Node.MAP or n.kind == Node.SEQ:
        for i in range(len(n.items)):
            _expand_node(n.items[i][])


# ---------------------------------------------------------------------------
# parser


struct _Line(Copyable, Movable):
    var indent: Int
    var text: String  # comment-stripped, trimmed
    var raw: String  # untouched (for block scalars)
    var no: Int

    def __init__(out self, indent: Int, text: String, raw: String, no: Int):
        self.indent = indent
        self.text = text
        self.raw = raw
        self.no = no


def strip_comment(s: String) -> String:
    """Cut a `#` comment (preceded by space or at the start), outside quotes."""
    var b = s.as_bytes()
    var n = len(b)
    var q = UInt8(0)
    var skip = False
    for i in range(n):
        var c = b[i]
        if skip:
            skip = False  # the character after a backslash in a double-quoted scalar
            continue
        if q != 0:
            if c == q:
                q = 0
            elif c == 92 and q == 34:
                skip = True
            continue
        var prev = b[i - 1] if i > 0 else UInt8(32)
        if (c == 34 or c == 39) and (
            is_space(prev)
            or prev == 91
            or prev == 123
            or prev == 44
            or prev == 58
            and False
        ):
            q = c
        elif c == 35 and (i == 0 or is_space(prev)):
            return sub(s, 0, i)
    return s


def _find_key_split(s: String) -> Int:
    """Index of the ':' ending a map key at depth 0, or -1."""
    var b = s.as_bytes()
    var n = len(b)
    if n == 0:
        return -1
    var i = 0
    if b[0] == 34 or b[0] == 39:
        var q = b[0]
        i = 1
        while i < n:
            if b[i] == 92 and q == 34:
                i += 2
                continue
            if b[i] == q:
                break
            i += 1
        i += 1
        if i < n and b[i] == 58 and (i + 1 == n or is_space(b[i + 1])):
            return i
        return -1
    if b[0] == 91 or b[0] == 123:
        return -1
    var depth = 0
    var q = UInt8(0)
    while i < n:
        var c = b[i]
        if q != 0:
            if c == q:
                q = 0
        elif (
            (c == 34 or c == 39)
            and i > 0
            and (
                is_space(b[i - 1]) or b[i - 1] == 40 or b[i - 1] == 91 or b[i - 1] == 44
            )
        ):
            q = c
        elif c == 40 or c == 91 or c == 123:
            depth += 1
        elif c == 41 or c == 93 or c == 125:
            depth -= 1
        elif c == 58 and depth <= 0 and (i + 1 == n or is_space(b[i + 1])):
            return i
        i += 1
    return -1


def _unescape_double(s: String, line: Int) raises -> String:
    var b = s.as_bytes()
    var out = List[UInt8]()
    var i = 0
    var n = len(b)
    while i < n:
        var c = b[i]
        if c != 92:
            out.append(c)
            i += 1
            continue
        i += 1
        if i >= n:
            raise Error(
                "line " + String(line) + ": dangling backslash in quoted string"
            )
        var e = b[i]
        i += 1
        if e == 110:
            out.append(10)
        elif e == 116:
            out.append(9)
        elif e == 114:
            out.append(13)
        elif e == 48:
            out.append(0)
        elif e == 34 or e == 92 or e == 47:
            out.append(e)
        elif e == 120 or e == 117 or e == 85:
            var cnt = 2 if e == 120 else (4 if e == 117 else 8)
            if i + cnt > n:
                raise Error(
                    "line "
                    + String(line)
                    + ": bad \\"
                    + String(chr(Int(e)))
                    + " escape"
                )
            var cp = 0
            for k in range(cnt):
                var h = b[i + k]
                var d = 0
                if h >= 48 and h <= 57:
                    d = Int(h) - 48
                elif h >= 97 and h <= 102:
                    d = Int(h) - 87
                elif h >= 65 and h <= 70:
                    d = Int(h) - 55
                else:
                    raise Error("line " + String(line) + ": bad hex digit in escape")
                cp = cp * 16 + d
            i += cnt
            # FUZZ-130: `chr` aborts the process on a surrogate or a value above
            # U+10FFFF, so a JSON body with "\ud83d\ude00" (a valid surrogate
            # pair) or a lone "\ud800" killed the collector. Join pairs; replace
            # anything that is not a scalar value with U+FFFD.
            if e == 117 and cp >= 0xD800 and cp < 0xDC00:
                if i + 6 <= n and b[i] == 92 and b[i + 1] == 117:
                    var lo = 0
                    var okh = True
                    for k in range(4):
                        var h = b[i + 2 + k]
                        if h >= 48 and h <= 57:
                            lo = lo * 16 + Int(h) - 48
                        elif h >= 97 and h <= 102:
                            lo = lo * 16 + Int(h) - 87
                        elif h >= 65 and h <= 70:
                            lo = lo * 16 + Int(h) - 55
                        else:
                            okh = False
                    if okh and lo >= 0xDC00 and lo < 0xE000:
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                        i += 6
            if (cp >= 0xD800 and cp < 0xE000) or cp > 0x10FFFF:
                cp = 0xFFFD
            for c2 in String(chr(cp)).as_bytes():
                out.append(c2)
        else:
            raise Error(
                "line " + String(line) + ": unknown escape \\" + String(chr(Int(e)))
            )
    return from_bytes(out)


struct _Parser(Movable):
    var lines: List[_Line]
    var pos: Int

    def __init__(out self, text: String) raises:
        self.lines = List[_Line]()
        self.pos = 0
        var raw_lines = split_on(text, 10)
        var started = False
        for k in range(len(raw_lines)):
            var raw = raw_lines[k]
            var rb = raw.as_bytes()
            if len(rb) > 0 and rb[len(rb) - 1] == 13:
                raw = sub(raw, 0, len(rb) - 1)
                rb = raw.as_bytes()
            var ind = 0
            while ind < len(rb) and rb[ind] == 32:
                ind += 1
            if ind < len(rb) and rb[ind] == 9:
                raise Error("line " + String(k + 1) + ": tab character in indentation")
            var t = trim(strip_comment(raw))
            if not started and t.byte_length() > 0:
                started = True
                if t == "---":
                    continue
                if starts_with(t, "%"):
                    continue
            if t == "---" or t == "...":
                raise Error(
                    "line " + String(k + 1) + ": multiple documents are not supported"
                )
            self.lines.append(_Line(ind, t, raw, k + 1))

    def skip_blank(mut self):
        while (
            self.pos < len(self.lines) and self.lines[self.pos].text.byte_length() == 0
        ):
            self.pos += 1

    def peek_indent(mut self) -> Int:
        """Indent of the next non-blank line, -1 at end."""
        self.skip_blank()
        if self.pos >= len(self.lines):
            return -1
        return self.lines[self.pos].indent

    def parse_block(mut self, indent: Int) raises -> Node:
        self.skip_blank()
        if self.pos >= len(self.lines):
            return Node()
        var t = self.lines[self.pos].text
        var no = self.lines[self.pos].no
        if t == "-" or starts_with(t, "- "):
            return self.parse_seq(self.lines[self.pos].indent)
        if _find_key_split(t) >= 0:
            return self.parse_map(self.lines[self.pos].indent)
        # a bare scalar document / value
        self.pos += 1
        return self.parse_value(t, no, indent - 1)

    def parse_seq(mut self, ind: Int) raises -> Node:
        var seq = Node(Node.SEQ, line=self.lines[self.pos].no)
        while True:
            self.skip_blank()
            if self.pos >= len(self.lines):
                break
            var l = self.lines[self.pos].copy()
            if l.indent < ind:
                break
            if l.indent > ind:
                raise Error("line " + String(l.no) + ": bad indentation in list")
            if not (l.text == "-" or starts_with(l.text, "- ")):
                break
            var rest = trim(sub(l.text, 1, l.text.byte_length()))
            if rest.byte_length() == 0:
                self.pos += 1
                var ni = self.peek_indent()
                if ni > ind:
                    seq.push(self.parse_block(ni))
                else:
                    seq.push(Node(Node.NULL, line=l.no))
                continue
            var lead = l.text.byte_length() - rest.byte_length()
            if _find_key_split(rest) >= 0 or rest == "-" or starts_with(rest, "- "):
                # `- key: v` : the map (or nested list) starts at the key column
                self.lines[self.pos].indent = ind + lead
                self.lines[self.pos].text = rest
                seq.push(self.parse_block(ind + lead))
            else:
                self.pos += 1
                seq.push(self.parse_value(rest, l.no, ind))
        return seq^

    def parse_map(mut self, ind: Int) raises -> Node:
        var m = Node(Node.MAP, line=self.lines[self.pos].no)
        while True:
            self.skip_blank()
            if self.pos >= len(self.lines):
                break
            var l = self.lines[self.pos].copy()
            if l.indent < ind:
                break
            if l.indent > ind:
                raise Error("line " + String(l.no) + ": bad indentation")
            var split = _find_key_split(l.text)
            if split < 0:
                if l.text == "-" or starts_with(l.text, "- "):
                    break
                raise Error(
                    "line "
                    + String(l.no)
                    + ": expected 'key: value', got '"
                    + l.text
                    + "'"
                )
            var key = trim(sub(l.text, 0, split))
            var kb = key.as_bytes()
            if len(kb) >= 2 and kb[0] == 34:
                key = _unescape_double(sub(key, 1, len(kb) - 1), l.no)
            elif len(kb) >= 2 and kb[0] == 39:
                key = sub(key, 1, len(kb) - 1)
            if m.find(key) >= 0:
                raise Error("line " + String(l.no) + ": duplicate key '" + key + "'")
            var rest = trim(sub(l.text, split + 1, l.text.byte_length()))
            self.pos += 1
            if rest.byte_length() == 0:
                var ni = self.peek_indent()
                if ni > ind:
                    m.put(key, self.parse_block(ni))
                elif (
                    ni == ind
                    and self.lines[self.pos].text.byte_length() > 0
                    and (
                        self.lines[self.pos].text == "-"
                        or starts_with(self.lines[self.pos].text, "- ")
                    )
                ):
                    m.put(key, self.parse_seq(ind))
                else:
                    m.put(key, Node(Node.NULL, line=l.no))
            elif (
                rest == "|"
                or rest == ">"
                or rest == "|-"
                or rest == ">-"
                or rest == "|+"
                or rest == ">+"
            ):
                m.put(key, self.parse_block_scalar(rest, ind, l.no))
            else:
                if (
                    starts_with(rest, "&")
                    or starts_with(rest, "*")
                    or starts_with(rest, "!")
                ):
                    raise Error(
                        "line "
                        + String(l.no)
                        + ": anchors, aliases and tags are not supported"
                    )
                m.put(key, self.parse_value(rest, l.no, ind))
        return m^

    def parse_block_scalar(mut self, header: String, ind: Int, no: Int) raises -> Node:
        var folded = starts_with(header, ">")
        var strip = find_at(header, "-") >= 0
        var parts = List[String]()
        var bind = -1
        while self.pos < len(self.lines):
            ref l = self.lines[self.pos]
            var blank = trim(l.raw).byte_length() == 0
            if not blank and l.indent <= ind:
                break
            if not blank and bind < 0:
                bind = l.indent
            if blank:
                parts.append("")
            else:
                parts.append(sub(l.raw, bind, l.raw.byte_length()))
            self.pos += 1
        while len(parts) > 0 and parts[len(parts) - 1].byte_length() == 0:
            _ = parts.pop()
        var out = String("")
        for i in range(len(parts)):
            if i > 0:
                out += " " if (
                    folded
                    and parts[i].byte_length() > 0
                    and parts[i - 1].byte_length() > 0
                ) else "\n"
            out += parts[i]
        if not strip and len(parts) > 0:
            out += "\n"
        return Node(Node.SCALAR, out, True, no)

    def _bracket_depth(self, s: String) -> Int:
        var b = s.as_bytes()
        var d = 0
        var q = UInt8(0)
        for i in range(len(b)):
            var c = b[i]
            if q != 0:
                if c == q:
                    q = 0
            elif c == 34 or c == 39:
                q = c
            elif c == 91 or c == 123:
                d += 1
            elif c == 93 or c == 125:
                d -= 1
        return d

    def parse_value(
        mut self, first: String, no: Int, parent_indent: Int
    ) raises -> Node:
        """A scalar or flow value starting with `first` (its line consumed);
        deeper-indented following lines continue it."""
        var text = first
        var b = text.as_bytes()
        if b[0] == 91 or b[0] == 123:
            while self._bracket_depth(text) > 0:
                self.skip_blank()
                if self.pos >= len(self.lines):
                    raise Error("line " + String(no) + ": unterminated flow collection")
                text += " " + self.lines[self.pos].text
                self.pos += 1
            var f = _Flow(text, no)
            var n = f.parse()
            f.skip_ws()
            if f.i < len(f.s):
                raise Error(
                    "line " + String(no) + ": unexpected text after flow collection"
                )
            return n^
        if b[0] == 34 or b[0] == 39:
            var q = b[0]
            while True:
                var close = self._closing_quote(text, q)
                if close >= 0:
                    var after = trim(sub(text, close + 1, text.byte_length()))
                    if after.byte_length() > 0:
                        raise Error(
                            "line "
                            + String(no)
                            + ": unexpected text after quoted string"
                        )
                    var inner = sub(text, 1, close)
                    if q == 34:
                        return Node(Node.SCALAR, _unescape_double(inner, no), True, no)
                    return Node(Node.SCALAR, self._single(inner), True, no)
                if self.pos >= len(self.lines):
                    raise Error("line " + String(no) + ": unterminated quoted string")
                text += " " + self.lines[self.pos].text
                self.pos += 1
        if b[0] == 38 or b[0] == 42 or b[0] == 33:
            raise Error(
                "line " + String(no) + ": anchors, aliases and tags are not supported"
            )
        # plain scalar with continuation lines
        while True:
            var ni = self.peek_indent()
            if ni > parent_indent and self.pos < len(self.lines):
                text += " " + self.lines[self.pos].text
                self.pos += 1
            else:
                break
        if text == "~" or text == "null":
            return Node(Node.NULL, line=no)
        return Node(Node.SCALAR, text, False, no)

    def _single(self, s: String) -> String:
        var out = List[UInt8]()
        var b = s.as_bytes()
        var i = 0
        while i < len(b):
            if b[i] == 39 and i + 1 < len(b) and b[i + 1] == 39:
                out.append(39)
                i += 2
            else:
                out.append(b[i])
                i += 1
        return from_bytes(out)

    def _closing_quote(self, s: String, q: UInt8) -> Int:
        var b = s.as_bytes()
        var i = 1
        while i < len(b):
            if q == 34 and b[i] == 92:
                i += 2
                continue
            if b[i] == q:
                if q == 39 and i + 1 < len(b) and b[i + 1] == 39:
                    i += 2
                    continue
                return i
            i += 1
        return -1


struct _Flow(Movable):
    var s: List[UInt8]
    var i: Int
    var no: Int
    var depth: Int  # nesting of [ and {; bounded so hostile input cannot overflow the stack

    def __init__(out self, text: String, no: Int):
        self.s = List[UInt8]()
        for c in text.as_bytes():
            self.s.append(c)
        self.i = 0
        self.no = no
        self.depth = 0

    def skip_ws(mut self):
        while self.i < len(self.s) and is_space(self.s[self.i]):
            self.i += 1

    def parse(mut self) raises -> Node:
        self.skip_ws()
        if self.i >= len(self.s):
            raise Error("line " + String(self.no) + ": empty flow value")
        var c = self.s[self.i]
        if c == 91:
            self.i += 1
            self.depth += 1
            if self.depth > 1000:
                raise Error("line " + String(self.no) + ": nesting too deep")
            var seq = Node(Node.SEQ, line=self.no)
            while True:
                self.skip_ws()
                if self.i >= len(self.s):
                    raise Error("line " + String(self.no) + ": unterminated [")
                if self.s[self.i] == 93:
                    self.i += 1
                    break
                var before = self.i
                seq.push(self.parse())
                if self.i == before:
                    # `[1}`: no progress would loop (and grow `seq`) forever
                    raise Error(
                        "line "
                        + String(self.no)
                        + ": unexpected '"
                        + String(chr(Int(self.s[self.i])))
                        + "' in a list"
                    )
                self.skip_ws()
                if self.i < len(self.s) and self.s[self.i] == 44:
                    self.i += 1
            self.depth -= 1
            return seq^
        if c == 123:
            self.i += 1
            self.depth += 1
            if self.depth > 1000:
                raise Error("line " + String(self.no) + ": nesting too deep")
            var m = Node(Node.MAP, line=self.no)
            while True:
                self.skip_ws()
                if self.i >= len(self.s):
                    raise Error("line " + String(self.no) + ": unterminated {")
                if self.s[self.i] == 125:
                    self.i += 1
                    break
                var k = self.parse_scalar(True)
                self.skip_ws()
                var v = Node(Node.NULL, line=self.no)
                if self.i < len(self.s) and self.s[self.i] == 58:
                    self.i += 1
                    self.skip_ws()
                    if (
                        self.i < len(self.s)
                        and self.s[self.i] != 44
                        and self.s[self.i] != 125
                    ):
                        v = self.parse()
                if m.find(k.text) >= 0:
                    raise Error(
                        "line " + String(self.no) + ": duplicate key '" + k.text + "'"
                    )
                m.put(k.text, v^)
                self.skip_ws()
                if self.i < len(self.s) and self.s[self.i] == 44:
                    self.i += 1
            self.depth -= 1
            return m^
        return self.parse_scalar(False)

    def parse_scalar(mut self, is_key: Bool) raises -> Node:
        self.skip_ws()
        var c = self.s[self.i]
        if c == 34 or c == 39:
            var j = self.i + 1
            var out = List[UInt8]()
            while j < len(self.s):
                if c == 34 and self.s[j] == 92 and j + 1 < len(self.s):
                    out.append(self.s[j])
                    out.append(self.s[j + 1])
                    j += 2
                    continue
                if self.s[j] == c:
                    if c == 39 and j + 1 < len(self.s) and self.s[j + 1] == 39:
                        out.append(39)
                        j += 2
                        continue
                    break
                out.append(self.s[j])
                j += 1
            if j >= len(self.s):
                raise Error("line " + String(self.no) + ": unterminated quoted string")
            self.i = j + 1
            var t = from_bytes(out)
            if c == 34:
                t = _unescape_double(t, self.no)
            return Node(Node.SCALAR, t, True, self.no)
        var start = self.i
        while self.i < len(self.s):
            var ch = self.s[self.i]
            if ch == 44 or ch == 93 or ch == 125:
                break
            if (
                is_key
                and ch == 58
                and (self.i + 1 >= len(self.s) or is_space(self.s[self.i + 1]))
            ):
                break
            if ch == 58 and not is_key and False:
                break
            self.i += 1
        var t = trim(from_bytes(List[UInt8](self.s[start : self.i])))
        if t == "~" or t == "null":
            return Node(Node.NULL, line=self.no)
        return Node(Node.SCALAR, t, False, self.no)


def parse_yaml(text: String, expand: Bool = True) raises -> Node:
    """Parse a YAML-subset document; `expand` applies `${env:...}` expansion."""
    var p = _Parser(text)
    var n = p.parse_block(0)
    p.skip_blank()
    if p.pos < len(p.lines):
        raise Error(
            "line "
            + String(p.lines[p.pos].no)
            + ": unexpected content '"
            + p.lines[p.pos].text
            + "'"
        )
    if expand:
        _expand_node(n)
    return n^


def parse_json(text: String) raises -> Node:
    """Parse a JSON document into a Node tree (numbers are unquoted scalars,
    strings quoted, `null` is NULL). Used for OTLP/JSON request bodies."""
    var f = _Flow(text, 1)
    var n = f.parse()
    f.skip_ws()
    if f.i < len(f.s):
        raise Error("json: unexpected text after the document")
    return n^
