"""An XPath 1.0 subset over the XTree of xmlq.mojo, following github.com/antchfx/xpath v1.3.9 as used by
xmlquery: axes (child, descendant, descendant-or-self, parent, ancestor, ancestor-or-self, following,
following-sibling, preceding, preceding-sibling, attribute, self), name tests (a prefix is compared with the
node's prefix as written), text() comment() node(), predicates, the operators or and = != < <= > >= + - * div
mod | and unary minus, and the core string, number, boolean and node-set functions. The navigator's habit of
skipping whitespace-only text nodes after the first child is reproduced. Not supported: variables,
namespace axis, id(), lang(), processing-instruction() tests, and the XPath 2.0 style functions."""

from std.math import ceil, floor, isinf, isnan, nan
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.uaparser import go_expand
from mojo_otel.collector.util import from_bytes, sub
from mojo_otel.collector.xmlq import (
    T_CDATA,
    T_COMMENT,
    T_DECL,
    T_DOC,
    T_ELEM,
    T_NOTATION,
    T_PI,
    T_TEXT,
    XAttr,
    XTree,
)

comptime ATTR_BASE = 1 << 24

comptime E_NUM = 0
comptime E_STR = 1
comptime E_OR = 2
comptime E_AND = 3
comptime E_EQ = 4
comptime E_NE = 5
comptime E_LT = 6
comptime E_LE = 7
comptime E_GT = 8
comptime E_GE = 9
comptime E_ADD = 10
comptime E_SUB = 11
comptime E_MUL = 12
comptime E_DIV = 13
comptime E_MOD = 14
comptime E_NEG = 15
comptime E_UNION = 16
comptime E_FUNC = 17
comptime E_PATH = 18
comptime E_STEP = 19

comptime A_CHILD = 0
comptime A_DESC = 1
comptime A_DESC_SELF = 2
comptime A_PARENT = 3
comptime A_ANC = 4
comptime A_ANC_SELF = 5
comptime A_FOLL_SIB = 6
comptime A_PREC_SIB = 7
comptime A_FOLL = 8
comptime A_PREC = 9
comptime A_ATTR = 10
comptime A_SELF = 11

comptime NT_NAME = 0
comptime NT_STAR = 1
comptime NT_TEXT = 2
comptime NT_COMMENT = 3
comptime NT_NODE = 4
comptime NT_PI = 5

comptime V_NODES = 0
comptime V_STR = 1
comptime V_NUM = 2
comptime V_BOOL = 3

comptime TK_NAME = 0
comptime TK_NUM = 1
comptime TK_STR = 2
comptime TK_OP = 3
comptime TK_END = 4


struct XVal(Copyable, Movable):
    var kind: Int
    var s: String
    var n: Float64
    var b: Bool
    var nodes: List[Int]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.s = ""
        self.n = 0.0
        self.b = False
        self.nodes = List[Int]()


def _vstr(s: String) -> XVal:
    var v = XVal(V_STR)
    v.s = s
    return v^


def _vnum(n: Float64) -> XVal:
    var v = XVal(V_NUM)
    v.n = n
    return v^


def _vbool(b: Bool) -> XVal:
    var v = XVal(V_BOOL)
    v.b = b
    return v^


struct XExpr(Copyable, Movable):
    """Compiled expression arena."""

    var kind: List[Int]
    var s: List[String]
    var s2: List[String]
    var n: List[Float64]
    var a: List[Int]
    var b: List[Int]
    var kids: List[List[Int]]
    var root: Int

    def __init__(out self):
        self.kind = List[Int]()
        self.s = List[String]()
        self.s2 = List[String]()
        self.n = List[Float64]()
        self.a = List[Int]()
        self.b = List[Int]()
        self.kids = List[List[Int]]()
        self.root = -1

    def add(
        mut self, kind: Int, s: String = "", n: Float64 = 0.0, a: Int = 0, b: Int = 0
    ) -> Int:
        self.kind.append(kind)
        self.s.append(s)
        self.s2.append("")
        self.n.append(n)
        self.a.append(a)
        self.b.append(b)
        self.kids.append(List[Int]())
        return len(self.kind) - 1


struct Tk(Copyable, Movable):
    var kind: Int
    var text: String
    var num: Float64

    def __init__(out self, kind: Int, text: String, num: Float64 = 0.0):
        self.kind = kind
        self.text = text
        self.num = num


def _is_name_start(c: UInt8) -> Bool:
    return (c >= 97 and c <= 122) or (c >= 65 and c <= 90) or c == 95 or c >= 128


def _is_name_char(c: UInt8) -> Bool:
    return _is_name_start(c) or (c >= 48 and c <= 57) or c == 45 or c == 46


def _lex(src: String) raises -> List[Tk]:
    var b = src.as_bytes()
    var n = len(b)
    var i = 0
    var out = List[Tk]()
    while i < n:
        var c = b[i]
        if c == 32 or c == 9 or c == 10 or c == 13:
            i += 1
            continue
        if c == 34 or c == 39:
            var j = i + 1
            while j < n and b[j] != c:
                j += 1
            if j >= n:
                raise Error("invalid xpath: unterminated string literal")
            out.append(Tk(TK_STR, sub(src, i + 1, j)))
            i = j + 1
            continue
        if (c >= 48 and c <= 57) or (
            c == 46 and i + 1 < n and b[i + 1] >= 48 and b[i + 1] <= 57
        ):
            var j = i
            var seen_dot = False
            while j < n and (
                (b[j] >= 48 and b[j] <= 57) or (b[j] == 46 and not seen_dot)
            ):
                if b[j] == 46:
                    seen_dot = True
                j += 1
            var txt = sub(src, i, j)
            out.append(Tk(TK_NUM, txt, atof(txt)))
            i = j
            continue
        if _is_name_start(c):
            var j = i
            while j < n and (
                _is_name_char(b[j])
                or (
                    b[j] == 58
                    and j + 1 < n
                    and b[j + 1] != 58
                    and _is_name_start(b[j + 1])
                )
            ):
                j += 1
            out.append(Tk(TK_NAME, sub(src, i, j)))
            i = j
            continue
        if c == 47 and i + 1 < n and b[i + 1] == 47:
            out.append(Tk(TK_OP, "//"))
            i += 2
            continue
        if c == 46 and i + 1 < n and b[i + 1] == 46:
            out.append(Tk(TK_OP, ".."))
            i += 2
            continue
        if c == 58 and i + 1 < n and b[i + 1] == 58:
            out.append(Tk(TK_OP, "::"))
            i += 2
            continue
        if (c == 33 or c == 60 or c == 62) and i + 1 < n and b[i + 1] == 61:
            out.append(Tk(TK_OP, sub(src, i, i + 2)))
            i += 2
            continue
        if (
            c == 47
            or c == 40
            or c == 41
            or c == 91
            or c == 93
            or c == 64
            or c == 44
            or c == 124
            or c == 61
            or c == 60
            or c == 62
            or c == 43
            or c == 45
            or c == 42
            or c == 46
        ):
            out.append(Tk(TK_OP, sub(src, i, i + 1)))
            i += 1
            continue
        raise Error("invalid xpath: unexpected character")
    out.append(Tk(TK_END, ""))
    return out^


struct XParser(Movable):
    var t: List[Tk]
    var i: Int
    var e: XExpr

    def __init__(out self, src: String) raises:
        self.t = _lex(src)
        # SEC-105: the parser and evaluator recurse once per nested or chained
        # token, so an unbounded expression overflows the stack
        if len(self.t) > 2000:
            raise Error("XPath expression too long (more than 2000 tokens)")
        self.i = 0
        self.e = XExpr()

    def _op(self, s: String) -> Bool:
        return self.t[self.i].kind == TK_OP and self.t[self.i].text == s

    def _prev_allows_operator(self) -> Bool:
        """An operator name or `*` is an operator when something that ends an operand precedes it.
        """
        if self.i == 0:
            return False
        var p = self.t[self.i - 1].copy()
        if p.kind == TK_OP:
            return p.text == ")" or p.text == "]" or p.text == "." or p.text == ".."
        return True

    def _is_word_op(self, w: String) -> Bool:
        return (
            self.t[self.i].kind == TK_NAME
            and self.t[self.i].text == w
            and self._prev_allows_operator()
        )

    def parse(mut self) raises -> Int:
        var r = self.or_expr()
        self.e.root = (
            r  # tokens after a complete expression are ignored, as in antchfx/xpath
        )
        return r

    def or_expr(mut self) raises -> Int:
        var l = self.and_expr()
        while self._is_word_op("or"):
            self.i += 1
            var r = self.and_expr()
            var n = self.e.add(E_OR)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def and_expr(mut self) raises -> Int:
        var l = self.eq_expr()
        while self._is_word_op("and"):
            self.i += 1
            var r = self.eq_expr()
            var n = self.e.add(E_AND)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def eq_expr(mut self) raises -> Int:
        var l = self.rel_expr()
        while self._op("=") or self._op("!="):
            var k = E_EQ if self._op("=") else E_NE
            self.i += 1
            var r = self.rel_expr()
            var n = self.e.add(k)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def rel_expr(mut self) raises -> Int:
        var l = self.add_expr()
        while self._op("<") or self._op("<=") or self._op(">") or self._op(">="):
            var k = E_LT
            if self._op("<="):
                k = E_LE
            elif self._op(">"):
                k = E_GT
            elif self._op(">="):
                k = E_GE
            self.i += 1
            var r = self.add_expr()
            var n = self.e.add(k)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def add_expr(mut self) raises -> Int:
        var l = self.mul_expr()
        while self._op("+") or self._op("-"):
            var k = E_ADD if self._op("+") else E_SUB
            self.i += 1
            var r = self.mul_expr()
            var n = self.e.add(k)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def mul_expr(mut self) raises -> Int:
        var l = self.unary_expr()
        while True:
            var k = -1
            if self._op("*") and self._prev_allows_operator():
                k = E_MUL
            elif self._is_word_op("div"):
                k = E_DIV
            elif self._is_word_op("mod"):
                k = E_MOD
            if k < 0:
                break
            self.i += 1
            var r = self.unary_expr()
            var n = self.e.add(k)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def unary_expr(mut self) raises -> Int:
        if self._op("-"):
            self.i += 1
            var x = self.unary_expr()
            var n = self.e.add(E_NEG)
            self.e.kids[n].append(x)
            return n
        return self.union_expr()

    def union_expr(mut self) raises -> Int:
        var l = self.path_expr()
        while self._op("|"):
            self.i += 1
            var r = self.path_expr()
            var n = self.e.add(E_UNION)
            self.e.kids[n].append(l)
            self.e.kids[n].append(r)
            l = n
        return l

    def _starts_step(self) -> Bool:
        var t = self.t[self.i].copy()
        if t.kind == TK_NAME:
            return True
        if t.kind == TK_OP:
            return t.text == "." or t.text == ".." or t.text == "@" or t.text == "*"
        return False

    def path_expr(mut self) raises -> Int:
        var t = self.t[self.i].copy()
        # filter expression: primary expression with predicates
        var is_primary = (
            t.kind == TK_NUM or t.kind == TK_STR or (t.kind == TK_OP and t.text == "(")
        )
        if (
            t.kind == TK_NAME
            and self.t[self.i + 1].kind == TK_OP
            and self.t[self.i + 1].text == "("
        ):
            var w = t.text
            if not (
                w == "text"
                or w == "comment"
                or w == "node"
                or w == "processing-instruction"
            ):
                is_primary = True
        if is_primary:
            var p = self.primary()
            var preds = List[Int]()
            while self._op("["):
                preds.append(self.predicate())
            if len(preds) == 0 and not (self._op("/") or self._op("//")):
                return p
            var path = self.e.add(E_PATH, "", 0.0, 3)
            var fs = self.e.add(E_STEP, "", 0.0, A_SELF, NT_NODE)
            self.e.kids[fs].append(
                p
            )  # kid 0 of a filter step is the primary expression
            for q in preds:
                self.e.kids[fs].append(q)
            self.e.b[fs] = -1  # marks a filter step
            self.e.kids[path].append(fs)
            if self._op("/") or self._op("//"):
                self._rel_steps(path)
            return path
        var abs = 0
        var path = self.e.add(E_PATH)
        if self._op("/"):
            self.i += 1
            abs = 1
            self.e.a[path] = 1
            if not self._starts_step():
                return path
        elif self._op("//"):
            self.i += 1
            abs = 2
            self.e.a[path] = 2
        self._step_into(path)
        self._rel_steps(path)
        return path

    def _rel_steps(mut self, path: Int) raises:
        while self._op("/") or self._op("//"):
            var dbl = self._op("//")
            self.i += 1
            if dbl:
                var ds = self.e.add(E_STEP, "", 0.0, A_DESC_SELF, NT_NODE)
                self.e.kids[path].append(ds)
            self._step_into(path)

    def _step_into(mut self, path: Int) raises:
        var s = self.step()
        self.e.kids[path].append(s)

    def primary(mut self) raises -> Int:
        var t = self.t[self.i].copy()
        if t.kind == TK_NUM:
            self.i += 1
            return self.e.add(E_NUM, "", t.num)
        if t.kind == TK_STR:
            self.i += 1
            return self.e.add(E_STR, t.text)
        if t.kind == TK_OP and t.text == "(":
            self.i += 1
            var x = self.or_expr()
            if not self._op(")"):
                raise Error("invalid xpath: missing )")
            self.i += 1
            return x
        # function call
        var name = t.text
        self.i += 2  # name and (
        var f = self.e.add(E_FUNC, name)
        if not self._op(")"):
            while True:
                var arg = self.or_expr()
                self.e.kids[f].append(arg)
                if self._op(","):
                    self.i += 1
                    continue
                break
        if not self._op(")"):
            raise Error("invalid xpath: missing ) after the arguments of " + name)
        self.i += 1
        var n = len(self.e.kids[f])
        var lo = 0
        var hi = 0
        if not _func_arity(name, lo, hi):
            raise Error("invalid xpath: not support function " + name)
        if n < lo or n > hi:
            raise Error("invalid xpath: wrong number of arguments for " + name)
        return f

    def predicate(mut self) raises -> Int:
        self.i += 1  # [
        var x = self.or_expr()
        if not self._op("]"):
            raise Error("invalid xpath: missing ]")
        self.i += 1
        return x

    def step(mut self) raises -> Int:
        var t = self.t[self.i].copy()
        if t.kind == TK_OP and t.text == ".":
            self.i += 1
            var s = self.e.add(E_STEP, "", 0.0, A_SELF, NT_NODE)
            self._preds(s)
            return s
        if t.kind == TK_OP and t.text == "..":
            self.i += 1
            var s = self.e.add(E_STEP, "", 0.0, A_PARENT, NT_NODE)
            self._preds(s)
            return s
        var axis = A_CHILD
        if t.kind == TK_OP and t.text == "@":
            self.i += 1
            axis = A_ATTR
        elif (
            t.kind == TK_NAME
            and self.t[self.i + 1].kind == TK_OP
            and self.t[self.i + 1].text == "::"
        ):
            var an = t.text
            if an == "child":
                axis = A_CHILD
            elif an == "descendant":
                axis = A_DESC
            elif an == "descendant-or-self":
                axis = A_DESC_SELF
            elif an == "parent":
                axis = A_PARENT
            elif an == "ancestor":
                axis = A_ANC
            elif an == "ancestor-or-self":
                axis = A_ANC_SELF
            elif an == "following-sibling":
                axis = A_FOLL_SIB
            elif an == "preceding-sibling":
                axis = A_PREC_SIB
            elif an == "following":
                axis = A_FOLL
            elif an == "preceding":
                axis = A_PREC
            elif an == "attribute":
                axis = A_ATTR
            elif an == "self":
                axis = A_SELF
            else:
                raise Error("invalid xpath: unsupported axis " + an)
            self.i += 2
        t = self.t[self.i].copy()
        var s = self.e.add(E_STEP, "", 0.0, axis, NT_NAME)
        if t.kind == TK_OP and t.text == "*":
            self.i += 1
            self.e.b[s] = NT_STAR
        elif t.kind == TK_NAME:
            self.i += 1
            if self._op("("):
                var w = t.text
                if w == "text":
                    self.e.b[s] = NT_TEXT
                elif w == "comment":
                    self.e.b[s] = NT_COMMENT
                elif w == "node":
                    self.e.b[s] = NT_NODE
                elif w == "processing-instruction":
                    self.e.b[s] = NT_PI
                else:
                    raise Error("invalid xpath: unsupported node test " + w)
                self.i += 1
                if not self._op(")"):
                    raise Error("invalid xpath: missing )")
                self.i += 1
            else:
                var nm = t.text
                var nb = nm.as_bytes()
                var colon = -1
                for k in range(len(nb)):
                    if nb[k] == 58:
                        colon = k
                if colon >= 0:
                    self.e.s2[s] = sub(nm, 0, colon)
                    self.e.s[s] = sub(nm, colon + 1, len(nb))
                else:
                    self.e.s[s] = nm
        else:
            raise Error("invalid xpath: unexpected token " + t.text)
        self._preds(s)
        return s

    def _preds(mut self, s: Int) raises:
        while self._op("["):
            var pr = self.predicate()
            self.e.kids[s].append(pr)


def _func_arity(name: String, mut lo: Int, mut hi: Int) -> Bool:
    if name == "last" or name == "position" or name == "true" or name == "false":
        lo = 0
        hi = 0
    elif (
        name == "count"
        or name == "boolean"
        or name == "not"
        or name == "sum"
        or name == "floor"
        or name == "ceiling"
        or name == "round"
    ):
        lo = 1
        hi = 1
    elif (
        name == "string"
        or name == "number"
        or name == "string-length"
        or name == "normalize-space"
        or name == "name"
        or name == "local-name"
        or name == "namespace-uri"
    ):
        lo = 0
        hi = 1
    elif (
        name == "contains"
        or name == "starts-with"
        or name == "ends-with"
        or name == "substring-before"
        or name == "substring-after"
    ):
        lo = 2
        hi = 2
    elif name == "substring":
        lo = 2
        hi = 3
    elif name == "translate":
        lo = 3
        hi = 3
    elif name == "concat":
        lo = 2
        hi = 1000
    elif name == "lower-case":
        lo = 1
        hi = 1
    elif name == "matches":
        lo = 2
        hi = 3
    elif name == "replace":
        lo = 3
        hi = 4
    else:
        return False
    return True


def xpath_compile(src: String) raises -> XExpr:
    var p = XParser(src)
    _ = p.parse()
    return p.e.copy()


# ---------------------------------------------------------------- evaluation


struct XCtx(Movable):
    var t: XTree
    var order: List[Int]

    def __init__(out self, var t: XTree):
        self.order = List[Int]()
        self.t = t^
        for _ in range(len(self.t.typ)):
            self.order.append(1 << 30)
        var counter = 0
        var stack = List[Int]()
        stack.append(0)
        while len(stack) > 0:
            var n = stack.pop()
            self.order[n] = counter
            counter += 1
            var kids = List[Int]()
            var c = self.t.first[n]
            while c != -1:
                kids.append(c)
                c = self.t.nxt[c]
            var i = len(kids) - 1
            while i >= 0:
                stack.append(kids[i])
                i -= 1

    def key(self, ref_: Int) -> Int:
        if ref_ >= ATTR_BASE:
            var el = ref_ % ATTR_BASE
            return self.order[el] * 4096 + (ref_ // ATTR_BASE)
        return self.order[ref_] * 4096

    def is_ws_text(self, n: Int) -> Bool:
        if self.t.typ[n] != T_TEXT:
            return False
        for c in self.t.data[n].as_bytes():
            if not (c == 32 or (c >= 9 and c <= 13)):
                return False
        return True

    def string_value(self, r: Int) -> String:
        if r >= ATTR_BASE:
            var el = r % ATTR_BASE
            return self.t.attrs[el][r // ATTR_BASE - 1].value
        var ty = self.t.typ[r]
        if ty == T_COMMENT or ty == T_TEXT:
            return self.t.data[r]
        if ty == T_ELEM:
            return self.t.inner_text(r)
        return ""

    def local_name(self, r: Int) -> String:
        if r >= ATTR_BASE:
            var el = r % ATTR_BASE
            return self.t.attrs[el][r // ATTR_BASE - 1].local
        return self.t.data[r]


def _node_children(c: XCtx, n: Int) -> List[Int]:
    var out = List[Int]()
    var x = c.t.first[n]
    var first = True
    while x != -1:
        if first or not c.is_ws_text(x):
            out.append(x)
        first = False
        x = c.t.nxt[x]
    return out^


def _match_test(
    c: XCtx, r: Int, nt: Int, name: String, prefix: String, axis: Int
) -> Bool:
    if nt == NT_NODE:
        return True
    if nt == NT_PI:
        return False
    var is_attr = r >= ATTR_BASE
    if nt == NT_TEXT:
        if is_attr:
            return False
        var ty = c.t.typ[r]
        return ty == T_TEXT or ty == T_CDATA or ty == T_NOTATION
    if nt == NT_COMMENT:
        return (not is_attr) and c.t.typ[r] == T_COMMENT
    if axis == A_ATTR:
        if not is_attr:
            return False
        if nt == NT_STAR:
            return True
        var el = r % ATTR_BASE
        ref a = c.t.attrs[el][r // ATTR_BASE - 1]
        if a.space != prefix:
            return False
        return a.local == name
    if is_attr or c.t.typ[r] != T_ELEM:
        return False
    if nt == NT_STAR:
        return True
    if c.t.prefix[r] != prefix:
        return False
    return c.t.data[r] == name


def _axis_nodes(c: XCtx, n: Int, axis: Int) -> List[Int]:
    """Nodes of the axis in axis order (reverse axes: nearest first)."""
    var out = List[Int]()
    if n >= ATTR_BASE:
        if axis == A_PARENT or axis == A_ANC or axis == A_ANC_SELF:
            var el = n % ATTR_BASE
            if axis == A_ANC_SELF:
                out.append(n)
            if axis == A_PARENT:
                out.append(el)
            else:
                var x = el
                while x != -1:
                    out.append(x)
                    x = c.t.parent[x]
        elif axis == A_SELF or axis == A_DESC_SELF:
            out.append(n)
        return out^
    if axis == A_CHILD:
        return _node_children(c, n)
    if axis == A_ATTR:
        if c.t.typ[n] == T_ELEM:
            for i in range(len(c.t.attrs[n])):
                out.append(n + (i + 1) * ATTR_BASE)
        return out^
    if axis == A_SELF:
        out.append(n)
        return out^
    if axis == A_PARENT:
        if c.t.parent[n] != -1:
            out.append(c.t.parent[n])
        return out^
    if axis == A_DESC or axis == A_DESC_SELF:
        if axis == A_DESC_SELF:
            out.append(n)
        var node = n
        var level = 0
        while True:
            var nx = -1
            if c.t.first[node] != -1:
                nx = c.t.first[node]
                level += 1
            else:
                while True:
                    if level == 0:
                        return out^
                    var s = c.t.nxt[node]
                    while s != -1 and c.is_ws_text(s):
                        s = c.t.nxt[s]
                    if s != -1:
                        nx = s
                        break
                    node = c.t.parent[node]
                    level -= 1
            node = nx
            out.append(node)
    if axis == A_ANC or axis == A_ANC_SELF:
        var x = n if axis == A_ANC_SELF else c.t.parent[n]
        while x != -1:
            out.append(x)
            x = c.t.parent[x]
        return out^
    if axis == A_FOLL_SIB:
        var s = c.t.nxt[n]
        while s != -1:
            if not c.is_ws_text(s):
                out.append(s)
            s = c.t.nxt[s]
        return out^
    if axis == A_PREC_SIB:
        var s = c.t.prv[n]
        while s != -1:
            if not c.is_ws_text(s):
                out.append(s)
            s = c.t.prv[s]
        return out^
    if axis == A_FOLL:
        # everything after n in document order that is not a descendant
        var all = List[Int]()
        for i in range(len(c.t.typ)):
            if c.order[i] > c.order[n] and c.order[i] < (1 << 30):
                all.append(i)
        for i in all:
            var anc = False
            var x = c.t.parent[i]
            while x != -1:
                if x == n:
                    anc = True
                x = c.t.parent[x]
            if not anc:
                out.append(i)
        return _sorted_doc(c, out)
    if axis == A_PREC:
        var all = List[Int]()
        for i in range(len(c.t.typ)):
            if c.order[i] < c.order[n]:
                var is_anc = False
                var x = n
                while x != -1:
                    if x == i:
                        is_anc = True
                    x = c.t.parent[x]
                if not is_anc:
                    all.append(i)
        var s = _sorted_doc(c, all)
        var rev = List[Int]()
        var k = len(s) - 1
        while k >= 0:
            rev.append(s[k])
            k -= 1
        return rev^
    return out^


def _sorted_doc(c: XCtx, nodes: List[Int]) -> List[Int]:
    var keyed = List[Tuple[Int, Int]]()
    for x in nodes:
        keyed.append((c.key(x), x))
    # insertion sort by key, then drop duplicates
    for i in range(1, len(keyed)):
        var cur = keyed[i]
        var j = i - 1
        while j >= 0 and keyed[j][0] > cur[0]:
            keyed[j + 1] = keyed[j]
            j -= 1
        keyed[j + 1] = cur
    var out = List[Int]()
    for i in range(len(keyed)):
        if i == 0 or keyed[i][0] != keyed[i - 1][0]:
            out.append(keyed[i][1])
    return out^


def _to_bool(v: XVal) -> Bool:
    if v.kind == V_NODES:
        return len(v.nodes) > 0
    if v.kind == V_STR:
        return v.s.byte_length() > 0
    if v.kind == V_NUM:
        return v.n != 0.0 and not isnan(v.n)
    return v.b


def _str_to_num(s: String) -> Float64:
    var t = s.strip()
    var b = t.as_bytes()
    if len(b) == 0:
        return nan[DType.float64]()
    var i = 0
    if b[0] == 45:
        i = 1
    var digits = 0
    var dots = 0
    while i < len(b):
        if b[i] >= 48 and b[i] <= 57:
            digits += 1
        elif b[i] == 46:
            dots += 1
        else:
            return nan[DType.float64]()
        i += 1
    if digits == 0 or dots > 1:
        return nan[DType.float64]()
    try:
        return atof(String(t))
    except:
        return nan[DType.float64]()


def _num_str(n: Float64) -> String:
    if isnan(n):
        return "NaN"
    if isinf(n):
        return "Infinity" if n > 0 else "-Infinity"
    if n == floor(n) and n < 1e15 and n > -1e15:
        return String(Int(n))
    return String(n)


def _to_str(c: XCtx, v: XVal) -> String:
    if v.kind == V_NODES:
        if len(v.nodes) == 0:
            return ""
        return c.string_value(v.nodes[0])
    if v.kind == V_STR:
        return v.s
    if v.kind == V_NUM:
        return _num_str(v.n)
    return "true" if v.b else "false"


def _to_num(c: XCtx, v: XVal) -> Float64:
    if v.kind == V_NUM:
        return v.n
    if v.kind == V_BOOL:
        return 1.0 if v.b else 0.0
    return _str_to_num(_to_str(c, v))


def _compare(c: XCtx, op: Int, l: XVal, r: XVal) -> Bool:
    if l.kind == V_NODES or r.kind == V_NODES:
        if l.kind == V_NODES and r.kind == V_NODES:
            for a in l.nodes:
                for b in r.nodes:
                    if _cmp_scalar(
                        c, op, _vstr(c.string_value(a)), _vstr(c.string_value(b))
                    ):
                        return True
            return False
        if l.kind == V_NODES:
            if r.kind == V_BOOL:
                return _cmp_scalar(c, op, _vbool(len(l.nodes) > 0), r)
            for a in l.nodes:
                if _cmp_scalar(c, op, _vstr(c.string_value(a)), r):
                    return True
            return False
        if l.kind == V_BOOL:
            return _cmp_scalar(c, op, l, _vbool(len(r.nodes) > 0))
        for b in r.nodes:
            if _cmp_scalar(c, op, l, _vstr(c.string_value(b))):
                return True
        return False
    return _cmp_scalar(c, op, l, r)


def _cmp_scalar(c: XCtx, op: Int, l: XVal, r: XVal) -> Bool:
    if op == E_EQ or op == E_NE:
        var eq = False
        if l.kind == V_BOOL or r.kind == V_BOOL:
            eq = _to_bool(l) == _to_bool(r)
        elif l.kind == V_NUM or r.kind == V_NUM:
            eq = _to_num(c, l) == _to_num(c, r)
        else:
            eq = _to_str(c, l) == _to_str(c, r)
        return eq if op == E_EQ else (not eq)
    var a = _to_num(c, l)
    var b = _to_num(c, r)
    if op == E_LT:
        return a < b
    if op == E_LE:
        return a <= b
    if op == E_GT:
        return a > b
    return a >= b


def _eval(e: XExpr, c: XCtx, id: Int, node: Int, pos: Int, size: Int) raises -> XVal:
    var k = e.kind[id]
    if k == E_NUM:
        return _vnum(e.n[id])
    if k == E_STR:
        return _vstr(e.s[id])
    if k == E_OR:
        if _to_bool(_eval(e, c, e.kids[id][0], node, pos, size)):
            return _vbool(True)
        return _vbool(_to_bool(_eval(e, c, e.kids[id][1], node, pos, size)))
    if k == E_AND:
        if not _to_bool(_eval(e, c, e.kids[id][0], node, pos, size)):
            return _vbool(False)
        return _vbool(_to_bool(_eval(e, c, e.kids[id][1], node, pos, size)))
    if k >= E_EQ and k <= E_GE:
        var l = _eval(e, c, e.kids[id][0], node, pos, size)
        var r = _eval(e, c, e.kids[id][1], node, pos, size)
        return _vbool(_compare(c, k, l, r))
    if k >= E_ADD and k <= E_MOD:
        var a = _to_num(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var b = _to_num(c, _eval(e, c, e.kids[id][1], node, pos, size))
        if k == E_ADD:
            return _vnum(a + b)
        if k == E_SUB:
            return _vnum(a - b)
        if k == E_MUL:
            return _vnum(a * b)
        if k == E_DIV:
            return _vnum(a / b)
        if b == 0.0:
            return _vnum(nan[DType.float64]())
        return _vnum(a - b * Float64(Int(a / b)))
    if k == E_NEG:
        return _vnum(-_to_num(c, _eval(e, c, e.kids[id][0], node, pos, size)))
    if k == E_UNION:
        var l = _eval(e, c, e.kids[id][0], node, pos, size)
        var r = _eval(e, c, e.kids[id][1], node, pos, size)
        if l.kind != V_NODES or r.kind != V_NODES:
            raise Error("xpath: union of non node-sets")
        var all = l.nodes.copy()
        for x in r.nodes:
            var seen = False
            for y in all:
                if y == x:
                    seen = True
            if not seen:
                all.append(x)
        var v = XVal(V_NODES)
        v.nodes = all^
        return v^
    if k == E_FUNC:
        return _call(e, c, id, node, pos, size)
    # path
    var cur = List[Int]()
    var mode = e.a[id]
    var first_step = 0
    if mode == 1 or mode == 2:
        cur.append(0)
        if mode == 2:
            cur = _apply_step_axis(c, cur, A_DESC_SELF, NT_NODE, "", "")
    elif mode == 3:
        var fs = e.kids[id][0]
        var pv = _eval(e, c, e.kids[fs][0], node, pos, size)
        if pv.kind != V_NODES:
            if len(e.kids[id]) > 1 or len(e.kids[fs]) > 1:
                raise Error("xpath: path step on a non node-set")
            return pv^
        cur = pv.nodes.copy()
        for pi in range(1, len(e.kids[fs])):
            cur = _filter_preds(e, c, cur, e.kids[fs][pi])
        first_step = 1
    else:
        cur.append(node)
    for si in range(first_step, len(e.kids[id])):
        var s = e.kids[id][si]
        var next = List[Int]()
        for x in cur:
            var cand = List[Int]()
            for y in _axis_nodes(c, x, e.a[s]):
                if _match_test(c, y, e.b[s], e.s[s], e.s2[s], e.a[s]):
                    cand.append(y)
            for p in e.kids[s]:
                cand = _filter_preds_dir(e, c, cand, p)
            for y in cand:
                next.append(y)
        cur = _sorted_doc(c, next)
    var out = XVal(V_NODES)
    out.nodes = cur^
    return out^


def _apply_step_axis(
    c: XCtx, cur: List[Int], axis: Int, nt: Int, name: String, prefix: String
) -> List[Int]:
    var next = List[Int]()
    for x in cur:
        for y in _axis_nodes(c, x, axis):
            if _match_test(c, y, nt, name, prefix, axis):
                next.append(y)
    return _sorted_doc(c, next)


def _filter_preds(e: XExpr, c: XCtx, nodes: List[Int], pred: Int) raises -> List[Int]:
    return _filter_preds_dir(e, c, nodes, pred)


def _filter_preds_dir(
    e: XExpr, c: XCtx, nodes: List[Int], pred: Int
) raises -> List[Int]:
    var out = List[Int]()
    var size = len(nodes)
    for i in range(size):
        var v = _eval(e, c, pred, nodes[i], i + 1, size)
        var keep = False
        if v.kind == V_NUM:
            keep = v.n == Float64(i + 1)
        else:
            keep = _to_bool(v)
        if keep:
            out.append(nodes[i])
    return out^


def _arg_str(
    e: XExpr, c: XCtx, id: Int, i: Int, node: Int, pos: Int, size: Int
) raises -> String:
    if i < len(e.kids[id]):
        return _to_str(c, _eval(e, c, e.kids[id][i], node, pos, size))
    return c.string_value(node)


def _call(e: XExpr, c: XCtx, id: Int, node: Int, pos: Int, size: Int) raises -> XVal:
    var name = e.s[id]
    var nargs = len(e.kids[id])
    if name == "true":
        return _vbool(True)
    if name == "false":
        return _vbool(False)
    if name == "last":
        return _vnum(Float64(size))
    if name == "position":
        return _vnum(Float64(pos))
    if name == "count":
        var v = _eval(e, c, e.kids[id][0], node, pos, size)
        if v.kind != V_NODES:
            raise Error("xpath: count of a non node-set")
        return _vnum(Float64(len(v.nodes)))
    if name == "not":
        return _vbool(not _to_bool(_eval(e, c, e.kids[id][0], node, pos, size)))
    if name == "boolean":
        return _vbool(_to_bool(_eval(e, c, e.kids[id][0], node, pos, size)))
    if name == "string":
        return _vstr(_arg_str(e, c, id, 0, node, pos, size))
    if name == "number":
        if nargs == 0:
            return _vnum(_str_to_num(c.string_value(node)))
        return _vnum(_to_num(c, _eval(e, c, e.kids[id][0], node, pos, size)))
    if name == "string-length":
        var s = _arg_str(e, c, id, 0, node, pos, size)
        var n = 0
        for ch in s.as_bytes():
            if (ch & 0xC0) != 0x80:
                n += 1
        return _vnum(Float64(n))
    if name == "normalize-space":
        var s = _arg_str(e, c, id, 0, node, pos, size)
        var ob = List[UInt8]()
        var in2 = True
        var pend2 = False
        for ch in s.as_bytes():
            if ch == 32 or ch == 9 or ch == 10 or ch == 13:
                if not in2:
                    pend2 = True
                in2 = True
            else:
                if pend2:
                    ob.append(32)
                    pend2 = False
                in2 = False
                ob.append(ch)
        return _vstr(from_bytes(ob))
    if name == "concat":
        var out = String("")
        for i in range(nargs):
            out += _to_str(c, _eval(e, c, e.kids[id][i], node, pos, size))
        return _vstr(out)
    if name == "contains" or name == "starts-with" or name == "ends-with":
        var a = _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var b = _to_str(c, _eval(e, c, e.kids[id][1], node, pos, size))
        var ab = a.as_bytes()
        var bb = b.as_bytes()
        if name == "starts-with":
            return _vbool(len(bb) <= len(ab) and sub(a, 0, len(bb)) == b)
        if name == "ends-with":
            return _vbool(
                len(bb) <= len(ab) and sub(a, len(ab) - len(bb), len(ab)) == b
            )
        return _vbool(_index_of(a, b) >= 0)
    if name == "substring-before" or name == "substring-after":
        var a = _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var b = _to_str(c, _eval(e, c, e.kids[id][1], node, pos, size))
        var at = _index_of(a, b)
        if at < 0:
            return _vstr("")
        if name == "substring-before":
            return _vstr(sub(a, 0, at))
        return _vstr(sub(a, at + b.byte_length(), a.byte_length()))
    if name == "substring":
        var s = _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var st = _round(_to_num(c, _eval(e, c, e.kids[id][1], node, pos, size)))
        var cps = List[String]()
        for cp in s.codepoints():
            cps.append(String(cp))
        var n = Float64(len(cps))
        var end = n + 1.0
        if nargs == 3:
            var ln = _round(_to_num(c, _eval(e, c, e.kids[id][2], node, pos, size)))
            end = st + ln
        var out = String("")
        for i in range(len(cps)):
            var p = Float64(i + 1)
            if p >= st and p < end:
                out += cps[i]
        return _vstr(out)
    if name == "translate":
        var s = _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var from_ = List[String]()
        for cp in _to_str(c, _eval(e, c, e.kids[id][1], node, pos, size)).codepoints():
            from_.append(String(cp))
        var to_ = List[String]()
        for cp in _to_str(c, _eval(e, c, e.kids[id][2], node, pos, size)).codepoints():
            to_.append(String(cp))
        var out = String("")
        for cp in s.codepoints():
            var ch = String(cp)
            var at = -1
            for i in range(len(from_)):
                if from_[i] == ch:
                    at = i
                    break
            if at < 0:
                out += ch
            elif at < len(to_):
                out += to_[at]
        return _vstr(out)
    if name == "lower-case":
        var ob = List[UInt8]()
        for ch in _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size)).as_bytes():
            ob.append(ch + 32 if ch >= 65 and ch <= 90 else ch)
        return _vstr(from_bytes(ob))
    if name == "matches":
        var text = _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var pat = _to_str(c, _eval(e, c, e.kids[id][1], node, pos, size))
        var flags = String("")
        if nargs == 3:
            flags = _to_str(c, _eval(e, c, e.kids[id][2], node, pos, size))
        var rx = Regex(("(?" + flags + ")" if flags.byte_length() > 0 else "") + pat)
        return _vbool(rx.search(text))
    if name == "replace":
        var text = _to_str(c, _eval(e, c, e.kids[id][0], node, pos, size))
        var pat = _to_str(c, _eval(e, c, e.kids[id][1], node, pos, size))
        var rep = _to_str(c, _eval(e, c, e.kids[id][2], node, pos, size))
        var flags = String("")
        if nargs == 4:
            flags = _to_str(c, _eval(e, c, e.kids[id][3], node, pos, size))
        var rx = Regex(("(?" + flags + ")" if flags.byte_length() > 0 else "") + pat)
        var out = String("")
        var at = 0
        var tb = text.as_bytes()
        var last = 0
        while at <= len(tb) and rx.search(text, at):
            var ms = rx.match_start()
            var me = rx.match_end()
            out += sub(text, last, ms) + go_expand(rep, rx, text)
            last = me
            at = me if me > ms else me + 1
            if me == ms:
                if ms < len(tb):
                    out += sub(text, ms, ms + 1)
                    last = ms + 1
        out += sub(text, last, len(tb))
        return _vstr(out)
    if name == "sum":
        var v = _eval(e, c, e.kids[id][0], node, pos, size)
        if v.kind != V_NODES:
            raise Error("xpath: sum of a non node-set")
        var t = Float64(0)
        for x in v.nodes:
            t += _str_to_num(c.string_value(x))
        return _vnum(t)
    if name == "floor" or name == "ceiling" or name == "round":
        var n = _to_num(c, _eval(e, c, e.kids[id][0], node, pos, size))
        if isnan(n) or isinf(n):
            return _vnum(n)
        if name == "floor":
            return _vnum(floor(n))
        if name == "ceiling":
            return _vnum(ceil(n))
        return _vnum(_round(n))
    if name == "name" or name == "local-name" or name == "namespace-uri":
        var target = node
        if nargs == 1:
            var v = _eval(e, c, e.kids[id][0], node, pos, size)
            if v.kind != V_NODES:
                raise Error("xpath: name of a non node-set")
            if len(v.nodes) == 0:
                return _vstr("")
            target = v.nodes[0]
        if name == "namespace-uri":
            if target >= ATTR_BASE:
                return _vstr(c.t.attrs[target % ATTR_BASE][target // ATTR_BASE - 1].ns)
            return _vstr(c.t.ns[target])
        var ty = T_ELEM if target >= ATTR_BASE else c.t.typ[target]
        if ty != T_ELEM:
            return _vstr("")
        var ln = c.local_name(target)
        if name == "name" and target < ATTR_BASE and c.t.prefix[target] != "":
            return _vstr(c.t.prefix[target] + ":" + ln)
        if name == "name" and target >= ATTR_BASE:
            var sp = c.t.attrs[target % ATTR_BASE][target // ATTR_BASE - 1].space
            if sp != "":
                return _vstr(sp + ":" + ln)
        return _vstr(ln)
    raise Error("xpath: unsupported function " + name)


def _round(n: Float64) -> Float64:
    if isnan(n) or isinf(n):
        return n
    return floor(n + 0.5)


def _index_of(s: String, p: String) -> Int:
    var a = s.as_bytes()
    var b = p.as_bytes()
    if len(b) == 0:
        return 0
    var i = 0
    while i + len(b) <= len(a):
        var ok = True
        for k in range(len(b)):
            if a[i + k] != b[k]:
                ok = False
                break
        if ok:
            return i
        i += 1
    return -1


def xpath_nodes(e: XExpr, c: XCtx) raises -> List[Int]:
    """Nodes selected by the expression with the tree's first node as the context."""
    var v = _eval(e, c, e.root, 0, 1, 1)
    if v.kind != V_NODES:
        return List[Int]()
    return v.nodes.copy()
