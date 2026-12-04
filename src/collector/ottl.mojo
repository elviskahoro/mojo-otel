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
Editors: set delete_key delete_matching_keys keep_keys merge_maps flatten
truncate_all limit replace_pattern replace_all_patterns replace_match
replace_all_matches. Converters: IsString IsMap IsList IsBool IsInt IsDouble
Len IsMatch ConvertCase ToLowerCase ToUpperCase Substring ExtractPatterns
Concat Split Trim TrimPrefix TrimSuffix String Int Double ParseJSON. Named
arguments (`flatten(attrs, depth=1)`) are supported. Not implemented: time and
duration functions, `function=` arguments, hashing, `[...]`/`{...}` globs.

Evaluation works on a copy of the current item held in `OttlEnv`; the caller
loads the item, runs statements, and stores it back.
"""

from std.memory import ArcPointer
from mojo_otel.collector.anyjson import any_as_string, any_to_json, parse_any_json
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.util import from_bytes, hex_of, lower, split_on, starts_with, sub, upper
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
    var call: Int  # node id of the editor call (kids = arguments)
    var where: Int  # node id or -1
    var text: String

    def __init__(out self, editor: String, text: String):
        self.editor = editor
        self.call = -1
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
        var name = t.text
        if not _is_editor(name):
            raise self.err("unknown editor '" + name + "'")
        var next = self.toks[self.i + 1].copy()
        if not (next.kind == _T_PUNCT and next.text == "("):
            raise self.err("expected '(' after " + name)
        var st = Statement(name, self.src)
        st.call = self.parse_call()
        var first = self.arena.kids[st.call][0]
        if self.arena.kind[first] != _N_PATH:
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
            if _is_editor(w):
                raise self.err("editor '" + w + "' cannot be used as a value")
            return self.parse_call()
        return self.parse_path()

    def parse_call(mut self) raises -> Int:
        var name = self.cur().text
        var sig = _sig(name)
        if sig.byte_length() == 0:
            raise self.err("unknown function '" + name + "'")
        var params = split_on(sig, 44)
        self.i += 2
        var n = self.arena.add(_N_CALL, name)
        var slots = List[Int]()
        for _ in range(len(params)):
            slots.append(-1)
        var pos = 0
        if not self.is_punct(")"):
            while True:
                var slot = pos
                var named = False
                if self.cur().kind == _T_IDENT and self.toks[self.i + 1].kind == _T_PUNCT and self.toks[self.i + 1].text == "=":
                    var an = self.cur().text
                    slot = -1
                    for p in range(len(params)):
                        if _pname(params[p]) == an:
                            slot = p
                    if slot < 0:
                        raise self.err("function " + name + " has no argument named '" + an + "'")
                    self.i += 2
                    named = True
                if slot >= len(params):
                    raise self.err("function " + name + " takes at most " + String(len(params)) + " arguments")
                var a = self.parse_or()
                slots[slot] = a
                if not named:
                    pos += 1
                if self.is_punct(","):
                    self.i += 1
                    continue
                break
        self.expect(")")
        var last = -1
        for p in range(len(params)):
            if slots[p] >= 0:
                last = p
            elif _pname(params[p]) == params[p]:
                raise self.err("function " + name + " is missing argument '" + params[p] + "'")
        for p in range(last + 1):
            if slots[p] < 0:
                slots[p] = self.lit(AnyValue.empty())
            self.arena.kids[n].append(slots[p])
        # compile literal patterns and validate literal enums
        var rxi = _rx_arg(name)
        if rxi >= 0 and rxi < len(self.arena.kids[n]):
            var pa = self.arena.kids[n][rxi]
            if self.arena.kind[pa] == _N_LIT and self.arena.lit[pa].kind == AnyValue.STR:
                try:
                    self.arena.regexes.append(Regex(self.arena.lit[pa].s))
                except e:
                    raise self.err(String(e))
                self.arena.rx[n] = len(self.arena.regexes) - 1
        if name == "merge_maps":
            var sa = self.arena.kids[n][2]
            if self.arena.kind[sa] == _N_LIT and self.arena.lit[sa].kind == AnyValue.STR:
                var sv = self.arena.lit[sa].s
                if not (sv == "insert" or sv == "update" or sv == "upsert"):
                    raise self.err("merge_maps strategy must be insert, update or upsert, got '" + sv + "'")
        if (name == "replace_pattern" and len(self.arena.kids[n]) > 3 and self.arena.kind[self.arena.kids[n][3]] != _N_LIT) or (name == "replace_all_patterns" and len(self.arena.kids[n]) > 4 and self.arena.kind[self.arena.kids[n][4]] != _N_LIT):
            raise self.err(name + ": function= arguments are not supported")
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


def _is_editor(name: String) -> Bool:
    return (
        name == "set" or name == "delete_key" or name == "delete_matching_keys"
        or name == "keep_keys" or name == "merge_maps" or name == "flatten"
        or name == "truncate_all" or name == "limit" or name == "replace_pattern"
        or name == "replace_all_patterns" or name == "replace_match"
        or name == "replace_all_matches"
    )


def _pname(p: String) -> String:
    """Parameter name without the `?` (optional) suffix."""
    if p.byte_length() > 0 and p.as_bytes()[p.byte_length() - 1] == 63:
        return sub(p, 0, p.byte_length() - 1)
    return p


def _sig(name: String) -> String:
    """Comma-separated parameter names; a trailing `?` marks optional ones.
    Empty for unknown functions."""
    if name == "set":
        return "target,value"
    if name == "delete_key":
        return "target,key"
    if name == "delete_matching_keys":
        return "target,pattern"
    if name == "keep_keys":
        return "target,keys"
    if name == "merge_maps":
        return "target,source,strategy"
    if name == "flatten":
        return "target,prefix?,depth?"
    if name == "truncate_all":
        return "target,limit"
    if name == "limit":
        return "target,limit,priority_keys?"
    if name == "replace_pattern":
        return "target,regex,replacement,function?,replacement_format?"
    if name == "replace_all_patterns":
        return "target,mode,regex,replacement,function?,replacement_format?"
    if name == "replace_match" or name == "replace_all_matches":
        return "target,pattern,replacement"
    if (
        name == "IsString" or name == "IsMap" or name == "IsList" or name == "IsBool"
        or name == "IsInt" or name == "IsDouble" or name == "Len" or name == "String"
        or name == "Int" or name == "Double" or name == "ParseJSON"
        or name == "ToLowerCase" or name == "ToUpperCase"
    ):
        return "target"
    if name == "IsMatch" or name == "ExtractPatterns":
        return "target,pattern"
    if name == "ConvertCase":
        return "target,toCase"
    if name == "Substring":
        return "target,start,length"
    if name == "Concat":
        return "values,delimiter"
    if name == "Split":
        return "target,delimiter"
    if name == "Trim":
        return "target,replacement?"
    if name == "TrimPrefix":
        return "target,prefix"
    if name == "TrimSuffix":
        return "target,suffix"
    return ""


def _rx_arg(name: String) -> Int:
    """Index of the regex-pattern argument, or -1."""
    if name == "IsMatch" or name == "ExtractPatterns" or name == "delete_matching_keys" or name == "replace_pattern":
        return 1
    if name == "replace_all_patterns":
        return 2
    return -1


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


def _kind_name(k: Int) -> String:
    if k == AnyValue.STR:
        return "Str"
    if k == AnyValue.BOOL:
        return "Bool"
    if k == AnyValue.INT:
        return "Int"
    if k == AnyValue.DOUBLE:
        return "Double"
    if k == AnyValue.BYTES:
        return "Bytes"
    if k == AnyValue.ARRAY:
        return "Slice"
    if k == AnyValue.MAP:
        return "Map"
    return "Empty"


def _lookup_keys(v: AnyValue, keys: List[AnyValue], start: Int) raises -> AnyValue:
    """v[keys[start]]...: a missing map key is nil; indexing a value of the
    wrong type is an error (as in the real OTTL)."""
    var cur = v.copy()
    for k in range(start, len(keys)):
        if cur.kind == AnyValue.EMPTY:
            return AnyValue.empty()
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
                raise Error("ottl: index " + String(i) + " out of bounds")
            var nxt = cur.items[i][].copy()
            cur = nxt^
        else:
            raise Error("ottl: type " + _kind_name(cur.kind) + " does not support this kind of indexing")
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
    if len(keys) > 0 and not (j == "body" and env.ctx == Ctx.LOG and root == _R_ITEM):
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
            if len(keys) > 0:
                return _lookup_keys(r.body_any(), keys, 0)
            return r.body_any()
        if j == "body.string":
            if r.has_body_value:
                return AnyValue(any_as_string(r.body_value))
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
    if v.kind == AnyValue.EMPTY and not ((j == "attributes" or j == "cache") and len(keys) > 0):
        raise Error("ottl: setting a value to nil is not supported for " + j)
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
    if len(keys) > 0 and not (j == "body" and env.ctx == Ctx.LOG and root == _R_ITEM):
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
        if j == "body" and len(keys) > 0:
            var nb = env.log.body_any()
            _set_in(nb, keys, 0, v)
            env.log.set_body(nb)
        elif j == "body.string":
            env.log.body = _want_str(v, j)
            env.log.has_body_value = False
        elif j == "body":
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
    """The `String()` converter (maps and lists as Go json.Marshal output)."""
    if v.kind == AnyValue.STR:
        return v.s
    if v.kind == AnyValue.EMPTY:
        return ""
    if v.kind == AnyValue.BYTES:
        return any_as_string(v)
    return any_to_json(v)


def _truth(v: AnyValue) raises -> Bool:
    if v.kind != AnyValue.BOOL:
        raise Error("ottl: condition is not a boolean")
    return v.i != 0


def _regex_for(mut a: Arena, n: Int, mut env: OttlEnv) raises -> Int:
    """Index into a.regexes (compiling a non-literal pattern on the spot)."""
    if a.rx[n] >= 0:
        return a.rx[n]
    var p = eval_node(a, a.kids[n][_rx_arg(a.sval[n])], env)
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
    return _call(a, n, env)


def _bslice(s: String, lo: Int, hi: Int) -> String:
    """Bytes [lo, hi) of `s`; a cut inside a UTF-8 sequence becomes U+FFFD."""
    var b = s.as_bytes()
    var out = List[UInt8]()
    for i in range(lo, hi):
        out.append(b[i])
    return from_bytes(out)


def _cp_case(c: Int, to_upper: Bool) -> Int:
    """Simple Unicode case mapping for Latin-1/Extended-A, Greek and Cyrillic."""
    if c < 128:
        if to_upper and c >= 97 and c <= 122:
            return c - 32
        if not to_upper and c >= 65 and c <= 90:
            return c + 32
        return c
    if c >= 0xC0 and c <= 0xFF:
        if to_upper and c >= 0xE0 and c != 0xF7:
            return c - 32 if c != 0xFF else 0x178
        if not to_upper and c <= 0xDE and c != 0xD7:
            return c + 32
        return c
    if c == 0xB5 and to_upper:
        return 0x39C
    if c == 0x178 and not to_upper:
        return 0xFF
    if c >= 0x100 and c <= 0x17F:
        if c == 0x130 or c == 0x131 or c == 0x138 or c == 0x149 or c == 0x17F or c == 0x178:
            return c
        var odd_upper = (c >= 0x139 and c <= 0x148) or (c >= 0x179 and c <= 0x17E)
        var is_upper = (c % 2 == 1) if odd_upper else (c % 2 == 0)
        if to_upper and not is_upper:
            return c - 1
        if not to_upper and is_upper:
            return c + 1
        return c
    if c >= 0x391 and c <= 0x3A9 and c != 0x3A2:
        return c if to_upper else c + 32
    if c >= 0x3B1 and c <= 0x3C9:
        if c == 0x3C2:
            return 0x3A3 if to_upper else c
        return c - 32 if to_upper else c
    if c >= 0x410 and c <= 0x42F:
        return c if to_upper else c + 32
    if c >= 0x430 and c <= 0x44F:
        return c - 32 if to_upper else c
    if c >= 0x400 and c <= 0x40F:
        return c if to_upper else c + 80
    if c >= 0x450 and c <= 0x45F:
        return c - 80 if to_upper else c
    return c


def _case_map(s: String, to_upper: Bool) -> String:
    var out = List[UInt8]()
    for cp in s.codepoints():
        var c = _cp_case(Int(cp.to_u32()), to_upper)
        if c < 0x80:
            out.append(UInt8(c))
        elif c < 0x800:
            out.append(UInt8(0xC0 | (c >> 6)))
            out.append(UInt8(0x80 | (c & 63)))
        elif c < 0x10000:
            out.append(UInt8(0xE0 | (c >> 12)))
            out.append(UInt8(0x80 | ((c >> 6) & 63)))
            out.append(UInt8(0x80 | (c & 63)))
        else:
            out.append(UInt8(0xF0 | (c >> 18)))
            out.append(UInt8(0x80 | ((c >> 12) & 63)))
            out.append(UInt8(0x80 | ((c >> 6) & 63)))
            out.append(UInt8(0x80 | (c & 63)))
    return from_bytes(out)


def _opt(mut a: Arena, n: Int, i: Int, mut env: OttlEnv) raises -> AnyValue:
    """Optional argument i (nil when absent)."""
    if i >= len(a.kids[n]):
        return AnyValue.empty()
    return eval_node(a, a.kids[n][i], env)


def _split_str(s: String, sep: String) -> List[String]:
    var out = List[String]()
    var b = s.as_bytes()
    var d = sep.as_bytes()
    if len(d) == 0:
        for cp in s.codepoints():
            out.append(String(cp))
        return out^
    var start = 0
    var i = 0
    while i + len(d) <= len(b):
        var hit = True
        for k in range(len(d)):
            if b[i + k] != d[k]:
                hit = False
                break
        if hit:
            out.append(_bslice(s, start, i))
            i += len(d)
            start = i
        else:
            i += 1
    out.append(_bslice(s, start, len(b)))
    return out^


def _is_ws(c: UInt8) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12


def _trim_set(s: String, cutset: String, has_set: Bool) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    var cs = cutset.as_bytes()
    while lo < hi:
        var hit = False
        if has_set:
            for k in range(len(cs)):
                if cs[k] == b[lo]:
                    hit = True
        else:
            hit = _is_ws(b[lo])
        if not hit:
            break
        lo += 1
    while hi > lo:
        var hit = False
        if has_set:
            for k in range(len(cs)):
                if cs[k] == b[hi - 1]:
                    hit = True
        else:
            hit = _is_ws(b[hi - 1])
        if not hit:
            break
        hi -= 1
    return _bslice(s, lo, hi)


def _match_text(v: AnyValue) -> Optional[String]:
    if v.kind == AnyValue.STR:
        return v.s
    if v.kind == AnyValue.INT or v.kind == AnyValue.DOUBLE or v.kind == AnyValue.BOOL:
        return _to_string(v)
    return None


def _call(mut a: Arena, n: Int, mut env: OttlEnv) raises -> AnyValue:
    var f = a.sval[n]
    var nk = len(a.kids[n])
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
            return AnyValue(v.s.byte_length())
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
            var b = v.s.as_bytes()
            var neg = len(b) > 0 and b[0] == 45
            var st = 1 if len(b) > 0 and (b[0] == 45 or b[0] == 43) else 0
            if len(b) > st and len(b) - st < 19:
                var acc = 0
                var good = True
                for k in range(st, len(b)):
                    if b[k] < 48 or b[k] > 57:
                        good = False
                        break
                    acc = acc * 10 + Int(b[k] - 48)
                if good:
                    return AnyValue(-acc if neg else acc)
        raise Error("ottl: Int cannot convert this value")
    if f == "Double":
        if v.kind == AnyValue.DOUBLE:
            return v^
        if v.kind == AnyValue.INT:
            return AnyValue(Float64(v.i))
        if v.kind == AnyValue.BOOL:
            return AnyValue(Float64(v.i))
        if v.kind == AnyValue.STR:
            var fl = parse_float(v.s)
            if fl:
                return AnyValue(fl.value())
        raise Error("ottl: Double cannot convert this value")
    if f == "ParseJSON":
        if v.kind != AnyValue.STR:
            raise Error("ottl: ParseJSON expects a string")
        var out = parse_any_json(v.s)
        if out.kind != AnyValue.MAP and out.kind != AnyValue.ARRAY:
            raise Error("ottl: ParseJSON: the document is neither an object nor an array")
        return out^
    if f == "ToLowerCase":
        return AnyValue(_case_map(_want_str(v, "ToLowerCase target"), False))
    if f == "ToUpperCase":
        return AnyValue(_case_map(_want_str(v, "ToUpperCase target"), True))
    if f == "IsMatch":
        var t = _match_text(v)
        if not t:
            return AnyValue(False)
        var ri = _regex_for(a, n, env)
        return AnyValue(a.regexes[ri].search(t.value()))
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
    var arg1 = _opt(a, n, 1, env)
    if f == "ConvertCase":
        var s = _want_str(v, "ConvertCase target")
        var mode = _want_str(arg1, "ConvertCase mode")
        if mode == "lower":
            return AnyValue(_case_map(s, False))
        if mode == "upper":
            return AnyValue(_case_map(s, True))
        raise Error("ottl: ConvertCase mode must be lower or upper")
    if f == "Substring":
        var s = _want_str(v, "Substring target")
        var start = _want_int(arg1, "Substring start")
        var total = s.byte_length()
        var length = total - start
        var la = _opt(a, n, 2, env)
        if la.kind != AnyValue.EMPTY:
            length = _want_int(la, "Substring length")
        if start < 0 or length < 0 or start + length > total:
            raise Error("ottl: Substring range out of bounds")
        return AnyValue(_bslice(s, start, start + length))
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
    if f == "Split":
        var parts = _split_str(_want_str(v, "Split target"), _want_str(arg1, "Split delimiter"))
        var out = AnyValue.array()
        for i in range(len(parts)):
            out.append(AnyValue(parts[i]))
        return out^
    if f == "Trim":
        var s = _want_str(v, "Trim target")
        if arg1.kind == AnyValue.EMPTY:
            return AnyValue(_trim_set(s, "", False))
        return AnyValue(_trim_set(s, _want_str(arg1, "Trim cutset"), True))
    if f == "TrimPrefix":
        var s = _want_str(v, "TrimPrefix target")
        var p = _want_str(arg1, "TrimPrefix prefix")
        if starts_with(s, p):
            return AnyValue(_bslice(s, p.byte_length(), s.byte_length()))
        return AnyValue(s)
    if f == "TrimSuffix":
        var s = _want_str(v, "TrimSuffix target")
        var p = _want_str(arg1, "TrimSuffix suffix")
        var n0 = s.byte_length()
        var k = p.byte_length()
        if k <= n0 and _bslice(s, n0 - k, n0) == p:
            return AnyValue(_bslice(s, 0, n0 - k))
        return AnyValue(s)
    raise Error("ottl: unknown function " + f)


def eval_bool(mut a: Arena, n: Int, mut env: OttlEnv) raises -> Bool:
    return _truth(eval_node(a, n, env))


def _glob_match(pat: String, s: String) -> Bool:
    """`*` (any run) and `?` (any one byte-char) glob over the whole string."""
    var p = pat.as_bytes()
    var t = s.as_bytes()
    var pi = 0
    var ti = 0
    var star = -1
    var mark = 0
    while ti < len(t):
        if pi < len(p) and p[pi] == 42:
            star = pi
            mark = ti
            pi += 1
        elif pi < len(p) and (p[pi] == 63 or p[pi] == t[ti]):
            pi += 1
            ti += 1
            if p[pi - 1] == 63:
                while ti < len(t) and (Int(t[ti]) & 0xC0) == 0x80:
                    ti += 1
        elif star >= 0:
            pi = star + 1
            mark += 1
            while mark < len(t) and (Int(t[mark]) & 0xC0) == 0x80:
                mark += 1
            ti = mark
        else:
            return False
    while pi < len(p) and p[pi] == 42:
        pi += 1
    return pi == len(p)


def _is_word_byte(c: UInt8) -> Bool:
    return (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95


def _go_expand(tpl: String, mut rx: Regex, s: String) -> String:
    """`regexp.Expand`: `$1`, `${1}`, `$name`, `${name}`, `$$`."""
    var b = tpl.as_bytes()
    var out = String("")
    var i = 0
    var lit_start = 0
    while i < len(b):
        if b[i] != 36:
            i += 1
            continue
        out += _bslice(tpl, lit_start, i)
        if i + 1 < len(b) and b[i + 1] == 36:
            out += "$"
            i += 2
            lit_start = i
            continue
        var j = i + 1
        var braced = j < len(b) and b[j] == 123
        if braced:
            j += 1
        var ns = j
        while j < len(b) and _is_word_byte(b[j]):
            j += 1
        var ok = j > ns
        if braced:
            ok = ok and j < len(b) and b[j] == 125
        if not ok:
            out += "$"
            i += 1
            lit_start = i
            continue
        var name = _bslice(tpl, ns, j)
        if braced:
            j += 1
        var gi = -1
        var numeric = True
        for c in name.as_bytes():
            if c < 48 or c > 57:
                numeric = False
        if numeric:
            gi = 0
            for c in name.as_bytes():
                gi = gi * 10 + Int(c - 48)
                if gi > 1000000:
                    gi = 1000000
        else:
            for g in range(1, rx.ngroups + 1):
                if rx.names[g] == name:
                    gi = g
                    break
        if gi >= 0:
            var t = rx.group(s, gi)
            if t:
                out += t.value()
        i = j
        lit_start = i
    out += _bslice(tpl, lit_start, len(b))
    return out^


def _replace_all(mut rx: Regex, s: String, tpl: String) -> String:
    var n = s.byte_length()
    var b = s.as_bytes()
    var out = String("")
    var last = 0
    var pos = 0
    var prev_end = -1
    while pos <= n:
        if not rx.search(s, pos):
            break
        var ms = rx.match_start()
        var me = rx.match_end()
        if me == ms and ms == prev_end:
            pos = ms + 1
            while pos < n and (Int(b[pos]) & 0xC0) == 0x80:
                pos += 1
            continue
        out += _bslice(s, last, ms)
        out += _go_expand(tpl, rx, s)
        last = me
        prev_end = me
        if me > ms:
            pos = me
        else:
            pos = me + 1
            while pos < n and (Int(b[pos]) & 0xC0) == 0x80:
                pos += 1
    out += _bslice(s, last, n)
    return out^


def _flatten_into(mut out: AnyValue, v: AnyValue, prefix: String, cur: Int, maxd: Int):
    if v.kind == AnyValue.MAP:
        for i in range(len(v.keys)):
            _flatten_child(out, v.items[i][], prefix + v.keys[i], cur, maxd)
    else:
        for i in range(len(v.items)):
            _flatten_child(out, v.items[i][], prefix + String(i), cur, maxd)


def _flatten_child(mut out: AnyValue, v: AnyValue, key: String, cur: Int, maxd: Int):
    if (v.kind == AnyValue.MAP or v.kind == AnyValue.ARRAY) and cur < maxd:
        _flatten_into(out, v, key + ".", cur + 1, maxd)
    else:
        _put_replace(out, key, v)


def _put_replace(mut m: AnyValue, key: String, v: AnyValue):
    for i in range(len(m.keys)):
        if m.keys[i] == key:
            m.items[i] = ArcPointerAnyValue(v.copy())
            return
    m.put(key, v)


def _exec_editor(mut blk: OttlBlock, idx: Int, mut env: OttlEnv) raises:
    ref st = blk.statements[idx]
    var ed = st.editor
    var call = st.call
    var target = blk.arena.kids[call][0]
    var nk = len(blk.arena.kids[call])
    if ed == "set":
        var v = eval_node(blk.arena, blk.arena.kids[call][1], env)
        _set_path(blk.arena, target, env, v)
        return
    var cur = _get_path(blk.arena, target, env)
    if ed == "replace_pattern" or ed == "replace_match":
        if cur.kind != AnyValue.STR:
            return
        var res = String("")
        if ed == "replace_pattern":
            var ri = _regex_for(blk.arena, call, env)
            var tpl = _want_str(eval_node(blk.arena, blk.arena.kids[call][2], env), "replacement")
            res = _replace_all(blk.arena.regexes[ri], cur.s, tpl)
        else:
            var pat = _want_str(eval_node(blk.arena, blk.arena.kids[call][1], env), "pattern")
            res = _want_str(eval_node(blk.arena, blk.arena.kids[call][2], env), "replacement") if _glob_match(pat, cur.s) else cur.s
        _set_path(blk.arena, target, env, AnyValue(res))
        return
    if cur.kind != AnyValue.MAP:
        raise Error("ottl: " + ed + " target is not a map")
    var out = AnyValue.map()
    if ed == "delete_key":
        var key = _want_str(eval_node(blk.arena, blk.arena.kids[call][1], env), "delete_key key")
        for i in range(len(cur.keys)):
            if cur.keys[i] != key:
                out.put(cur.keys[i], cur.items[i][])
    elif ed == "delete_matching_keys":
        var ri = _regex_for(blk.arena, call, env)
        for i in range(len(cur.keys)):
            if not blk.arena.regexes[ri].search(cur.keys[i]):
                out.put(cur.keys[i], cur.items[i][])
    elif ed == "keep_keys":
        var keep = eval_node(blk.arena, blk.arena.kids[call][1], env)
        if keep.kind != AnyValue.ARRAY:
            raise Error("ottl: keep_keys expects a list of keys")
        for i in range(len(cur.keys)):
            var found = False
            for j in range(len(keep.items)):
                if keep.items[j][].kind == AnyValue.STR and keep.items[j][].s == cur.keys[i]:
                    found = True
            if found:
                out.put(cur.keys[i], cur.items[i][])
    elif ed == "merge_maps":
        var src = eval_node(blk.arena, blk.arena.kids[call][1], env)
        var strat = _want_str(eval_node(blk.arena, blk.arena.kids[call][2], env), "merge_maps strategy")
        if src.kind != AnyValue.MAP:
            raise Error("ottl: merge_maps source is not a map")
        if not (strat == "insert" or strat == "update" or strat == "upsert"):
            raise Error("ottl: merge_maps strategy must be insert, update or upsert")
        out = cur.copy()
        for i in range(len(src.keys)):
            var at = -1
            for j in range(len(out.keys)):
                if out.keys[j] == src.keys[i]:
                    at = j
                    break
            if at >= 0:
                if strat != "insert":
                    out.items[at] = ArcPointerAnyValue(src.items[i][].copy())
            elif strat != "update":
                out.put(src.keys[i], src.items[i][])
    elif ed == "flatten":
        var prefix = String("")
        var pv = _opt(blk.arena, call, 1, env)
        if pv.kind != AnyValue.EMPTY:
            prefix = _want_str(pv, "flatten prefix")
            if prefix.byte_length() > 0:
                prefix += "."
        var maxd = 9223372036854775807
        var dv = _opt(blk.arena, call, 2, env)
        if dv.kind != AnyValue.EMPTY:
            maxd = _want_int(dv, "flatten depth")
            if maxd < 0:
                raise Error("ottl: flatten depth must be non-negative")
        _flatten_into(out, cur, prefix, 0, maxd)
    elif ed == "truncate_all":
        var lim = _want_int(eval_node(blk.arena, blk.arena.kids[call][1], env), "truncate_all limit")
        if lim < 0:
            raise Error("ottl: truncate_all limit must be non-negative")
        for i in range(len(cur.keys)):
            var val = cur.items[i][].copy()
            if val.kind == AnyValue.STR and val.s.byte_length() > lim:
                val = AnyValue(_bslice(val.s, 0, lim))
            out.put(cur.keys[i], val)
    elif ed == "limit":
        var lim = _want_int(eval_node(blk.arena, blk.arena.kids[call][1], env), "limit")
        if lim < 0:
            raise Error("ottl: limit must be non-negative")
        var pri = _opt(blk.arena, call, 2, env)
        var keep = List[Bool]()
        var kept = 0
        for _ in range(len(cur.keys)):
            keep.append(False)
        if pri.kind == AnyValue.ARRAY:
            for j in range(len(pri.items)):
                if pri.items[j][].kind == AnyValue.STR:
                    for i in range(len(cur.keys)):
                        if cur.keys[i] == pri.items[j][].s and not keep[i] and kept < lim:
                            keep[i] = True
                            kept += 1
        for i in range(len(cur.keys)):
            if not keep[i] and kept < lim:
                keep[i] = True
                kept += 1
        for i in range(len(cur.keys)):
            if keep[i]:
                out.put(cur.keys[i], cur.items[i][])
    elif ed == "replace_all_patterns":
        var mode = _want_str(eval_node(blk.arena, blk.arena.kids[call][1], env), "mode")
        if not (mode == "key" or mode == "value"):
            raise Error("ottl: replace_all_patterns mode must be key or value")
        var ri = _regex_for(blk.arena, call, env)
        var tpl = _want_str(eval_node(blk.arena, blk.arena.kids[call][3], env), "replacement")
        for i in range(len(cur.keys)):
            var key = cur.keys[i]
            var val = cur.items[i][].copy()
            if mode == "key":
                key = _replace_all(blk.arena.regexes[ri], key, tpl)
            elif val.kind == AnyValue.STR:
                val = AnyValue(_replace_all(blk.arena.regexes[ri], val.s, tpl))
            _put_replace(out, key, val)
    elif ed == "replace_all_matches":
        var pat = _want_str(eval_node(blk.arena, blk.arena.kids[call][1], env), "pattern")
        var repl = _want_str(eval_node(blk.arena, blk.arena.kids[call][2], env), "replacement")
        for i in range(len(cur.keys)):
            var val = cur.items[i][].copy()
            if val.kind == AnyValue.STR and _glob_match(pat, val.s):
                val = AnyValue(repl)
            out.put(cur.keys[i], val)
    else:
        raise Error("ottl: unknown editor " + ed)
    _set_path(blk.arena, target, env, out)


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
