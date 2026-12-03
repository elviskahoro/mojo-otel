"""A small OTTL subset (COL-070..COL-079). Grammar (see docs/collector.md):

    statement  := editor "(" args ")" [ "where" condition ]
    editor     := set | delete_key | delete_matching_keys | keep_keys
    condition  := or ;  or := and { "or" and } ;  and := not { "and" not }
    not        := "not" not | cmp ;  cmp := value [ ("=="|"!="|"<"|"<="|">"|">=") value ]
    value      := literal | path | converter "(" args ")" | "[" values "]" | "(" condition ")"
    literal    := "string" | int | float | true | false | nil | SEVERITY_NUMBER_*
    path       := [ctx "."] field {"." field} { "[" key "]" }

Contexts: log, span, metric, datapoint (plus `resource`, `scope` /
`instrumentation_scope` paths everywhere and a per-item `cache` map).
Converters: IsString IsMap IsList IsBool IsInt IsDouble Len IsMatch
ConvertCase Substring ExtractPatterns Concat String Int. Not implemented:
merge_maps, flatten, ParseJSON, time/duration functions, named arguments.

Evaluation works on a copy of the current item held in `OttlEnv`; the caller
loads the item, runs statements, and stores it back.
"""

from std.memory import ArcPointer
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.util import from_bytes, hex_of, lower, starts_with, sub, upper
from mojo_otel.collector.yaml import parse_float
from mojo_otel.sdk.metrics import (
    ExpHistogramDataPoint,
    HistogramDataPoint,
    Metric,
    NumberDataPoint,
    SummaryDataPoint,
)
from mojo_otel.sdk.trace import Span
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogRecord,
    Resource,
    Scope,
    any_equal,
)


struct Ctx:
    comptime LOG = 0
    comptime SPAN = 1
    comptime METRIC = 2
    comptime DATAPOINT = 3

    @staticmethod
    def name(c: Int) -> String:
        if c == Self.LOG:
            return "log"
        if c == Self.SPAN:
            return "span"
        if c == Self.METRIC:
            return "metric"
        return "datapoint"

    @staticmethod
    def parse(s: String) -> Int:
        if s == "log":
            return Self.LOG
        if s == "span":
            return Self.SPAN
        if s == "metric":
            return Self.METRIC
        if s == "datapoint":
            return Self.DATAPOINT
        return -1


struct ErrorMode:
    comptime IGNORE = 0
    comptime SILENT = 1
    comptime PROPAGATE = 2

    @staticmethod
    def parse(s: String) raises -> Int:
        if s == "" or s == "propagate":
            return Self.PROPAGATE
        if s == "ignore":
            return Self.IGNORE
        if s == "silent":
            return Self.SILENT
        raise Error("error_mode must be ignore, silent or propagate, got '" + s + "'")


# ---------------------------------------------------------------------------
# lexer

comptime _T_IDENT = 0
comptime _T_STR = 1
comptime _T_INT = 2
comptime _T_FLOAT = 3
comptime _T_PUNCT = 4
comptime _T_END = 5


struct _Tok(Copyable, Movable):
    var kind: Int
    var text: String
    var ival: Int
    var fval: Float64
    var pos: Int

    def __init__(out self, kind: Int, text: String, pos: Int, ival: Int = 0, fval: Float64 = 0.0):
        self.kind = kind
        self.text = text
        self.ival = ival
        self.fval = fval
        self.pos = pos


def _lex(s: String) raises -> List[_Tok]:
    var b = s.as_bytes()
    var n = len(b)
    var toks = List[_Tok]()
    var i = 0
    while i < n:
        var c = b[i]
        if c == 32 or c == 9 or c == 10 or c == 13:
            i += 1
        elif c == 34:
            var out = List[UInt8]()
            var j = i + 1
            var closed = False
            while j < n:
                if b[j] == 92 and j + 1 < n:
                    var e = b[j + 1]
                    if e == 34 or e == 92:
                        out.append(e)
                    elif e == 110:
                        out.append(10)
                    elif e == 116:
                        out.append(9)
                    elif e == 114:
                        out.append(13)
                    else:
                        out.append(92)
                        out.append(e)
                    j += 2
                elif b[j] == 34:
                    closed = True
                    break
                else:
                    out.append(b[j])
                    j += 1
            if not closed:
                raise Error("unterminated string at " + String(i))
            toks.append(_Tok(_T_STR, from_bytes(out), i))
            i = j + 1
        elif (c >= 48 and c <= 57) or (c == 45 and i + 1 < n and b[i + 1] >= 48 and b[i + 1] <= 57 and (len(toks) == 0 or toks[len(toks) - 1].kind == _T_PUNCT and toks[len(toks) - 1].text != ")" and toks[len(toks) - 1].text != "]")):
            var j = i + 1
            var is_f = False
            while j < n and ((b[j] >= 48 and b[j] <= 57) or b[j] == 46 or b[j] == 101 or b[j] == 69):
                if b[j] == 46 or b[j] == 101 or b[j] == 69:
                    is_f = True
                j += 1
            var t = sub(s, i, j)
            if is_f:
                var f = parse_float(t)
                if not f:
                    raise Error("bad number '" + t + "'")
                toks.append(_Tok(_T_FLOAT, t, i, 0, f.value()))
            else:
                var v = 0
                var k = 1 if c == 45 else 0
                while k < len(t.as_bytes()):
                    v = v * 10 + Int(t.as_bytes()[k] - 48)
                    k += 1
                toks.append(_Tok(_T_INT, t, i, -v if c == 45 else v))
            i = j
        elif (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95:
            var j = i + 1
            while j < n and ((b[j] >= 65 and b[j] <= 90) or (b[j] >= 97 and b[j] <= 122) or (b[j] >= 48 and b[j] <= 57) or b[j] == 95):
                j += 1
            toks.append(_Tok(_T_IDENT, sub(s, i, j), i))
            i = j
        else:
            var two = sub(s, i, i + 2)
            if two == "==" or two == "!=" or two == "<=" or two == ">=":
                toks.append(_Tok(_T_PUNCT, two, i))
                i += 2
            elif c == 40 or c == 41 or c == 91 or c == 93 or c == 44 or c == 46 or c == 60 or c == 62 or c == 61:
                toks.append(_Tok(_T_PUNCT, sub(s, i, i + 1), i))
                i += 1
            else:
                raise Error("unexpected character '" + sub(s, i, i + 1) + "' at " + String(i))
    toks.append(_Tok(_T_END, "", n))
    return toks^


# ---------------------------------------------------------------------------
# AST arena

comptime _N_LIT = 0
comptime _N_PATH = 1
comptime _N_CALL = 2
comptime _N_LIST = 3
comptime _N_CMP = 4
comptime _N_AND = 5
comptime _N_OR = 6
comptime _N_NOT = 7

comptime _R_ITEM = 0
comptime _R_RESOURCE = 1
comptime _R_SCOPE = 2
comptime _R_METRIC = 3


struct Arena(Movable):
    var kind: List[Int]
    var sval: List[String]
    var lit: List[AnyValue]
    var kids: List[List[Int]]
    var fields: List[List[String]]
    var root: List[Int]
    var rx: List[Int]
    var regexes: List[Regex]

    def __init__(out self):
        self.kind = List[Int]()
        self.sval = List[String]()
        self.lit = List[AnyValue]()
        self.kids = List[List[Int]]()
        self.fields = List[List[String]]()
        self.root = List[Int]()
        self.rx = List[Int]()
        self.regexes = List[Regex]()

    def add(mut self, kind: Int, sval: String = "") -> Int:
        self.kind.append(kind)
        self.sval.append(sval)
        self.lit.append(AnyValue(0))
        self.kids.append(List[Int]())
        self.fields.append(List[String]())
        self.root.append(0)
        self.rx.append(-1)
        return len(self.kind) - 1


struct Statement(Copyable, Movable):
    var editor: String
    var args: List[Int]
    var where: Int  # node id or -1
    var text: String

    def __init__(out self, editor: String, text: String):
        self.editor = editor
        self.args = List[Int]()
        self.where = -1
        self.text = text


struct _Parser(Movable):
    var toks: List[_Tok]
    var i: Int
    var ctx: Int
    var src: String
    var arena: Arena

    def __init__(out self, src: String, ctx: Int) raises:
        self.toks = _lex(src)
        self.i = 0
        self.ctx = ctx
        self.src = src
        self.arena = Arena()

    def err(self, msg: String) -> Error:
        return Error("ottl: " + msg + " in '" + self.src + "'")

    def take_arena(mut self) -> Arena:
        var a = self.arena^
        self.arena = Arena()
        return a^

    def cur(self) -> _Tok:
        return self.toks[self.i].copy()

    def is_punct(self, p: String) -> Bool:
        return self.toks[self.i].kind == _T_PUNCT and self.toks[self.i].text == p

    def is_word(self, w: String) -> Bool:
        return self.toks[self.i].kind == _T_IDENT and self.toks[self.i].text == w

    def expect(mut self, p: String) raises:
        if not self.is_punct(p):
            raise self.err("expected '" + p + "' at " + String(self.toks[self.i].pos) + ", got '" + self.toks[self.i].text + "'")
        self.i += 1

    def parse_statement(mut self) raises -> Statement:
        var t = self.cur()
        if t.kind != _T_IDENT:
            raise self.err("expected an editor name")
        self.i += 1
        var name = t.text
        if not (name == "set" or name == "delete_key" or name == "delete_matching_keys" or name == "keep_keys"):
            raise self.err("unknown editor '" + name + "'")
        var st = Statement(name, self.src)
        self.expect("(")
        if not self.is_punct(")"):
            while True:
                st.args.append(self.parse_value())
                if self.is_punct(","):
                    self.i += 1
                    continue
                break
        self.expect(")")
        var want = 2
        if name == "keep_keys" or name == "delete_key" or name == "delete_matching_keys" or name == "set":
            want = 2
        if len(st.args) != want:
            raise self.err("editor " + name + " takes " + String(want) + " arguments, got " + String(len(st.args)))
        if self.arena.kind[st.args[0]] != _N_PATH:
            raise self.err("first argument of " + name + " must be a path")
        if self.is_word("where"):
            self.i += 1
            st.where = self.parse_or()
        if self.cur().kind != _T_END:
            raise self.err("unexpected '" + self.cur().text + "' at " + String(self.cur().pos))
        return st^

    def parse_condition(mut self) raises -> Int:
        var n = self.parse_or()
        if self.cur().kind != _T_END:
            raise self.err("unexpected '" + self.cur().text + "' at " + String(self.cur().pos))
        return n

    def parse_or(mut self) raises -> Int:
        var l = self.parse_and()
        while self.is_word("or"):
            self.i += 1
            var r = self.parse_and()
            var n = self.arena.add(_N_OR)
            self.arena.kids[n].append(l)
            self.arena.kids[n].append(r)
            l = n
        return l

    def parse_and(mut self) raises -> Int:
        var l = self.parse_not()
        while self.is_word("and"):
            self.i += 1
            var r = self.parse_not()
            var n = self.arena.add(_N_AND)
            self.arena.kids[n].append(l)
            self.arena.kids[n].append(r)
            l = n
        return l

    def parse_not(mut self) raises -> Int:
        if self.is_word("not"):
            self.i += 1
            var c = self.parse_not()
            var n = self.arena.add(_N_NOT)
            self.arena.kids[n].append(c)
            return n
        return self.parse_cmp()

    def parse_cmp(mut self) raises -> Int:
        var l = self.parse_value()
        var t = self.cur()
        if t.kind == _T_PUNCT and (t.text == "==" or t.text == "!=" or t.text == "<" or t.text == "<=" or t.text == ">" or t.text == ">="):
            self.i += 1
            var r = self.parse_value()
            var n = self.arena.add(_N_CMP, t.text)
            self.arena.kids[n].append(l)
            self.arena.kids[n].append(r)
            return n
        return l

    def lit(mut self, v: AnyValue) -> Int:
        var n = self.arena.add(_N_LIT)
        self.arena.lit[n] = v.copy()
        return n

    def parse_value(mut self) raises -> Int:
        var t = self.cur()
        if t.kind == _T_STR:
            self.i += 1
            return self.lit(AnyValue(t.text))
        if t.kind == _T_INT:
            self.i += 1
            return self.lit(AnyValue(t.ival))
        if t.kind == _T_FLOAT:
            self.i += 1
            return self.lit(AnyValue(t.fval))
        if t.kind == _T_PUNCT and t.text == "(":
            self.i += 1
            var n = self.parse_or()
            self.expect(")")
            return n
        if t.kind == _T_PUNCT and t.text == "[":
            self.i += 1
            var n = self.arena.add(_N_LIST)
            if not self.is_punct("]"):
                while True:
                    var e = self.parse_value()
                    self.arena.kids[n].append(e)
                    if self.is_punct(","):
                        self.i += 1
                        continue
                    break
            self.expect("]")
            return n
        if t.kind != _T_IDENT:
            raise self.err("unexpected '" + t.text + "' at " + String(t.pos))
        var w = t.text
        if w == "true" or w == "false":
            self.i += 1
            return self.lit(AnyValue(w == "true"))
        if w == "nil":
            self.i += 1
            return self.lit(AnyValue.empty())
        if starts_with(w, "SEVERITY_NUMBER_"):
            self.i += 1
            var sev = _severity_const(sub(w, 16, w.byte_length()))
            if sev < 0:
                raise self.err("unknown constant " + w)
            return self.lit(AnyValue(sev))
        var next = self.toks[self.i + 1].copy()
        if next.kind == _T_PUNCT and next.text == "(":
            return self.parse_call()
        return self.parse_path()

    def parse_call(mut self) raises -> Int:
        var name = self.cur().text
        self.i += 2
        var n = self.arena.add(_N_CALL, name)
        if not self.is_punct(")"):
            while True:
                var a = self.parse_or()
                self.arena.kids[n].append(a)
                if self.is_punct(","):
                    self.i += 1
                    continue
                break
        self.expect(")")
        var argc = len(self.arena.kids[n])
        var lo = -1
        var hi = -1
        if name == "IsString" or name == "IsMap" or name == "IsList" or name == "IsBool" or name == "IsInt" or name == "IsDouble" or name == "Len" or name == "String" or name == "Int":
            lo = 1
            hi = 1
        elif name == "IsMatch" or name == "ExtractPatterns" or name == "ConvertCase":
            lo = 2
            hi = 2
        elif name == "Substring":
            lo = 2
            hi = 3
        elif name == "Concat":
            lo = 2
            hi = 2
        else:
            raise self.err("unknown function '" + name + "'")
        if argc < lo or argc > hi:
            raise self.err("function " + name + " takes " + String(lo) + (" arguments" if lo == hi else "-" + String(hi) + " arguments") + ", got " + String(argc))
        if name == "IsMatch" or name == "ExtractPatterns":
            var pa = self.arena.kids[n][1]
            if self.arena.kind[pa] == _N_LIT and self.arena.lit[pa].kind == AnyValue.STR:
                try:
                    self.arena.regexes.append(Regex(self.arena.lit[pa].s))
                except e:
                    raise self.err(String(e))
                self.arena.rx[n] = len(self.arena.regexes) - 1
        return n

    def parse_path(mut self) raises -> Int:
        var n = self.arena.add(_N_PATH)
        var segs = List[String]()
        segs.append(self.cur().text)
        self.i += 1
        while self.is_punct(".") and self.toks[self.i + 1].kind == _T_IDENT:
            segs.append(self.toks[self.i + 1].text)
            self.i += 2
        var first = segs[0]
        var root = _R_ITEM
        var start = 0
        if first == "resource":
            root = _R_RESOURCE
            start = 1
        elif first == "scope" or first == "instrumentation_scope":
            root = _R_SCOPE
            start = 1
        elif first == "metric" and self.ctx == Ctx.DATAPOINT:
            root = _R_METRIC
            start = 1
        elif first == Ctx.name(self.ctx):
            start = 1
        elif Ctx.parse(first) >= 0:
            raise self.err("path '" + first + "...' is not valid in the " + Ctx.name(self.ctx) + " context")
        self.arena.root[n] = root
        for k in range(start, len(segs)):
            self.arena.fields[n].append(segs[k])
        while self.is_punct("["):
            self.i += 1
            var key = self.parse_value()
            self.expect("]")
            self.arena.kids[n].append(key)
        if len(self.arena.fields[n]) == 0:
            raise self.err("path '" + first + "' needs a field")
        # validate the field against the context
        var ok = _valid_path(root, self.ctx, self.arena.fields[n])
        if not ok:
            raise self.err("unknown path '" + _join(segs) + "' for context " + Ctx.name(self.ctx))
        return n


def _join(l: List[String]) -> String:
    var s = String("")
    for i in range(len(l)):
        s += ("." if i > 0 else "") + l[i]
    return s^


def _severity_const(name: String) -> Int:
    var base = name
    var add = 0
    var b = name.as_bytes()
    if len(b) > 0 and b[len(b) - 1] >= 50 and b[len(b) - 1] <= 52:
        add = Int(b[len(b) - 1]) - 49
        base = sub(name, 0, name.byte_length() - 1)
    if name == "UNSPECIFIED":
        return 0
    if base == "TRACE":
        return 1 + add
    if base == "DEBUG":
        return 5 + add
    if base == "INFO":
        return 9 + add
    if base == "WARN":
        return 13 + add
    if base == "ERROR":
        return 17 + add
    if base == "FATAL":
        return 21 + add
    return -1


def _valid_path(root: Int, ctx: Int, f: List[String]) -> Bool:
    var j = _join(f)
    if root == _R_RESOURCE:
        return j == "attributes" or j == "dropped_attributes_count" or j == "schema_url"
    if root == _R_SCOPE:
        return j == "name" or j == "version" or j == "attributes" or j == "schema_url" or j == "dropped_attributes_count"
    if j == "cache":
        return root == _R_ITEM
    if root == _R_METRIC or ctx == Ctx.METRIC:
        return j == "name" or j == "description" or j == "unit" or j == "type" or j == "is_monotonic" or j == "aggregation_temporality"
    if ctx == Ctx.LOG:
        return (
            j == "body" or j == "body.string" or j == "severity_text" or j == "severity_number"
            or j == "time_unix_nano" or j == "observed_time_unix_nano" or j == "attributes"
            or j == "trace_id.string" or j == "span_id.string" or j == "flags"
            or j == "dropped_attributes_count"
        )
    if ctx == Ctx.SPAN:
        return (
            j == "name" or j == "kind" or j == "trace_state" or j == "status.code" or j == "status.message"
            or j == "start_time_unix_nano" or j == "end_time_unix_nano" or j == "attributes"
            or j == "trace_id.string" or j == "span_id.string" or j == "parent_span_id.string"
            or j == "dropped_attributes_count" or j == "dropped_events_count" or j == "dropped_links_count"
            or j == "flags"
        )
    return (
        j == "attributes" or j == "time_unix_nano" or j == "start_time_unix_nano" or j == "value_int"
        or j == "value_double" or j == "count" or j == "sum" or j == "flags"
    )


# ---------------------------------------------------------------------------
# compiled blocks


struct OttlBlock(Movable):
    """Statements (and optional OR-ed conditions) sharing a context and
    error mode: one entry of `log_statements:` etc."""

    var ctx: Int
    var error_mode: Int
    var arena: Arena
    var statements: List[Statement]
    var conditions: List[Int]
    var errors_ignored: Int

    def __init__(out self, ctx: Int, error_mode: Int):
        self.ctx = ctx
        self.error_mode = error_mode
        self.arena = Arena()
        self.statements = List[Statement]()
        self.conditions = List[Int]()
        self.errors_ignored = 0

    def add_statement(mut self, text: String) raises:
        var p = _Parser(text, self.ctx)
        p.arena = self.arena^
        self.arena = Arena()
        try:
            var st = p.parse_statement()
            self.arena = p.take_arena()
            self.statements.append(st^)
        except e:
            self.arena = p.take_arena()
            raise e^

    def add_condition(mut self, text: String) raises:
        var p = _Parser(text, self.ctx)
        p.arena = self.arena^
        self.arena = Arena()
        try:
            var c = p.parse_condition()
            self.arena = p.take_arena()
            self.conditions.append(c)
        except e:
            self.arena = p.take_arena()
            raise e^


# ---------------------------------------------------------------------------
# evaluation environment


struct OttlEnv(Movable):
    var ctx: Int
    var resource: Resource
    var scope: Scope
    var log: LogRecord
    var span: Span
    var metric: Metric
    var dp_attrs: List[KeyValue]
    var dp_is_int: Bool
    var dp_int: Int
    var dp_double: Float64
    var dp_time: UInt64
    var dp_start: UInt64
    var dp_count: UInt64
    var dp_sum: Float64
    var dp_flags: UInt32
    var cache: AnyValue

    def __init__(out self, ctx: Int):
        self.ctx = ctx
        self.resource = Resource()
        self.scope = Scope()
        self.log = LogRecord("")
        self.span = Span("", List[UInt8](), List[UInt8]())
        self.metric = Metric("")
        self.dp_attrs = List[KeyValue]()
        self.dp_is_int = True
        self.dp_int = 0
        self.dp_double = 0.0
        self.dp_time = 0
        self.dp_start = 0
        self.dp_count = 0
        self.dp_sum = 0.0
        self.dp_flags = 0
        self.cache = AnyValue.map()

    def reset_cache(mut self):
        self.cache = AnyValue.map()


def _kv_find(l: List[KeyValue], key: String) -> Int:
    for i in range(len(l)):
        if l[i].key == key:
            return i
    return -1


def attrs_to_map(l: List[KeyValue]) -> AnyValue:
    var m = AnyValue.map()
    for i in range(len(l)):
        m.put(l[i].key, l[i].value)
    return m^


def map_to_attrs(m: AnyValue) -> List[KeyValue]:
    var out = List[KeyValue]()
    for i in range(len(m.keys)):
        out.append(KeyValue(m.keys[i], m.items[i][]))
    return out^


def _any_hex(b: List[UInt8]) -> AnyValue:
    return AnyValue(hex_of(b))


def _lookup_keys(v: AnyValue, keys: List[AnyValue], start: Int) raises -> AnyValue:
    var cur = v.copy()
    for k in range(start, len(keys)):
        if cur.kind == AnyValue.MAP and keys[k].kind == AnyValue.STR:
            var idx = -1
            for i in range(len(cur.keys)):
                if cur.keys[i] == keys[k].s:
                    idx = i
                    break
            if idx < 0:
                return AnyValue.empty()
            var nxt = cur.items[idx][].copy()
            cur = nxt^
        elif cur.kind == AnyValue.ARRAY and keys[k].kind == AnyValue.INT:
            var i = keys[k].i
            if i < 0 or i >= len(cur.items):
                return AnyValue.empty()
            var nxt = cur.items[i][].copy()
            cur = nxt^
        else:
            return AnyValue.empty()
    return cur^


def _eval_keys(mut a: Arena, n: Int, mut env: OttlEnv) raises -> List[AnyValue]:
    var out = List[AnyValue]()
    for k in range(len(a.kids[n])):
        out.append(eval_node(a, a.kids[n][k], env))
    return out^


def _attr_list_ref(mut env: OttlEnv, root: Int) -> Int:
    return 0


def _get_attr_list(env: OttlEnv, root: Int) -> List[KeyValue]:
    if root == _R_RESOURCE:
        return env.resource.attributes.copy()
    if root == _R_SCOPE:
        return env.scope.attributes.copy()
    if env.ctx == Ctx.LOG:
        return env.log.attributes.copy()
    if env.ctx == Ctx.SPAN:
        return env.span.attributes.copy()
    if env.ctx == Ctx.DATAPOINT:
        return env.dp_attrs.copy()
    return env.metric.metadata.copy()


def _get_path(mut a: Arena, n: Int, mut env: OttlEnv) raises -> AnyValue:
    var root = a.root[n]
    var j = _join(a.fields[n])
    var keys = _eval_keys(a, n, env)
    if j == "attributes":
        var l = _get_attr_list(env, root)
        if len(keys) == 0:
            return attrs_to_map(l)
        if keys[0].kind != AnyValue.STR:
            raise Error("ottl: attribute key must be a string")
        var i = _kv_find(l, keys[0].s)
        if i < 0:
            return AnyValue.empty()
        return _lookup_keys(l[i].value, keys, 1)
    if j == "cache":
        return _lookup_keys(env.cache, keys, 0)
    if len(keys) > 0:
        raise Error("ottl: path '" + j + "' cannot be indexed")
    if root == _R_RESOURCE:
        if j == "schema_url":
            return AnyValue(env.resource.schema_url)
        return AnyValue(env.resource.dropped_attributes_count)
    if root == _R_SCOPE:
        if j == "name":
            return AnyValue(env.scope.name)
        if j == "version":
            return AnyValue(env.scope.version)
        if j == "schema_url":
            return AnyValue(env.scope.schema_url)
        return AnyValue(env.scope.dropped_attributes_count)
    if root == _R_METRIC or env.ctx == Ctx.METRIC:
        if j == "name":
            return AnyValue(env.metric.name)
        if j == "description":
            return AnyValue(env.metric.description)
        if j == "unit":
            return AnyValue(env.metric.unit)
        if j == "type":
            return AnyValue(env.metric.kind)
        if j == "is_monotonic":
            return AnyValue(env.metric.is_monotonic)
        return AnyValue(env.metric.temporality)
    if env.ctx == Ctx.LOG:
        ref r = env.log
        if j == "body":
            if r.has_body_value:
                return r.body_value.copy()
            return AnyValue(r.body)
        if j == "body.string":
            if r.has_body_value:
                return AnyValue.empty() if r.body_value.kind != AnyValue.STR else AnyValue(r.body_value.s)
            return AnyValue(r.body)
        if j == "severity_text":
            return AnyValue(r.severity_text)
        if j == "severity_number":
            return AnyValue(r.severity_number)
        if j == "time_unix_nano":
            return AnyValue(Int(r.time_unix_nano))
        if j == "observed_time_unix_nano":
            return AnyValue(Int(r.observed_time_unix_nano))
        if j == "trace_id.string":
            return _any_hex(r.trace_id)
        if j == "span_id.string":
            return _any_hex(r.span_id)
        if j == "flags":
            return AnyValue(Int(r.flags))
        return AnyValue(r.dropped_attributes_count)
    if env.ctx == Ctx.SPAN:
        ref s = env.span
        if j == "name":
            return AnyValue(s.name)
        if j == "kind":
            return AnyValue(s.kind)
        if j == "trace_state":
            return AnyValue(s.trace_state)
        if j == "status.code":
            return AnyValue(s.status.code)
        if j == "status.message":
            return AnyValue(s.status.message)
        if j == "start_time_unix_nano":
            return AnyValue(Int(s.start_time_unix_nano))
        if j == "end_time_unix_nano":
            return AnyValue(Int(s.end_time_unix_nano))
        if j == "trace_id.string":
            return _any_hex(s.trace_id)
        if j == "span_id.string":
            return _any_hex(s.span_id)
        if j == "parent_span_id.string":
            return _any_hex(s.parent_span_id)
        if j == "flags":
            return AnyValue(Int(s.flags))
        if j == "dropped_events_count":
            return AnyValue(s.dropped_events_count)
        if j == "dropped_links_count":
            return AnyValue(s.dropped_links_count)
        return AnyValue(s.dropped_attributes_count)
    # datapoint
    if j == "time_unix_nano":
        return AnyValue(Int(env.dp_time))
    if j == "start_time_unix_nano":
        return AnyValue(Int(env.dp_start))
    if j == "value_int":
        return AnyValue(env.dp_int) if env.dp_is_int else AnyValue.empty()
    if j == "value_double":
        return AnyValue.empty() if env.dp_is_int else AnyValue(env.dp_double)
    if j == "count":
        return AnyValue(Int(env.dp_count))
    if j == "sum":
        return AnyValue(env.dp_sum)
    return AnyValue(Int(env.dp_flags))


def _set_in(mut root: AnyValue, keys: List[AnyValue], start: Int, v: AnyValue) raises:
    """Set root[keys[start:]] = v, creating maps along the way."""
    if start >= len(keys):
        root = v.copy()
        return
    var k = keys[start].copy()
    if k.kind == AnyValue.STR:
        if root.kind != AnyValue.MAP:
            if root.kind == AnyValue.EMPTY:
                root = AnyValue.map()
            else:
                raise Error("ottl: cannot index a " + String(root.kind) + " value with a string key")
        var idx = -1
        for i in range(len(root.keys)):
            if root.keys[i] == k.s:
                idx = i
                break
        if idx < 0:
            var child = AnyValue.empty()
            _set_in(child, keys, start + 1, v)
            root.put(k.s, child)
        else:
            var child = root.items[idx][].copy()
            _set_in(child, keys, start + 1, v)
            root.items[idx] = ArcPointerAnyValue(child^)
    elif k.kind == AnyValue.INT and root.kind == AnyValue.ARRAY and k.i >= 0 and k.i < len(root.items):
        var child = root.items[k.i][].copy()
        _set_in(child, keys, start + 1, v)
        root.items[k.i] = ArcPointerAnyValue(child^)
    else:
        raise Error("ottl: bad index")


comptime ArcPointerAnyValue = ArcPointer[AnyValue]


def _set_attr_list(mut env: OttlEnv, root: Int, var l: List[KeyValue]):
    if root == _R_RESOURCE:
        env.resource.attributes = l^
    elif root == _R_SCOPE:
        env.scope.attributes = l^
    elif env.ctx == Ctx.LOG:
        env.log.attributes = l^
    elif env.ctx == Ctx.SPAN:
        env.span.attributes = l^
    elif env.ctx == Ctx.DATAPOINT:
        env.dp_attrs = l^
    else:
        env.metric.metadata = l^


def _want_str(v: AnyValue, what: String) raises -> String:
    if v.kind != AnyValue.STR:
        raise Error("ottl: " + what + " expects a string")
    return v.s


def _want_int(v: AnyValue, what: String) raises -> Int:
    if v.kind != AnyValue.INT:
        raise Error("ottl: " + what + " expects an int")
    return v.i


def _set_path(mut a: Arena, n: Int, mut env: OttlEnv, v: AnyValue) raises:
    var root = a.root[n]
    var j = _join(a.fields[n])
    var keys = _eval_keys(a, n, env)
    if v.kind == AnyValue.EMPTY:
        return  # setting nil is a no-op
    if j == "attributes":
        var l = _get_attr_list(env, root)
        if len(keys) == 0:
            if v.kind != AnyValue.MAP:
                raise Error("ottl: attributes can only be set to a map")
            _set_attr_list(env, root, map_to_attrs(v))
            return
        if keys[0].kind != AnyValue.STR:
            raise Error("ottl: attribute key must be a string")
        var i = _kv_find(l, keys[0].s)
        if i < 0:
            var nv = AnyValue.empty()
            _set_in(nv, keys, 1, v)
            l.append(KeyValue(keys[0].s, nv))
        else:
            var nv = l[i].value.copy()
            _set_in(nv, keys, 1, v)
            l[i] = KeyValue(keys[0].s, nv)
        _set_attr_list(env, root, l^)
        return
    if j == "cache":
        if len(keys) == 0:
            if v.kind != AnyValue.MAP:
                raise Error("ottl: cache can only be set to a map")
            env.cache = v.copy()
        else:
            _set_in(env.cache, keys, 0, v)
        return
    if len(keys) > 0:
        raise Error("ottl: path '" + j + "' cannot be indexed")
    if root == _R_RESOURCE:
        if j == "schema_url":
            env.resource.schema_url = _want_str(v, j)
        else:
            env.resource.dropped_attributes_count = _want_int(v, j)
        return
    if root == _R_SCOPE:
        if j == "name":
            env.scope.name = _want_str(v, j)
        elif j == "version":
            env.scope.version = _want_str(v, j)
        elif j == "schema_url":
            env.scope.schema_url = _want_str(v, j)
        else:
            env.scope.dropped_attributes_count = _want_int(v, j)
        return
    if root == _R_METRIC or env.ctx == Ctx.METRIC:
        if j == "name":
            env.metric.name = _want_str(v, j)
        elif j == "description":
            env.metric.description = _want_str(v, j)
        elif j == "unit":
            env.metric.unit = _want_str(v, j)
        else:
            raise Error("ottl: metric." + j + " is read-only")
        return
    if env.ctx == Ctx.LOG:
        if j == "body":
            if v.kind == AnyValue.STR:
                env.log.body = v.s
                env.log.has_body_value = False
            else:
                env.log.set_body(v)
        elif j == "severity_text":
            env.log.severity_text = _want_str(v, j)
        elif j == "severity_number":
            env.log.severity_number = _want_int(v, j)
        elif j == "time_unix_nano":
            env.log.time_unix_nano = UInt64(_want_int(v, j))
        elif j == "observed_time_unix_nano":
            env.log.observed_time_unix_nano = UInt64(_want_int(v, j))
        elif j == "flags":
            env.log.flags = UInt32(_want_int(v, j))
        elif j == "dropped_attributes_count":
            env.log.dropped_attributes_count = _want_int(v, j)
        else:
            raise Error("ottl: log." + j + " is read-only")
        return
    if env.ctx == Ctx.SPAN:
        if j == "name":
            env.span.name = _want_str(v, j)
        elif j == "kind":
            env.span.kind = _want_int(v, j)
        elif j == "trace_state":
            env.span.trace_state = _want_str(v, j)
        elif j == "status.code":
            env.span.status.code = _want_int(v, j)
        elif j == "status.message":
            env.span.status.message = _want_str(v, j)
        elif j == "start_time_unix_nano":
            env.span.start_time_unix_nano = UInt64(_want_int(v, j))
        elif j == "end_time_unix_nano":
            env.span.end_time_unix_nano = UInt64(_want_int(v, j))
        elif j == "flags":
            env.span.flags = UInt32(_want_int(v, j))
        else:
            raise Error("ottl: span." + j + " is read-only")
        return
    if j == "time_unix_nano":
        env.dp_time = UInt64(_want_int(v, j))
    elif j == "start_time_unix_nano":
        env.dp_start = UInt64(_want_int(v, j))
    elif j == "value_int":
        env.dp_int = _want_int(v, j)
        env.dp_is_int = True
    elif j == "value_double":
        if v.kind == AnyValue.INT:
            env.dp_double = Float64(v.i)
        elif v.kind == AnyValue.DOUBLE:
            env.dp_double = v.d
        else:
            raise Error("ottl: value_double expects a number")
        env.dp_is_int = False
    elif j == "count":
        env.dp_count = UInt64(_want_int(v, j))
    elif j == "sum":
        if v.kind == AnyValue.INT:
            env.dp_sum = Float64(v.i)
        elif v.kind == AnyValue.DOUBLE:
            env.dp_sum = v.d
        else:
            raise Error("ottl: sum expects a number")
    else:
        env.dp_flags = UInt32(_want_int(v, j))


def _is_num(v: AnyValue) -> Bool:
    return v.kind == AnyValue.INT or v.kind == AnyValue.DOUBLE


def _num(v: AnyValue) -> Float64:
    return Float64(v.i) if v.kind == AnyValue.INT else v.d


def values_equal(l: AnyValue, r: AnyValue) -> Bool:
    if l.kind == AnyValue.EMPTY or r.kind == AnyValue.EMPTY:
        return l.kind == r.kind
    if _is_num(l) and _is_num(r):
        if l.kind == AnyValue.INT and r.kind == AnyValue.INT:
            return l.i == r.i
        return _num(l) == _num(r)
    return any_equal(l, r)


def _compare(op: String, l: AnyValue, r: AnyValue) raises -> Bool:
    if op == "==":
        return values_equal(l, r)
    if op == "!=":
        return not values_equal(l, r)
    var c = 0
    if _is_num(l) and _is_num(r):
        var x = _num(l)
        var y = _num(r)
        c = -1 if x < y else (1 if x > y else 0)
    elif l.kind == AnyValue.STR and r.kind == AnyValue.STR:
        c = -1 if l.s < r.s else (1 if l.s > r.s else 0)
    else:
        raise Error("ottl: cannot order these values with " + op)
    if op == "<":
        return c < 0
    if op == "<=":
        return c <= 0
    if op == ">":
        return c > 0
    return c >= 0


def _to_string(v: AnyValue) -> String:
    if v.kind == AnyValue.STR:
        return v.s
    if v.kind == AnyValue.INT:
        return String(v.i)
    if v.kind == AnyValue.DOUBLE:
        return String(v.d)
    if v.kind == AnyValue.BOOL:
        return "true" if v.i != 0 else "false"
    if v.kind == AnyValue.EMPTY:
        return ""
    return "<" + String(v.kind) + ">"


def _truth(v: AnyValue) raises -> Bool:
    if v.kind != AnyValue.BOOL:
        raise Error("ottl: condition is not a boolean")
    return v.i != 0


def _regex_for(mut a: Arena, n: Int, mut env: OttlEnv) raises -> Int:
    """Index into a.regexes (compiling a non-literal pattern on the spot)."""
    if a.rx[n] >= 0:
        return a.rx[n]
    var p = eval_node(a, a.kids[n][1], env)
    a.regexes.append(Regex(_want_str(p, "pattern")))
    return len(a.regexes) - 1


def eval_node(mut a: Arena, n: Int, mut env: OttlEnv) raises -> AnyValue:
    var k = a.kind[n]
    if k == _N_LIT:
        return a.lit[n].copy()
    if k == _N_PATH:
        return _get_path(a, n, env)
    if k == _N_LIST:
        var arr = AnyValue.array()
        for i in range(len(a.kids[n])):
            arr.append(eval_node(a, a.kids[n][i], env))
        return arr^
    if k == _N_NOT:
        return AnyValue(not _truth(eval_node(a, a.kids[n][0], env)))
    if k == _N_AND:
        if not _truth(eval_node(a, a.kids[n][0], env)):
            return AnyValue(False)
        return AnyValue(_truth(eval_node(a, a.kids[n][1], env)))
    if k == _N_OR:
        if _truth(eval_node(a, a.kids[n][0], env)):
            return AnyValue(True)
        return AnyValue(_truth(eval_node(a, a.kids[n][1], env)))
    if k == _N_CMP:
        var l = eval_node(a, a.kids[n][0], env)
        var r = eval_node(a, a.kids[n][1], env)
        return AnyValue(_compare(a.sval[n], l, r))
    # call
    var f = a.sval[n]
    var v = eval_node(a, a.kids[n][0], env)
    if f == "IsString":
        return AnyValue(v.kind == AnyValue.STR)
    if f == "IsMap":
        return AnyValue(v.kind == AnyValue.MAP)
    if f == "IsList":
        return AnyValue(v.kind == AnyValue.ARRAY)
    if f == "IsBool":
        return AnyValue(v.kind == AnyValue.BOOL)
    if f == "IsInt":
        return AnyValue(v.kind == AnyValue.INT)
    if f == "IsDouble":
        return AnyValue(v.kind == AnyValue.DOUBLE)
    if f == "Len":
        if v.kind == AnyValue.STR:
            return AnyValue(len(v.s.codepoints()))
        if v.kind == AnyValue.ARRAY or v.kind == AnyValue.MAP:
            return AnyValue(len(v.items))
        if v.kind == AnyValue.BYTES:
            return AnyValue(len(v.b))
        raise Error("ottl: Len expects a string, list, map or bytes")
    if f == "String":
        return AnyValue(_to_string(v))
    if f == "Int":
        if v.kind == AnyValue.INT:
            return v^
        if v.kind == AnyValue.DOUBLE:
            return AnyValue(Int(v.d))
        if v.kind == AnyValue.BOOL:
            return AnyValue(v.i)
        if v.kind == AnyValue.STR:
            var fl = parse_float(v.s)
            if fl:
                return AnyValue(Int(fl.value()))
        raise Error("ottl: Int cannot convert this value")
    if f == "IsMatch":
        if v.kind != AnyValue.STR:
            return AnyValue(False)
        var ri = _regex_for(a, n, env)
        return AnyValue(a.regexes[ri].search(v.s))
    if f == "ExtractPatterns":
        var s = _want_str(v, "ExtractPatterns target")
        var ri = _regex_for(a, n, env)
        var named = False
        for g in range(1, a.regexes[ri].ngroups + 1):
            if a.regexes[ri].names[g].byte_length() > 0:
                named = True
        if not named:
            raise Error("ottl: ExtractPatterns needs at least one named capture group")
        if not a.regexes[ri].search(s):
            raise Error("ottl: ExtractPatterns: pattern does not match")
        var m = AnyValue.map()
        for g in range(1, a.regexes[ri].ngroups + 1):
            var nm = a.regexes[ri].names[g]
            if nm.byte_length() > 0:
                var t = a.regexes[ri].group(s, g)
                m.put(nm, AnyValue(t.value() if t else String("")))
        return m^
    var arg1 = eval_node(a, a.kids[n][1], env)
    if f == "ConvertCase":
        var s = _want_str(v, "ConvertCase target")
        var mode = _want_str(arg1, "ConvertCase mode")
        if mode == "lower":
            return AnyValue(lower(s))
        if mode == "upper":
            return AnyValue(upper(s))
        raise Error("ottl: ConvertCase mode must be lower or upper")
    if f == "Substring":
        var s = _want_str(v, "Substring target")
        var start = _want_int(arg1, "Substring start")
        var cps = List[String]()
        for cp in s.codepoints():
            cps.append(String(cp))
        var total = len(cps)
        var length = total - start
        if len(a.kids[n]) == 3:
            length = _want_int(eval_node(a, a.kids[n][2], env), "Substring length")
        if start < 0 or length < 0 or start + length > total:
            raise Error("ottl: Substring range out of bounds")
        var out = String("")
        for i in range(start, start + length):
            out += cps[i]
        return AnyValue(out)
    if f == "Concat":
        if v.kind != AnyValue.ARRAY:
            raise Error("ottl: Concat expects a list")
        var sep = _want_str(arg1, "Concat delimiter")
        var out = String("")
        for i in range(len(v.items)):
            if i > 0:
                out += sep
            out += _to_string(v.items[i][])
        return AnyValue(out)
    raise Error("ottl: unknown function " + f)


def eval_bool(mut a: Arena, n: Int, mut env: OttlEnv) raises -> Bool:
    return _truth(eval_node(a, n, env))


def _exec_editor(mut blk: OttlBlock, idx: Int, mut env: OttlEnv) raises:
    var ed = blk.statements[idx].editor
    var target = blk.statements[idx].args[0]
    var arg = blk.statements[idx].args[1]
    if ed == "set":
        var v = eval_node(blk.arena, arg, env)
        _set_path(blk.arena, target, env, v)
        return
    # map editors: target must be a map-valued path
    var m = _get_path(blk.arena, target, env)
    if m.kind != AnyValue.MAP:
        raise Error("ottl: " + ed + " target is not a map")
    var out = AnyValue.map()
    if ed == "delete_key":
        var key = _want_str(eval_node(blk.arena, arg, env), "delete_key key")
        for i in range(len(m.keys)):
            if m.keys[i] != key:
                out.put(m.keys[i], m.items[i][])
    elif ed == "delete_matching_keys":
        var pat = _want_str(eval_node(blk.arena, arg, env), "pattern")
        var rx = Regex(pat)
        for i in range(len(m.keys)):
            if not rx.search(m.keys[i]):
                out.put(m.keys[i], m.items[i][])
    else:  # keep_keys
        var keep = eval_node(blk.arena, arg, env)
        if keep.kind != AnyValue.ARRAY:
            raise Error("ottl: keep_keys expects a list of keys")
        for i in range(len(m.keys)):
            var found = False
            for j in range(len(keep.items)):
                if keep.items[j][].kind == AnyValue.STR and keep.items[j][].s == m.keys[i]:
                    found = True
            if found:
                out.put(m.keys[i], m.items[i][])
    # write back (attributes / cache); bypass the nil/no-op rule
    var root = blk.arena.root[target]
    var j = _join(blk.arena.fields[target])
    if j == "attributes":
        _set_attr_list(env, root, map_to_attrs(out))
    elif j == "cache":
        env.cache = out^
    else:
        raise Error("ottl: " + ed + " target must be attributes or cache")


def run_block(mut blk: OttlBlock, mut env: OttlEnv) raises -> Bool:
    """Run the block's statements on the item loaded in `env`. Returns False if
    the conditions skipped it. Errors follow the block's error_mode."""
    if len(blk.conditions) > 0:
        var any_true = False
        for c in range(len(blk.conditions)):
            try:
                if eval_bool(blk.arena, blk.conditions[c], env):
                    any_true = True
                    break
            except e:
                if blk.error_mode == ErrorMode.PROPAGATE:
                    raise e^
                blk.errors_ignored += 1
        if not any_true:
            return False
    for i in range(len(blk.statements)):
        try:
            if blk.statements[i].where >= 0:
                if not eval_bool(blk.arena, blk.statements[i].where, env):
                    continue
            _exec_editor(blk, i, env)
        except e:
            if blk.error_mode == ErrorMode.PROPAGATE:
                raise Error("transform statement '" + blk.statements[i].text + "': " + String(e))
            blk.errors_ignored += 1
    return True
