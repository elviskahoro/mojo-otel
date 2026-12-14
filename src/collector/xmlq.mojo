"""XML for the OTTL XML converters (ParseXML, ParseSimplifiedXML, GetXML, InsertXML, RemoveXML,
ConvertAttributesToElementsXML, ConvertTextToElementsXML): a tokenizer that follows Go's encoding/xml
Decoder in strict mode, a tree builder that follows github.com/antchfx/xmlquery v1.5.2 (including its
level based placement of nodes), and xmlquery's OutputXML serializer. The XPath subset lives in xpath.mojo.

Differences from the real decoder: character sets other than UTF-8 (the real one converts through
golang.org/x/net/html/charset) are rejected, and non-ASCII name characters are not checked against the
XML name tables."""

from mojo_otel.collector.util import from_bytes, sub

comptime T_DOC = 0
comptime T_DECL = 1
comptime T_ELEM = 2
comptime T_TEXT = 3
comptime T_CDATA = 4
comptime T_COMMENT = 5
comptime T_ATTR = 6
comptime T_NOTATION = 7
comptime T_PI = 8

comptime K_EOF = 0
comptime K_START = 1
comptime K_END = 2
comptime K_CHARDATA = 3
comptime K_CDATA = 4
comptime K_COMMENT = 5
comptime K_PROCINST = 6
comptime K_DIRECTIVE = 7

comptime XML_URL = "http://www.w3.org/XML/1998/namespace"


struct XAttr(Copyable, Movable):
    var space: String
    var local: String
    var value: String
    var ns: String

    def __init__(
        out self, space: String, local: String, value: String, ns: String = ""
    ):
        self.space = space
        self.local = local
        self.value = value
        self.ns = ns


struct Tok(Copyable, Movable):
    var kind: Int
    var space: String
    var local: String
    var raw_prefix: String  # the prefix as written in the document (start tags)
    var attrs: List[XAttr]
    var text: String
    var target: String

    def __init__(out self, kind: Int):
        self.kind = kind
        self.space = ""
        self.local = ""
        self.raw_prefix = ""
        self.attrs = List[XAttr]()
        self.text = ""
        self.target = ""


def _is_name_byte(c: UInt8) -> Bool:
    return (
        (c >= 97 and c <= 122)
        or (c >= 65 and c <= 90)
        or (c >= 48 and c <= 57)
        or c == 95
        or c == 58
        or c == 45
        or c == 46
    )


def _name_start(c: UInt8) -> Bool:
    return (
        (c >= 97 and c <= 122)
        or (c >= 65 and c <= 90)
        or c == 95
        or c == 58
        or c >= 128
    )


def _in_char_range(r: Int) -> Bool:
    return (
        r == 9
        or r == 10
        or r == 13
        or (r >= 32 and r <= 0xD7FF)
        or (r >= 0xE000 and r <= 0xFFFD)
        or (r >= 0x10000 and r <= 0x10FFFF)
    )


def _utf8(r: Int, mut out: List[UInt8]):
    if r < 0x80:
        out.append(UInt8(r))
    elif r < 0x800:
        out.append(UInt8(0xC0 | (r >> 6)))
        out.append(UInt8(0x80 | (r & 0x3F)))
    elif r < 0x10000:
        out.append(UInt8(0xE0 | (r >> 12)))
        out.append(UInt8(0x80 | ((r >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (r & 0x3F)))
    else:
        out.append(UInt8(0xF0 | (r >> 18)))
        out.append(UInt8(0x80 | ((r >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((r >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (r & 0x3F)))


struct NsBind(Copyable, Movable):
    var prefix: String
    var uri: String

    def __init__(out self, prefix: String, uri: String):
        self.prefix = prefix
        self.uri = uri


struct Decoder(Movable):
    var b: List[UInt8]
    var pos: Int
    var need_close: Bool
    var to_close_space: String
    var to_close_local: String
    var stack_space: List[String]
    var stack_local: List[String]
    var stack_nsn: List[Int]  # number of namespace bindings pushed by each open element
    var ns: List[NsBind]  # innermost last

    def __init__(out self, text: String):
        self.b = List[UInt8]()
        for c in text.as_bytes():
            self.b.append(c)
        self.pos = 0
        self.need_close = False
        self.to_close_space = ""
        self.to_close_local = ""
        self.stack_space = List[String]()
        self.stack_local = List[String]()
        self.stack_nsn = List[Int]()
        self.ns = List[NsBind]()

    def input_offset(self) -> Int:
        return self.pos

    def depth(self) -> Int:
        return len(self.stack_local)

    def _getc(mut self) -> Int:
        if self.pos >= len(self.b):
            return -1
        var c = Int(self.b[self.pos])
        self.pos += 1
        return c

    def _mustgetc(mut self) raises -> Int:
        var c = self._getc()
        if c < 0:
            raise Error("XML syntax error: unexpected EOF")
        return c

    def _ungetc(mut self):
        self.pos -= 1

    def _space(mut self):
        while self.pos < len(self.b):
            var c = self.b[self.pos]
            if c == 32 or c == 13 or c == 10 or c == 9:
                self.pos += 1
            else:
                break

    def _read_name(mut self) -> Optional[String]:
        if self.pos >= len(self.b):
            return None
        var c = self.b[self.pos]
        if c < 128 and not _name_start(c):
            return None
        var st = self.pos
        while self.pos < len(self.b) and (
            _is_name_byte(self.b[self.pos]) or self.b[self.pos] >= 128
        ):
            self.pos += 1
        var s = String(from_utf8_lossy=Span(self.b)[st : self.pos])
        var sb = s.as_bytes()
        if len(sb) == 0 or not _name_start(sb[0]):
            return None
        return s

    def _nsname(mut self) -> Optional[Tuple[String, String]]:
        var n = self._read_name()
        if not n:
            return None
        var s = n.value()
        var sb = s.as_bytes()
        var colons = 0
        var at = -1
        for i in range(len(sb)):
            if sb[i] == 58:
                colons += 1
                if at < 0:
                    at = i
        if colons > 1:
            return None
        if colons == 0 or at == 0 or at == len(sb) - 1:
            return (String(""), s)
        return (sub(s, 0, at), sub(s, at + 1, len(sb)))

    def _text(mut self, quote: Int, cdata: Bool) raises -> String:
        var out = List[UInt8]()
        var b0 = 0
        var b1 = 0
        var trunc = 0
        while True:
            var c = self._getc()
            if c < 0:
                if cdata:
                    raise Error("XML syntax error: unexpected EOF in CDATA section")
                break
            if quote < 0 and b0 == 93 and b1 == 93 and c == 62:
                if cdata:
                    trunc = 2
                    break
                raise Error("XML syntax error: unescaped ]]> not in CDATA section")
            if c == 60 and not cdata:
                if quote >= 0:
                    raise Error("XML syntax error: unescaped < inside quoted string")
                self._ungetc()
                break
            if quote >= 0 and c == quote:
                break
            if c == 38 and not cdata:
                var st = self.pos
                var c2 = self._mustgetc()
                var done = False
                var rep = List[UInt8]()
                if c2 == 35:  # numeric
                    var c3 = self._mustgetc()
                    var base = 10
                    if c3 == 120:
                        base = 16
                        c3 = self._mustgetc()
                    var digs = List[UInt8]()
                    while (c3 >= 48 and c3 <= 57) or (
                        base == 16
                        and ((c3 >= 97 and c3 <= 102) or (c3 >= 65 and c3 <= 70))
                    ):
                        digs.append(UInt8(c3))
                        c3 = self._mustgetc()
                    if c3 != 59:
                        raise Error(
                            "XML syntax error: invalid character entity (no semicolon)"
                        )
                    if len(digs) == 0 or len(digs) > 8:
                        raise Error("XML syntax error: invalid character entity")
                    var v = 0
                    for d in digs:
                        var dv = Int(d) - 48
                        if d >= 97:
                            dv = Int(d) - 87
                        elif d >= 65:
                            dv = Int(d) - 55
                        v = v * base + dv
                    if v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF):
                        raise Error("XML syntax error: invalid character entity")
                    if not _in_char_range(v):
                        raise Error("XML syntax error: illegal character code")
                    _utf8(v, rep)
                    done = True
                else:
                    self._ungetc()
                    var nm = self._read_name()
                    if not nm:
                        raise Error("XML syntax error: invalid character entity")
                    var c3 = self._mustgetc()
                    if c3 != 59:
                        raise Error(
                            "XML syntax error: invalid character entity (no semicolon)"
                        )
                    var name = nm.value()
                    if name == "lt":
                        rep.append(60)
                    elif name == "gt":
                        rep.append(62)
                    elif name == "amp":
                        rep.append(38)
                    elif name == "apos":
                        rep.append(39)
                    elif name == "quot":
                        rep.append(34)
                    else:
                        raise Error(
                            "XML syntax error: invalid character entity &" + name + ";"
                        )
                    done = True
                for r in rep:
                    out.append(r)
                b0 = 0
                b1 = 0
                _ = st
                _ = done
                continue
            if c == 13:
                out.append(10)
            elif b1 == 13 and c == 10:
                pass
            else:
                out.append(UInt8(c))
            b0 = b1
            b1 = c
        var data = out.copy()
        if trunc > 0:
            data = List[UInt8]()
            for i in range(len(out) - trunc):
                data.append(out[i])
        # every rune must be valid UTF-8 and an allowed XML character
        var i = 0
        var n = len(data)
        while i < n:
            var c0 = Int(data[i])
            var size = 1
            var r = c0
            if c0 >= 0xF0:
                size = 4
                r = c0 & 0x07
            elif c0 >= 0xE0:
                size = 3
                r = c0 & 0x0F
            elif c0 >= 0xC0:
                size = 2
                r = c0 & 0x1F
            elif c0 >= 0x80:
                raise Error("XML syntax error: invalid UTF-8")
            if i + size > n:
                raise Error("XML syntax error: invalid UTF-8")
            for k in range(1, size):
                var cc = Int(data[i + k])
                if (cc & 0xC0) != 0x80:
                    raise Error("XML syntax error: invalid UTF-8")
                r = (r << 6) | (cc & 0x3F)
            if (
                size == 2
                and r < 0x80
                or size == 3
                and r < 0x800
                or size == 4
                and r < 0x10000
                or r > 0x10FFFF
                or (r >= 0xD800 and r <= 0xDFFF)
            ):
                raise Error("XML syntax error: invalid UTF-8")
            if not _in_char_range(r):
                raise Error("XML syntax error: illegal character code")
            i += size
        return from_bytes(data)

    def _proc_inst_param(self, param: String, s: String) -> String:
        var at = -1
        var sb = s.as_bytes()
        var pb = param.as_bytes()
        for i in range(len(sb) - len(pb) + 1):
            var ok = True
            for k in range(len(pb)):
                if sb[i + k] != pb[k]:
                    ok = False
                    break
            if ok:
                at = i
                break
        if at < 0:
            return ""
        var j = at + len(pb)
        while j < len(sb) and (sb[j] == 32 or (sb[j] >= 9 and sb[j] <= 13)):
            j += 1
        if j >= len(sb) or sb[j] != 61:
            return ""
        j += 1
        while j < len(sb) and (sb[j] == 32 or (sb[j] >= 9 and sb[j] <= 13)):
            j += 1
        if j >= len(sb) or (sb[j] != 39 and sb[j] != 34):
            return ""
        var q = sb[j]
        var e = j + 1
        while e < len(sb) and sb[e] != q:
            e += 1
        if e >= len(sb):
            return ""
        return sub(s, j + 1, e)

    def _raw_token(mut self) raises -> Tok:
        if self.need_close:
            self.need_close = False
            var t = Tok(K_END)
            t.space = self.to_close_space
            t.local = self.to_close_local
            return t^
        var c = self._getc()
        if c < 0:
            return Tok(K_EOF)
        if c != 60:
            self._ungetc()
            var t = Tok(K_CHARDATA)
            t.text = self._text(-1, False)
            return t^
        c = self._mustgetc()
        if c == 47:  # </
            var nm = self._nsname()
            if not nm:
                raise Error("XML syntax error: expected element name after </")
            self._space()
            var c2 = self._mustgetc()
            if c2 != 62:
                raise Error("XML syntax error: invalid characters between </ and >")
            var t = Tok(K_END)
            t.space = nm.value()[0]
            t.local = nm.value()[1]
            return t^
        if c == 63:  # <?
            var nm = self._read_name()
            if not nm:
                raise Error("XML syntax error: expected target name after <?")
            self._space()
            var data = List[UInt8]()
            var prev = 0
            while True:
                var c2 = self._mustgetc()
                data.append(UInt8(c2))
                if prev == 63 and c2 == 62:
                    break
                prev = c2
            var content = String(from_utf8_lossy=Span(data)[: len(data) - 2])
            if nm.value() == "xml":
                var ver = self._proc_inst_param("version", content)
                if ver != "" and ver != "1.0":
                    raise Error(
                        "xml: unsupported version: "
                        + ver
                        + "; only version 1.0 is supported"
                    )
                var enc = self._proc_inst_param("encoding", content)
                if enc != "" and enc != "utf-8" and enc != "UTF-8":
                    var low = String("")
                    for ch in enc.as_bytes():
                        low += chr(Int(ch) + 32) if ch >= 65 and ch <= 90 else chr(
                            Int(ch)
                        )
                    if low != "utf-8":
                        raise Error(
                            'xml: encoding "'
                            + enc
                            + '" declared but Decoder.CharsetReader is nil'
                        )
            var t = Tok(K_PROCINST)
            t.target = nm.value()
            t.text = content
            return t^
        if c == 33:  # <!
            var c2 = self._mustgetc()
            if c2 == 45:
                var c3 = self._mustgetc()
                if c3 != 45:
                    raise Error(
                        "XML syntax error: invalid sequence <!- not part of <!--"
                    )
                var data = List[UInt8]()
                var b0 = 0
                var b1 = 0
                while True:
                    var c4 = self._mustgetc()
                    data.append(UInt8(c4))
                    if b0 == 45 and b1 == 45:
                        if c4 != 62:
                            raise Error(
                                'XML syntax error: invalid sequence "--" not allowed in'
                                " comments"
                            )
                        break
                    b0 = b1
                    b1 = c4
                var t = Tok(K_COMMENT)
                t.text = String(from_utf8_lossy=Span(data)[: len(data) - 3])
                return t^
            if c2 == 91:
                var want = String("CDATA[")
                var wb = want.as_bytes()
                for i in range(6):
                    var c3 = self._mustgetc()
                    if c3 != Int(wb[i]):
                        raise Error("XML syntax error: invalid <![ sequence")
                var t = Tok(K_CDATA)
                t.text = self._text(-1, True)
                return t^
            var data = List[UInt8]()
            data.append(UInt8(c2))
            var inquote = 0
            var depth = 0
            while True:
                var c3 = self._mustgetc()
                if inquote == 0 and c3 == 62 and depth == 0:
                    break
                if c3 == inquote:
                    inquote = 0
                elif inquote != 0:
                    pass
                elif c3 == 39 or c3 == 34:
                    inquote = c3
                elif c3 == 62:
                    depth -= 1
                elif c3 == 60:
                    # a comment inside the directive is replaced by a space
                    var is_comment = (
                        self.pos + 2 < len(self.b)
                        and self.b[self.pos] == 33
                        and self.b[self.pos + 1] == 45
                        and self.b[self.pos + 2] == 45
                    )
                    if is_comment:
                        self.pos += 3
                        var b0 = 0
                        var b1 = 0
                        while True:
                            var c4 = self._mustgetc()
                            if b0 == 45 and b1 == 45 and c4 == 62:
                                break
                            b0 = b1
                            b1 = c4
                        data.append(32)
                        continue
                    depth += 1
                data.append(UInt8(c3))
            var t = Tok(K_DIRECTIVE)
            t.text = from_bytes(data)
            return t^
        # start element
        self._ungetc()
        var nm = self._nsname()
        if not nm:
            raise Error("XML syntax error: expected element name after <")
        var t = Tok(K_START)
        t.raw_prefix = nm.value()[0]
        t.space = nm.value()[0]
        t.local = nm.value()[1]
        var empty = False
        while True:
            self._space()
            var c2 = self._mustgetc()
            if c2 == 47:
                empty = True
                var c3 = self._mustgetc()
                if c3 != 62:
                    raise Error("XML syntax error: expected /> in element")
                break
            if c2 == 62:
                break
            self._ungetc()
            var an = self._nsname()
            if not an:
                raise Error("XML syntax error: expected attribute name in element")
            self._space()
            var c3 = self._mustgetc()
            if c3 != 61:
                raise Error("XML syntax error: attribute name without = in element")
            self._space()
            var q = self._mustgetc()
            if q != 34 and q != 39:
                raise Error(
                    "XML syntax error: unquoted or missing attribute value in element"
                )
            var v = self._text(q, False)
            t.attrs.append(XAttr(an.value()[0], an.value()[1], v))
        if empty:
            self.need_close = True
            self.to_close_space = t.space
            self.to_close_local = t.local
        return t^

    def _lookup_ns(self, prefix: String) -> Optional[String]:
        var i = len(self.ns) - 1
        while i >= 0:
            if self.ns[i].prefix == prefix:
                return self.ns[i].uri
            i -= 1
        return None

    def _translate(self, mut space: String, local: String, is_element: Bool):
        if space == "xmlns":
            return
        if space == "" and not is_element:
            return
        if space == "xml":
            space = XML_URL
            return
        if space == "" and local == "xmlns":
            return
        var v = self._lookup_ns(space)
        if v:
            space = v.value()

    def token(mut self) raises -> Tok:
        var t = self._raw_token()
        if t.kind == K_EOF:
            if len(self.stack_local) > 0:
                raise Error("XML syntax error: unexpected EOF")
            return t^
        if t.kind == K_START:
            var pushed = 0
            for i in range(len(t.attrs)):
                if t.attrs[i].space == "xmlns":
                    self.ns.append(NsBind(t.attrs[i].local, t.attrs[i].value))
                    pushed += 1
                if t.attrs[i].space == "" and t.attrs[i].local == "xmlns":
                    self.ns.append(NsBind("", t.attrs[i].value))
                    pushed += 1
            self.stack_space.append(t.space)
            self.stack_local.append(t.local)
            self.stack_nsn.append(pushed)
            self._translate(t.space, t.local, True)
            for i in range(len(t.attrs)):
                self._translate(t.attrs[i].space, t.attrs[i].local, False)
        elif t.kind == K_END:
            if len(self.stack_local) == 0:
                raise Error(
                    "XML syntax error: unexpected end element </" + t.local + ">"
                )
            var top = len(self.stack_local) - 1
            if self.stack_local[top] != t.local:
                raise Error(
                    "XML syntax error: element <"
                    + self.stack_local[top]
                    + "> closed by </"
                    + t.local
                    + ">"
                )
            if self.stack_space[top] != t.space:
                raise Error(
                    "XML syntax error: element <"
                    + self.stack_local[top]
                    + "> in space "
                    + self.stack_space[top]
                    + " closed by </"
                    + t.local
                    + "> in space "
                    + t.space
                )
            self._translate(t.space, t.local, True)
            var n = self.stack_nsn[top]
            for _ in range(n):
                _ = self.ns.pop()
            _ = self.stack_local.pop()
            _ = self.stack_space.pop()
            _ = self.stack_nsn.pop()
        return t^


# ---------------------------------------------------------------- tree (xmlquery)


struct XTree(Copyable, Movable):
    var typ: List[Int]
    var data: List[String]
    var prefix: List[String]
    var ns: List[String]
    var attrs: List[List[XAttr]]
    var inst: List[String]
    var parent: List[Int]
    var first: List[Int]
    var last: List[Int]
    var nxt: List[Int]
    var prv: List[Int]
    var level: List[Int]

    def __init__(out self):
        self.typ = List[Int]()
        self.data = List[String]()
        self.prefix = List[String]()
        self.ns = List[String]()
        self.attrs = List[List[XAttr]]()
        self.inst = List[String]()
        self.parent = List[Int]()
        self.first = List[Int]()
        self.last = List[Int]()
        self.nxt = List[Int]()
        self.prv = List[Int]()
        self.level = List[Int]()

    def new_node(mut self, typ: Int, data: String, level: Int = 0) -> Int:
        self.typ.append(typ)
        self.data.append(data)
        self.prefix.append("")
        self.ns.append("")
        self.attrs.append(List[XAttr]())
        self.inst.append("")
        self.parent.append(-1)
        self.first.append(-1)
        self.last.append(-1)
        self.nxt.append(-1)
        self.prv.append(-1)
        self.level.append(level)
        return len(self.typ) - 1

    def add_child(mut self, parent: Int, n: Int):
        self.parent[n] = parent
        self.nxt[n] = -1
        if self.first[parent] == -1:
            self.first[parent] = n
            self.prv[n] = -1
        else:
            self.nxt[self.last[parent]] = n
            self.prv[n] = self.last[parent]
        self.last[parent] = n

    def add_sibling(mut self, sibling0: Int, n: Int):
        var sibling = sibling0
        var t = self.nxt[sibling]
        while t != -1:
            sibling = t
            t = self.nxt[t]
        self.parent[n] = self.parent[sibling]
        self.nxt[sibling] = n
        self.prv[n] = sibling
        self.nxt[n] = -1
        if self.parent[sibling] != -1:
            self.last[self.parent[sibling]] = n

    def remove_from_tree(mut self, n: Int):
        var p = self.parent[n]
        if p == -1:
            return
        if self.first[p] == n:
            if self.last[p] == n:
                self.first[p] = -1
                self.last[p] = -1
            else:
                self.first[p] = self.nxt[n]
                self.prv[self.nxt[n]] = -1
        else:
            if self.last[p] == n:
                self.last[p] = self.prv[n]
                self.nxt[self.prv[n]] = -1
            else:
                self.nxt[self.prv[n]] = self.nxt[n]
                self.prv[self.nxt[n]] = self.prv[n]
        self.parent[n] = -1
        self.prv[n] = -1
        self.nxt[n] = -1

    def inner_text(self, n: Int) -> String:
        var out = String("")
        self._inner(n, out)
        return out^

    def _inner(self, n: Int, mut out: String):
        var t = self.typ[n]
        if t == T_TEXT or t == T_CDATA:
            out += self.data[n]
        elif t == T_COMMENT:
            return
        else:
            var c = self.first[n]
            while c != -1:
                self._inner(c, out)
                c = self.nxt[c]

    def remove_attr(mut self, n: Int, key: String):
        var space = String("")
        var local = key
        var kb = key.as_bytes()
        for i in range(len(kb)):
            if kb[i] == 58 and i > 0:
                space = sub(key, 0, i)
                local = sub(key, i + 1, len(kb))
                break
        var na = List[XAttr]()
        var removed = False
        for i in range(len(self.attrs[n])):
            if (
                (not removed)
                and self.attrs[n][i].space == space
                and self.attrs[n][i].local == local
            ):
                removed = True
                continue
            na.append(self.attrs[n][i].copy())
        self.attrs[n] = na^

    def select_attr(self, n: Int, space: String, local: String) -> String:
        for i in range(len(self.attrs[n])):
            if self.attrs[n][i].space == space and self.attrs[n][i].local == local:
                return self.attrs[n][i].value
        return ""


comptime XML_OUTPUT_MAX = 16 * 1024 * 1024  # SEC-104
comptime XML_MAX_PREFIXES = 1024  # SEC-105


struct _Prefix(Copyable, Movable):
    var uri: String
    var name: String
    var level: Int

    def __init__(out self, uri: String, name: String, level: Int):
        self.uri = uri
        self.name = name
        self.level = level


def _find_prefix(ps: List[_Prefix], uri: String) -> Int:
    for i in range(len(ps)):
        if ps[i].uri == uri:
            return i
    return -1


def _set_prefix(mut ps: List[_Prefix], uri: String, name: String, level: Int):
    var i = _find_prefix(ps, uri)
    if i >= 0:
        ps[i] = _Prefix(uri, name, level)
    else:
        ps.append(_Prefix(uri, name, level))


def _place(mut t: XTree, mut prev: Int, node: Int, level: Int):
    """xmlquery's placement of a node by level relative to the previous node."""
    if level == t.level[prev]:
        t.add_sibling(prev, node)
    elif level > t.level[prev]:
        t.add_child(prev, node)
    else:
        var i = t.level[prev] - level
        while i > 1:
            prev = t.parent[prev]
            i -= 1
        t.add_sibling(t.parent[prev], node)


def _split_spaces(s: String) -> List[String]:
    var out = List[String]()
    var b = s.as_bytes()
    var st = 0
    for i in range(len(b)):
        if b[i] == 32:
            out.append(sub(s, st, i))
            st = i + 1
    out.append(sub(s, st, len(b)))
    return out^


def _trim_space(s: String) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and (b[lo] == 32 or (b[lo] >= 9 and b[lo] <= 13)):
        lo += 1
    while hi > lo and (b[hi - 1] == 32 or (b[hi - 1] >= 9 and b[hi - 1] <= 13)):
        hi -= 1
    return sub(s, lo, hi)


def _trim_quotes(s: String) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and (b[lo] == 34 or b[lo] == 39):
        lo += 1
    while hi > lo and (b[hi - 1] == 34 or b[hi - 1] == 39):
        hi -= 1
    return sub(s, lo, hi)


def xml_parse_tree(text: String) raises -> XTree:
    """xmlquery.Parse; the document node is node 0."""
    var t = XTree()
    var doc = t.new_node(T_DOC, "")
    var dec = Decoder(text)
    var prev = doc
    var level = 0
    var ps = List[_Prefix]()
    ps.append(_Prefix(XML_URL, "xml", 0))
    while True:
        var tok = dec.token()
        if tok.kind == K_EOF:
            break
        if tok.kind == K_START:
            if level == 0:
                var d = t.new_node(T_DECL, "xml", 1)
                t.attrs[d].append(XAttr("", "version", "1.0"))
                t.add_child(prev, d)
                level = 1
                prev = d
            for i in range(len(tok.attrs)):
                if tok.attrs[i].local == "xmlns" and tok.attrs[i].space == "":
                    var pi = _find_prefix(ps, tok.attrs[i].value)
                    if pi < 0 or ps[pi].level >= level:
                        _set_prefix(ps, tok.attrs[i].value, "", level)
                elif tok.attrs[i].space == "xmlns":
                    if len(ps) >= XML_MAX_PREFIXES:
                        raise Error(
                            "xmlquery: too many namespace declarations (max "
                            + String(XML_MAX_PREFIXES)
                            + ")"
                        )
                    _set_prefix(ps, tok.attrs[i].value, tok.attrs[i].local, level)
            if tok.space != "":
                if _find_prefix(ps, tok.space) < 0:
                    raise Error(
                        "xmlquery: invalid XML document, namespace "
                        + tok.space
                        + " is missing"
                    )
            var node = t.new_node(T_ELEM, tok.local, level)
            t.ns[node] = tok.space
            for i in range(len(tok.attrs)):
                var sp = tok.attrs[i].space
                var pi = _find_prefix(ps, sp)
                if pi >= 0:
                    sp = ps[pi].name
                t.attrs[node].append(
                    XAttr(
                        sp, tok.attrs[i].local, tok.attrs[i].value, tok.attrs[i].space
                    )
                )
            _place(t, prev, node, level)
            if tok.space != "":
                var pi = _find_prefix(ps, tok.space)
                if pi >= 0 and ps[pi].name != "" and tok.raw_prefix == ps[pi].name:
                    t.prefix[node] = ps[pi].name
            prev = node
            level += 1
        elif tok.kind == K_END:
            level -= 1
        elif tok.kind == K_CHARDATA or tok.kind == K_CDATA:
            var node = t.new_node(
                T_CDATA if tok.kind == K_CDATA else T_TEXT, tok.text, level
            )
            _place(t, prev, node, level)
        elif tok.kind == K_COMMENT:
            var node = t.new_node(T_COMMENT, tok.text, level)
            _place(t, prev, node, level)
        elif tok.kind == K_PROCINST:
            var lv = level
            if t.typ[prev] == T_DOC:
                lv = level + 1
            var node = t.new_node(T_DECL, tok.target, lv)
            for pair in _split_spaces(tok.text):
                var p = _trim_space(pair)
                var pb = p.as_bytes()
                var eq = -1
                for k in range(len(pb)):
                    if pb[k] == 61:
                        eq = k
                        break
                if eq > 0:
                    var key = sub(p, 0, eq)
                    var dup = False
                    for q in range(len(t.attrs[node])):
                        if (
                            t.attrs[node][q].space == ""
                            and t.attrs[node][q].local == key
                        ):
                            dup = True
                    if not dup:
                        t.attrs[node].append(
                            XAttr("", key, _trim_quotes(sub(p, eq + 1, len(pb))))
                        )
            if tok.target != "xml":
                t.typ[node] = T_PI
                t.data[node] = tok.target
                t.inst[node] = _trim_space(tok.text)
            _place(t, prev, node, lv)
            prev = node
            level = lv
        elif tok.kind == K_DIRECTIVE:
            var node = t.new_node(T_NOTATION, tok.text, level)
            _place(t, prev, node, level)
    # the document must hold at least one element (node 0 and its sibling chain)
    var valid = False
    var d = doc
    while d != -1:
        var c = t.first[d]
        while c != -1:
            if t.typ[c] == T_ELEM:
                valid = True
            c = t.nxt[c]
        d = t.nxt[d]
    if not valid:
        raise Error("xmlquery: invalid XML document")
    return t^


def _escape(s: String) -> String:
    """html.EscapeString on bytes (multi-byte sequences are copied through)."""
    var out = List[UInt8]()
    for c in s.as_bytes():
        if c == 60:
            for x in String("&lt;").as_bytes():
                out.append(x)
        elif c == 62:
            for x in String("&gt;").as_bytes():
                out.append(x)
        elif c == 38:
            for x in String("&amp;").as_bytes():
                out.append(x)
        elif c == 39:
            for x in String("&#39;").as_bytes():
                out.append(x)
        elif c == 34:
            for x in String("&#34;").as_bytes():
                out.append(x)
        else:
            out.append(c)
    return from_bytes(out)


def _output(t: XTree, n: Int, preserve0: Bool, mut out: String):
    var preserve = preserve0
    var sp = t.select_attr(n, "xml", "space")
    if sp == "preserve":
        preserve = True
    elif sp == "default":
        preserve = False
    if out.byte_length() > XML_OUTPUT_MAX:
        return  # SEC-104: stop serialising once over the cap
    var ty = t.typ[n]
    if ty == T_TEXT:
        out += _escape(t.data[n] if preserve else _trim_space(t.data[n]))
        return
    if ty == T_CDATA:
        out += "<![CDATA[" + t.data[n] + "]]>"
        return
    if ty == T_COMMENT:
        out += "<!--" + t.data[n] + "-->"
        return
    if ty == T_NOTATION:
        out += "<!" + t.data[n] + ">"
        return
    if ty == T_PI:
        if t.inst[n].byte_length() > 0:
            out += "<?" + t.data[n] + " " + t.inst[n] + "?>"
        else:
            out += "<?" + t.data[n] + "?>"
        return
    if ty == T_DECL:
        out += "<?" + t.data[n]
    else:
        if t.prefix[n] == "":
            out += "<" + t.data[n]
        else:
            out += "<" + t.prefix[n] + ":" + t.data[n]
    for i in range(len(t.attrs[n])):
        ref a = t.attrs[n][i]
        if a.space != "":
            out += " " + a.space + ":" + a.local + "="
        else:
            out += " " + a.local + "="
        out += '"' + _escape(a.value) + '"'
    if ty == T_DECL:
        out += "?>"
    else:
        out += ">"
    var c = t.first[n]
    while c != -1:
        _output(t, c, preserve, out)
        c = t.nxt[c]
    if ty != T_DECL:
        if t.prefix[n] == "":
            out += "</" + t.data[n] + ">"
        else:
            out += "</" + t.prefix[n] + ":" + t.data[n] + ">"


def xml_output(t: XTree, n: Int) -> String:
    """n.OutputXML(false): the children of n."""
    var out = String("")
    var preserve = True
    var sp = t.select_attr(n, "xml", "space")
    if sp == "preserve":
        preserve = True
    elif sp == "default":
        preserve = False
    var c = t.first[n]
    while c != -1:
        _output(t, c, preserve, out)
        c = t.nxt[c]
    return out^
