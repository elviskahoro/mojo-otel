"""Small backtracking regex engine for OTTL `IsMatch` / `ExtractPatterns` and
the filter processor (COL-060..COL-069).

Supported syntax (a subset of Python `re` / Go RE2): literals, `.`, classes
`[a-z0-9_]` / `[^...]` with ranges and `\\d \\w \\s \\D \\W \\S` escapes, escapes
`\\d \\D \\w \\W \\s \\S \\b \\B \\A \\z \\Z \\n \\t \\r \\f \\v \\xHH` and escaped
punctuation, groups `( )`, `(?: )`, `(?P<name> )`, `(?<name> )`, alternation
`|`, quantifiers `* + ? {n} {n,} {n,m} {,m}` with lazy `?` forms, anchors `^ $`
(`$` also matches before a final newline, as Python), and the global flags
`(?i)`, `(?s)`, `(?m)` anywhere (they apply to the whole pattern).
Unsupported (compile error): backreferences, lookaround, scoped flags,
possessive quantifiers, POSIX classes.

Matching is a leftmost-first (Perl/Python) backtracking VM over UTF-8 code
points with failure memoisation on split points, so a search is
O(program * input) and cannot loop forever on `(a*)*`. Case folding is ASCII.
"""

from mojo_otel.collector.util import from_bytes, sub


comptime _CHAR = 0
comptime _ANY = 1
comptime _CLASS = 2
comptime _SPLIT = 3
comptime _JMP = 4
comptime _SAVE = 5
comptime _BOL = 6
comptime _EOL = 7
comptime _WB = 8
comptime _NWB = 9
comptime _MATCH = 10
comptime _BOT = 11  # \A
comptime _EOT = 12  # \z (very end)
comptime _EOTN = 13  # \Z: end or before final newline (same as $ without m)

# AST kinds
comptime _N_EMPTY = 0
comptime _N_CHAR = 1
comptime _N_ANY = 2
comptime _N_CLASS = 3
comptime _N_CAT = 4
comptime _N_ALT = 5
comptime _N_REP = 6
comptime _N_GROUP = 7
comptime _N_ASSERT = 8  # a = instruction op

comptime _MAX_PROG = 200000


def decode_cp(b: Span[UInt8, _], i: Int) -> Tuple[Int, Int]:
    """(code point, byte length) at `i`; invalid bytes decode as themselves."""
    var n = len(b)
    var c = Int(b[i])
    if c < 0x80:
        return (c, 1)
    if c >= 0xC2 and c < 0xE0 and i + 1 < n and (Int(b[i + 1]) & 0xC0) == 0x80:
        return (((c & 0x1F) << 6) | (Int(b[i + 1]) & 0x3F), 2)
    if c >= 0xE0 and c < 0xF0 and i + 2 < n and (Int(b[i + 1]) & 0xC0) == 0x80 and (Int(b[i + 2]) & 0xC0) == 0x80:
        return (((c & 0x0F) << 12) | ((Int(b[i + 1]) & 0x3F) << 6) | (Int(b[i + 2]) & 0x3F), 3)
    if c >= 0xF0 and c < 0xF5 and i + 3 < n and (Int(b[i + 1]) & 0xC0) == 0x80 and (Int(b[i + 2]) & 0xC0) == 0x80 and (Int(b[i + 3]) & 0xC0) == 0x80:
        return (
            ((c & 0x07) << 18) | ((Int(b[i + 1]) & 0x3F) << 12) | ((Int(b[i + 2]) & 0x3F) << 6) | (Int(b[i + 3]) & 0x3F),
            4,
        )
    return (c, 1)


def _is_word(cp: Int) -> Bool:
    return (cp >= 48 and cp <= 57) or (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122) or cp == 95 or cp >= 128


def _fold(cp: Int) -> Int:
    if cp >= 65 and cp <= 90:
        return cp + 32
    return cp


struct Regex(Movable):
    var pattern: String
    var icase: Bool
    var dotall: Bool
    var multiline: Bool
    # AST
    var nk: List[Int]
    var na: List[Int]
    var nb: List[Int]
    var nc: List[Int]
    var kids: List[List[Int]]
    # classes
    var cls_lo: List[Int]
    var cls_hi: List[Int]
    var cls_start: List[Int]
    var cls_end: List[Int]
    var cls_neg: List[Bool]
    # parser state
    var src: List[UInt8]
    var p: Int
    var ngroups: Int
    var names: List[String]  # index = group number (0 = whole match)
    # program
    var op: List[Int]
    var xa: List[Int]
    var xb: List[Int]
    var split_id: List[Int]
    var nsplit: Int
    # match results
    var caps: List[Int]

    def __init__(out self, pattern: String) raises:
        self.pattern = pattern
        self.icase = False
        self.dotall = False
        self.multiline = False
        self.nk = List[Int]()
        self.na = List[Int]()
        self.nb = List[Int]()
        self.nc = List[Int]()
        self.kids = List[List[Int]]()
        self.cls_lo = List[Int]()
        self.cls_hi = List[Int]()
        self.cls_start = List[Int]()
        self.cls_end = List[Int]()
        self.cls_neg = List[Bool]()
        self.src = List[UInt8]()
        for c in pattern.as_bytes():
            self.src.append(c)
        self.p = 0
        self.ngroups = 0
        self.names = List[String]()
        self.names.append("")
        self.op = List[Int]()
        self.xa = List[Int]()
        self.xb = List[Int]()
        self.split_id = List[Int]()
        self.nsplit = 0
        self.caps = List[Int]()
        var root = self._parse_alt()
        if self.p < len(self.src):
            raise Error("regex '" + pattern + "': unmatched ')'")
        _ = self._emit(_SAVE, 0, 0)
        self._compile(root)
        _ = self._emit(_SAVE, 1, 0)
        _ = self._emit(_MATCH, 0, 0)
        for _ in range(2 * (self.ngroups + 1)):
            self.caps.append(-1)

    # ---- AST helpers ----
    def _node(mut self, kind: Int, a: Int = 0, b: Int = 0, c: Int = 0) -> Int:
        self.nk.append(kind)
        self.na.append(a)
        self.nb.append(b)
        self.nc.append(c)
        self.kids.append(List[Int]())
        return len(self.nk) - 1

    def _err(self, msg: String) -> Error:
        return Error("regex '" + self.pattern + "': " + msg)

    def _peek(self) -> Int:
        return Int(self.src[self.p]) if self.p < len(self.src) else -1

    def _parse_alt(mut self) raises -> Int:
        var alts = List[Int]()
        alts.append(self._parse_cat())
        while self._peek() == 124:
            self.p += 1
            alts.append(self._parse_cat())
        if len(alts) == 1:
            return alts[0]
        var n = self._node(_N_ALT)
        self.kids[n] = alts^
        return n

    def _parse_cat(mut self) raises -> Int:
        var items = List[Int]()
        while self.p < len(self.src):
            var c = self._peek()
            if c == 124 or c == 41:
                break
            var atom = self._parse_atom()
            if atom < 0:
                continue  # flag group
            atom = self._parse_quant(atom)
            items.append(atom)
        if len(items) == 0:
            return self._node(_N_EMPTY)
        if len(items) == 1:
            return items[0]
        var n = self._node(_N_CAT)
        self.kids[n] = items^
        return n

    def _read_int(mut self) -> Int:
        var v = -1
        while self._peek() >= 48 and self._peek() <= 57:
            v = (v if v > 0 else 0) * 10 + (self._peek() - 48)
            self.p += 1
        return v

    def _parse_quant(mut self, atom: Int) raises -> Int:
        var node = atom
        while True:
            var c = self._peek()
            var mn = 0
            var mx = -1
            if c == 42:
                self.p += 1
            elif c == 43:
                mn = 1
                self.p += 1
            elif c == 63:
                mx = 1
                self.p += 1
            elif c == 123:
                var save = self.p
                self.p += 1
                var lo = self._read_int()
                var hi = lo
                var ok = False
                if self._peek() == 125 and lo >= 0:
                    ok = True
                elif self._peek() == 44:
                    self.p += 1
                    hi = self._read_int()
                    if self._peek() == 125 and (lo >= 0 or hi >= 0):
                        ok = True
                if not ok:
                    self.p = save
                    return node  # literal '{' handled by atom parser next
                self.p += 1
                mn = lo if lo >= 0 else 0
                mx = hi
                if hi >= 0 and hi < mn:
                    raise self._err("bad repeat interval")
                if mn > 1000 or hi > 1000:
                    raise self._err("repeat count too large")
            else:
                return node
            var k = self.nk[node]
            if k == _N_ASSERT:
                raise self._err("nothing to repeat")
            var greedy = 1
            if self._peek() == 63:
                greedy = 0
                self.p += 1
            elif self._peek() == 43 or self._peek() == 42 or self._peek() == 123 and False:
                raise self._err("multiple repeat")
            var r = self._node(_N_REP, mn, mx, greedy)
            self.kids[r].append(node)
            node = r
            # a following quantifier char (other than the lazy marker) is "multiple repeat"
            var c2 = self._peek()
            if c2 == 42 or c2 == 43 or c2 == 63:
                raise self._err("multiple repeat")
            return node
        return node

    def _class_new(mut self, neg: Bool) -> Int:
        self.cls_start.append(len(self.cls_lo))
        self.cls_end.append(len(self.cls_lo))
        self.cls_neg.append(neg)
        return len(self.cls_start) - 1

    def _class_add(mut self, idx: Int, lo: Int, hi: Int):
        # classes are built contiguously: only the most recent may grow
        self.cls_lo.append(lo)
        self.cls_hi.append(hi)
        self.cls_end[idx] = len(self.cls_lo)

    def _add_shorthand(mut self, idx: Int, ch: Int, negate_ok: Bool):
        """Add \\d \\w \\s (lower) or complement (upper) ranges to class idx."""
        var lo = List[Int]()
        var hi = List[Int]()
        var base = ch | 32
        if base == 100:  # d
            lo.append(48)
            hi.append(57)
        elif base == 119:  # w
            lo.append(48)
            hi.append(57)
            lo.append(65)
            hi.append(90)
            lo.append(95)
            hi.append(95)
            lo.append(97)
            hi.append(122)
            lo.append(128)
            hi.append(0x10FFFF)
        else:  # s
            lo.append(9)
            hi.append(13)
            lo.append(32)
            hi.append(32)
        if ch >= 65 and ch <= 90:  # complement
            var prev = 0
            for i in range(len(lo)):
                if lo[i] > prev:
                    self._class_add(idx, prev, lo[i] - 1)
                prev = hi[i] + 1
            if prev <= 0x10FFFF:
                self._class_add(idx, prev, 0x10FFFF)
        else:
            for i in range(len(lo)):
                self._class_add(idx, lo[i], hi[i])

    def _escape_char(mut self, c: Int) raises -> Int:
        """Code point for a simple escape char (after the backslash)."""
        if c == 110:
            return 10
        if c == 116:
            return 9
        if c == 114:
            return 13
        if c == 102:
            return 12
        if c == 118:
            return 11
        if c == 48:
            return 0
        if c == 120:
            var v = 0
            for _ in range(2):
                var h = self._peek()
                var d = -1
                if h >= 48 and h <= 57:
                    d = h - 48
                elif h >= 97 and h <= 102:
                    d = h - 87
                elif h >= 65 and h <= 70:
                    d = h - 55
                if d < 0:
                    raise self._err("bad \\x escape")
                v = v * 16 + d
                self.p += 1
            return v
        if (c >= 48 and c <= 57):
            raise self._err("backreferences are not supported")
        if (c >= 65 and c <= 90) or (c >= 97 and c <= 122):
            raise self._err("unsupported escape \\" + String(chr(c)))
        return c

    def _parse_class(mut self) raises -> Int:
        # '[' already consumed
        var neg = False
        if self._peek() == 94:
            neg = True
            self.p += 1
        var idx = self._class_new(neg)
        var first = True
        while True:
            if self.p >= len(self.src):
                raise self._err("missing ]")
            var c = self._peek()
            if c == 93 and not first:
                self.p += 1
                break
            first = False
            var lo = 0
            if c == 92:
                self.p += 1
                var e = self._peek()
                if e < 0:
                    raise self._err("bad escape at end of pattern")
                self.p += 1
                if e == 100 or e == 68 or e == 119 or e == 87 or e == 115 or e == 83:
                    self._add_shorthand(idx, e, True)
                    continue
                if e == 98:
                    lo = 8
                else:
                    lo = self._escape_char(e)
            elif c == 91 and self.p + 1 < len(self.src) and self.src[self.p + 1] == 58:
                raise self._err("POSIX classes are not supported")
            else:
                var d = decode_cp(Span(self.src), self.p)
                lo = d[0]
                self.p += d[1]
            var hi = lo
            if self._peek() == 45 and self.p + 1 < len(self.src) and self.src[self.p + 1] != 93:
                self.p += 1
                var c2 = self._peek()
                if c2 == 92:
                    self.p += 1
                    var e2 = self._peek()
                    self.p += 1
                    if e2 == 100 or e2 == 68 or e2 == 119 or e2 == 87 or e2 == 115 or e2 == 83:
                        raise self._err("bad character range")
                    hi = self._escape_char(e2)
                else:
                    var d2 = decode_cp(Span(self.src), self.p)
                    hi = d2[0]
                    self.p += d2[1]
                if hi < lo:
                    raise self._err("bad character range")
            self._class_add(idx, lo, hi)
        return self._node(_N_CLASS, idx)

    def _parse_atom(mut self) raises -> Int:
        var c = self._peek()
        if c == 40:
            self.p += 1
            var cap = -1
            var name = String("")
            if self._peek() == 63:
                self.p += 1
                var k = self._peek()
                if k == 58:
                    self.p += 1
                elif k == 80 or k == 60:  # (?P<name> or (?<name>
                    if k == 80:
                        self.p += 1
                    if self._peek() != 60:
                        raise self._err("unsupported group syntax")
                    self.p += 1
                    var s = self.p
                    while self.p < len(self.src) and self.src[self.p] != 62:
                        self.p += 1
                    if self.p >= len(self.src) or self.p == s:
                        raise self._err("bad group name")
                    name = from_bytes(List[UInt8](self.src[s:self.p]))
                    self.p += 1
                    self.ngroups += 1
                    cap = self.ngroups
                    self.names.append(name)
                elif k == 105 or k == 115 or k == 109 or k == 45:
                    # global flags: (?i) (?s) (?m) (?ims)
                    while self._peek() == 105 or self._peek() == 115 or self._peek() == 109:
                        var f = self._peek()
                        if f == 105:
                            self.icase = True
                        elif f == 115:
                            self.dotall = True
                        else:
                            self.multiline = True
                        self.p += 1
                    if self._peek() != 41:
                        raise self._err("scoped flags and flag removal are not supported")
                    self.p += 1
                    return -1
                else:
                    raise self._err("unsupported group syntax (?" + String(chr(k)))
            else:
                self.ngroups += 1
                cap = self.ngroups
                self.names.append("")
            var inner = self._parse_alt()
            if self._peek() != 41:
                raise self._err("missing )")
            self.p += 1
            var g = self._node(_N_GROUP, cap)
            self.kids[g].append(inner)
            return g
        if c == 91:
            self.p += 1
            return self._parse_class()
        if c == 46:
            self.p += 1
            return self._node(_N_ANY)
        if c == 94:
            self.p += 1
            return self._node(_N_ASSERT, _BOL)
        if c == 36:
            self.p += 1
            return self._node(_N_ASSERT, _EOL)
        if c == 42 or c == 43 or c == 63:
            raise self._err("nothing to repeat")
        if c == 92:
            self.p += 1
            var e = self._peek()
            if e < 0:
                raise self._err("bad escape at end of pattern")
            self.p += 1
            if e == 100 or e == 68 or e == 119 or e == 87 or e == 115 or e == 83:
                var idx = self._class_new(False)
                self._add_shorthand(idx, e, True)
                return self._node(_N_CLASS, idx)
            if e == 98:
                return self._node(_N_ASSERT, _WB)
            if e == 66:
                return self._node(_N_ASSERT, _NWB)
            if e == 65:
                return self._node(_N_ASSERT, _BOT)
            if e == 122:
                return self._node(_N_ASSERT, _EOT)
            if e == 90:
                return self._node(_N_ASSERT, _EOTN)
            return self._node(_N_CHAR, self._escape_char(e))
        var d = decode_cp(Span(self.src), self.p)
        self.p += d[1]
        return self._node(_N_CHAR, d[0])

    # ---- compiler ----
    def _emit(mut self, op: Int, a: Int, b: Int) -> Int:
        self.op.append(op)
        self.xa.append(a)
        self.xb.append(b)
        if op == _SPLIT:
            self.split_id.append(self.nsplit)
            self.nsplit += 1
        else:
            self.split_id.append(-1)
        return len(self.op) - 1

    def _compile(mut self, node: Int) raises:
        if len(self.op) > _MAX_PROG:
            raise self._err("pattern too large")
        var k = self.nk[node]
        if k == _N_EMPTY:
            return
        if k == _N_CHAR:
            var cp = self.na[node]
            _ = self._emit(_CHAR, _fold(cp) if self.icase else cp, 0)
        elif k == _N_ANY:
            _ = self._emit(_ANY, 0, 0)
        elif k == _N_CLASS:
            _ = self._emit(_CLASS, self.na[node], 0)
        elif k == _N_ASSERT:
            var o = self.na[node]
            if self.multiline and (o == _BOL or o == _EOL):
                _ = self._emit(o, 1, 0)
            else:
                _ = self._emit(o, 0, 0)
        elif k == _N_CAT:
            for i in range(len(self.kids[node])):
                self._compile(self.kids[node][i])
        elif k == _N_ALT:
            var jumps = List[Int]()
            var n = len(self.kids[node])
            for i in range(n):
                if i < n - 1:
                    var sp = self._emit(_SPLIT, 0, 0)
                    self.xa[sp] = len(self.op)
                    self._compile(self.kids[node][i])
                    jumps.append(self._emit(_JMP, 0, 0))
                    self.xb[sp] = len(self.op)
                else:
                    self._compile(self.kids[node][i])
            for j in jumps:
                self.xa[j] = len(self.op)
        elif k == _N_GROUP:
            var cap = self.na[node]
            if cap >= 0:
                _ = self._emit(_SAVE, 2 * cap, 0)
            self._compile(self.kids[node][0])
            if cap >= 0:
                _ = self._emit(_SAVE, 2 * cap + 1, 0)
        else:  # _N_REP
            var mn = self.na[node]
            var mx = self.nb[node]
            var greedy = self.nc[node] == 1
            var child = self.kids[node][0]
            if mx < 0:
                if mn == 0:
                    var sp = self._emit(_SPLIT, 0, 0)
                    var body = len(self.op)
                    self._compile(child)
                    _ = self._emit(_JMP, sp, 0)
                    var end = len(self.op)
                    self.xa[sp] = body if greedy else end
                    self.xb[sp] = end if greedy else body
                else:
                    for _ in range(mn - 1):
                        self._compile(child)
                    var start = len(self.op)
                    self._compile(child)
                    var sp = self._emit(_SPLIT, 0, 0)
                    var end = len(self.op)
                    self.xa[sp] = start if greedy else end
                    self.xb[sp] = end if greedy else start
            else:
                for _ in range(mn):
                    self._compile(child)
                var splits = List[Int]()
                for _ in range(mx - mn):
                    var sp = self._emit(_SPLIT, 0, 0)
                    splits.append(sp)
                    var body = len(self.op)
                    if greedy:
                        self.xa[sp] = body
                    else:
                        self.xb[sp] = body
                    self._compile(child)
                var end = len(self.op)
                for sp in splits:
                    if greedy:
                        self.xb[sp] = end
                    else:
                        self.xa[sp] = end

    # ---- matcher ----
    def _class_has(self, idx: Int, cp: Int) -> Bool:
        var hit = False
        var f = _fold(cp)
        var u = cp
        if cp >= 97 and cp <= 122:
            u = cp - 32
        for i in range(self.cls_start[idx], self.cls_end[idx]):
            var lo = self.cls_lo[i]
            var hi = self.cls_hi[i]
            if cp >= lo and cp <= hi:
                hit = True
                break
            if self.icase and ((f >= lo and f <= hi) or (u >= lo and u <= hi)):
                hit = True
                break
        return hit != self.cls_neg[idx]

    def _word_at(self, b: Span[UInt8, _], i: Int) -> Bool:
        """Is the code point starting at byte i a word char (False outside)."""
        if i < 0 or i >= len(b):
            return False
        return _is_word(decode_cp(b, i)[0])

    def _word_before(self, b: Span[UInt8, _], i: Int) -> Bool:
        if i <= 0:
            return False
        var j = i - 1
        while j > 0 and (Int(b[j]) & 0xC0) == 0x80:
            j -= 1
        return _is_word(decode_cp(b, j)[0])

    def _run(mut self, b: Span[UInt8, _], start: Int, mut visited: List[UInt8]) -> Bool:
        var n = len(b)
        var stack = List[Int]()  # triples: kind(0 branch,1 restore), x, y
        for i in range(len(self.caps)):
            self.caps[i] = -1
        var pc = 0
        var sp = start
        var steps = 0
        while True:
            var fail = False
            var o = self.op[pc]
            steps += 1
            if o == _CHAR:
                if sp < n:
                    var d = decode_cp(b, sp)
                    var cp = _fold(d[0]) if self.icase else d[0]
                    if cp == self.xa[pc]:
                        sp += d[1]
                        pc += 1
                    else:
                        fail = True
                else:
                    fail = True
            elif o == _ANY:
                if sp < n:
                    var d = decode_cp(b, sp)
                    if d[0] == 10 and not self.dotall:
                        fail = True
                    else:
                        sp += d[1]
                        pc += 1
                else:
                    fail = True
            elif o == _CLASS:
                if sp < n:
                    var d = decode_cp(b, sp)
                    if self._class_has(self.xa[pc], d[0]):
                        sp += d[1]
                        pc += 1
                    else:
                        fail = True
                else:
                    fail = True
            elif o == _SPLIT:
                var key = self.split_id[pc] * (n + 1) + sp
                if visited[key] != 0:
                    fail = True
                else:
                    visited[key] = 1
                    stack.append(0)
                    stack.append(self.xb[pc])
                    stack.append(sp)
                    pc = self.xa[pc]
            elif o == _JMP:
                pc = self.xa[pc]
            elif o == _SAVE:
                var slot = self.xa[pc]
                stack.append(1)
                stack.append(slot)
                stack.append(self.caps[slot])
                self.caps[slot] = sp
                pc += 1
            elif o == _BOL:
                if sp == 0 or (self.xa[pc] == 1 and b[sp - 1] == 10):
                    pc += 1
                else:
                    fail = True
            elif o == _EOL:
                if sp == n or (self.xa[pc] == 1 and b[sp] == 10) or (sp == n - 1 and b[sp] == 10):
                    pc += 1
                else:
                    fail = True
            elif o == _BOT:
                if sp == 0:
                    pc += 1
                else:
                    fail = True
            elif o == _EOT:
                if sp == n:
                    pc += 1
                else:
                    fail = True
            elif o == _EOTN:
                if sp == n or (sp == n - 1 and b[sp] == 10):
                    pc += 1
                else:
                    fail = True
            elif o == _WB or o == _NWB:
                var at_b = self._word_before(b, sp) != self._word_at(b, sp)
                if at_b == (o == _WB):
                    pc += 1
                else:
                    fail = True
            else:  # _MATCH
                return True
            if fail:
                var resumed = False
                while len(stack) > 0:
                    var y = stack.pop()
                    var x = stack.pop()
                    var kind = stack.pop()
                    if kind == 1:
                        self.caps[x] = y
                    else:
                        pc = x
                        sp = y
                        resumed = True
                        break
                if not resumed:
                    return False

    def search(mut self, s: String, start: Int = 0) -> Bool:
        """Leftmost-first search anywhere in `s`; groups via `group()`."""
        var b = s.as_bytes()
        var n = len(b)
        var visited = List[UInt8](length=self.nsplit * (n + 1), fill=0)
        var i = start
        while i <= n:
            if self._run(b, i, visited):
                return True
            if i >= n:
                break
            i += 1
            while i < n and (Int(b[i]) & 0xC0) == 0x80:
                i += 1
        return False

    def group(self, s: String, i: Int) -> Optional[String]:
        """Text of capture group `i` after a successful `search`."""
        if i < 0 or i > self.ngroups:
            return None
        var a = self.caps[2 * i]
        var e = self.caps[2 * i + 1]
        if a < 0 or e < 0:
            return None
        return sub(s, a, e)

    def match_start(self) -> Int:
        return self.caps[0]

    def match_end(self) -> Int:
        return self.caps[1]


def is_match(pattern: String, s: String) raises -> Bool:
    var r = Regex(pattern)
    return r.search(s)
