"""Stanza-style operator chain for the `filelog` receiver (COL-420..COL-439).

A subset of the real collector's stanza operators, behaviour checked against
the real filelog receiver: `regex_parser`, `json_parser`, `move`, `copy`,
`add`, `remove`, `severity_parser`, with the shared `timestamp:` and
`severity:` blocks (strptime / gotime / epoch layouts).

An `Entry` is the record being built: `body`, `attributes`, `resource`, the
timestamp and the severity. Fields are addressed like `body`, `body.a.b`,
`attributes.k`, `attributes["k.x"]`, `resource.k`.
"""

from mojo_otel.collector.anyjson import parse_any_json
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.util import lower, sub
from mojo_otel.collector.yaml import Node
from mojo_otel.sdk.types import AnyValue, KeyValue


# ---------------------------------------------------------------- fields


struct FieldRef(Copyable, Movable):
    """Parsed field: root 0 = body, 1 = attributes, 2 = resource."""

    var root: Int
    var path: List[String]

    def __init__(out self, root: Int, var path: List[String]):
        self.root = root
        self.path = path^


def parse_field(s: String) raises -> FieldRef:
    var b = s.as_bytes()
    var n = len(b)
    var i = 0
    while i < n and b[i] != 46 and b[i] != 91:
        i += 1
    var rn = sub(s, 0, i)
    var root = 0
    if rn == "body" or rn == "$body" or rn == "$record":
        root = 0
    elif rn == "attributes" or rn == "$attributes":
        root = 1
    elif rn == "resource" or rn == "$resource":
        root = 2
    else:
        raise Error("field '" + s + "': must start with body, attributes or resource")
    var path = List[String]()
    while i < n:
        if b[i] == 46:
            var j = i + 1
            while j < n and b[j] != 46 and b[j] != 91:
                j += 1
            if j == i + 1:
                raise Error("field '" + s + "': empty key")
            path.append(sub(s, i + 1, j))
            i = j
        elif b[i] == 91:
            if i + 2 >= n or (b[i + 1] != 34 and b[i + 1] != 39):
                raise Error("field '" + s + "': bad bracket key")
            var q = b[i + 1]
            var j = i + 2
            while j < n and b[j] != q:
                j += 1
            if j + 1 >= n or b[j + 1] != 93:
                raise Error("field '" + s + "': unterminated bracket key")
            path.append(sub(s, i + 2, j))
            i = j + 2
        else:
            raise Error("field '" + s + "': unexpected character")
    return FieldRef(root, path^)


struct Entry(Copyable, Movable):
    var body: AnyValue
    var attrs: List[KeyValue]
    var res: List[KeyValue]
    var ts: UInt64
    var has_ts: Bool
    var sev_num: Int
    var sev_text: String

    def __init__(out self, body: String):
        self.body = AnyValue(body)
        self.attrs = List[KeyValue]()
        self.res = List[KeyValue]()
        self.ts = 0
        self.has_ts = False
        self.sev_num = 0
        self.sev_text = ""


def _find_kv(l: List[KeyValue], key: String) -> Int:
    for i in range(len(l)):
        if l[i].key == key:
            return i
    return -1


def _set_kv(mut l: List[KeyValue], key: String, v: AnyValue):
    var i = _find_kv(l, key)
    if i >= 0:
        l[i].value = v.copy()
    else:
        l.append(KeyValue(key, v))


def _map_find(m: AnyValue, key: String) -> Int:
    for i in range(len(m.keys)):
        if m.keys[i] == key:
            return i
    return -1


def _set_in(base: AnyValue, path: List[String], i: Int, val: AnyValue) -> AnyValue:
    var m = AnyValue.map()
    if base.kind == AnyValue.MAP:
        m = base.copy()
    var k = _map_find(m, path[i])
    var nv = val.copy()
    if i + 1 < len(path):
        if k >= 0:
            nv = _set_in(m.items[k][], path, i + 1, val)
        else:
            nv = _set_in(AnyValue.map(), path, i + 1, val)
    if k >= 0:
        m.items[k][] = nv^
    else:
        m.put(path[i], nv)
    return m^


def _remove_in(base: AnyValue, path: List[String], i: Int) -> AnyValue:
    if base.kind != AnyValue.MAP:
        return base.copy()
    var k = _map_find(base, path[i])
    if k < 0:
        return base.copy()
    var m = AnyValue.map()
    for j in range(len(base.keys)):
        if j == k:
            if i + 1 < len(path):
                m.put(base.keys[j], _remove_in(base.items[j][], path, i + 1))
            continue
        m.put(base.keys[j], base.items[j][])
    return m^


def _walk(v: AnyValue, path: List[String], i: Int) -> Optional[AnyValue]:
    if i >= len(path):
        return v.copy()
    if v.kind != AnyValue.MAP:
        return None
    var k = _map_find(v, path[i])
    if k < 0:
        return None
    return _walk(v.items[k][], path, i + 1)


def _kvs_to_map(l: List[KeyValue]) -> AnyValue:
    var m = AnyValue.map()
    for i in range(len(l)):
        m.put(l[i].key, l[i].value)
    return m^


def get_field(e: Entry, f: FieldRef) -> Optional[AnyValue]:
    if f.root == 0:
        return _walk(e.body, f.path, 0)
    if len(f.path) == 0:
        return _kvs_to_map(e.attrs if f.root == 1 else e.res)
    var i = _find_kv(e.attrs if f.root == 1 else e.res, f.path[0])
    if i < 0:
        return None
    if f.root == 1:
        return _walk(e.attrs[i].value, f.path, 1)
    return _walk(e.res[i].value, f.path, 1)


def _set_root_map(mut l: List[KeyValue], val: AnyValue) raises:
    if val.kind != AnyValue.MAP:
        raise Error("attributes/resource root must be set to a map")
    var out = List[KeyValue]()
    for i in range(len(val.keys)):
        out.append(KeyValue(val.keys[i], val.items[i][]))
    l = out^


def set_field(mut e: Entry, f: FieldRef, val: AnyValue) raises:
    if f.root == 0:
        if len(f.path) == 0:
            e.body = val.copy()
        else:
            e.body = _set_in(e.body, f.path, 0, val)
        return
    if len(f.path) == 0:
        if f.root == 1:
            _set_root_map(e.attrs, val)
        else:
            _set_root_map(e.res, val)
        return
    if f.root == 1:
        var i = _find_kv(e.attrs, f.path[0])
        if len(f.path) == 1:
            _set_kv(e.attrs, f.path[0], val)
        elif i >= 0:
            e.attrs[i].value = _set_in(e.attrs[i].value, f.path, 1, val)
        else:
            e.attrs.append(KeyValue(f.path[0], _set_in(AnyValue.map(), f.path, 1, val)))
    else:
        var i = _find_kv(e.res, f.path[0])
        if len(f.path) == 1:
            _set_kv(e.res, f.path[0], val)
        elif i >= 0:
            e.res[i].value = _set_in(e.res[i].value, f.path, 1, val)
        else:
            e.res.append(KeyValue(f.path[0], _set_in(AnyValue.map(), f.path, 1, val)))


def remove_field(mut e: Entry, f: FieldRef):
    if f.root == 0:
        if len(f.path) == 0:
            e.body = AnyValue.empty()
        else:
            e.body = _remove_in(e.body, f.path, 0)
        return
    if len(f.path) == 0:
        if f.root == 1:
            e.attrs = List[KeyValue]()
        else:
            e.res = List[KeyValue]()
        return
    if f.root == 1:
        var i = _find_kv(e.attrs, f.path[0])
        if i < 0:
            return
        if len(f.path) == 1:
            _ = e.attrs.pop(i)
        else:
            e.attrs[i].value = _remove_in(e.attrs[i].value, f.path, 1)
    else:
        var i = _find_kv(e.res, f.path[0])
        if i < 0:
            return
        if len(f.path) == 1:
            _ = e.res.pop(i)
        else:
            e.res[i].value = _remove_in(e.res[i].value, f.path, 1)


def _as_text(v: AnyValue) -> String:
    if v.kind == AnyValue.STR:
        return v.s
    if v.kind == AnyValue.INT:
        return String(v.i)
    if v.kind == AnyValue.DOUBLE:
        var d = v.d
        if d == Float64(Int(d)) and d < 1e15 and d > -1e15:
            return String(Int(d))
        return String(d)
    if v.kind == AnyValue.BOOL:
        return "true" if v.i != 0 else "false"
    return ""


# ---------------------------------------------------------------- time


def _days_from_civil(y0: Int, m: Int, d: Int) -> Int:
    var y = y0 - 1 if m <= 2 else y0
    var era = (y if y >= 0 else y - 399) // 400
    var yoe = y - era * 400
    var mp = (m + 9) % 12
    var doy = (153 * mp + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


comptime _MONTHS = (
    "january february march april may june july august september october november"
    " december"
)
comptime _DAYS = "sunday monday tuesday wednesday thursday friday saturday"


def _is_digit(c: UInt8) -> Bool:
    return c >= 48 and c <= 57


def _match_name(v: List[UInt8], pos: Int, names: String, full: Bool) -> Tuple[Int, Int]:
    """Match a (case-insensitive) month/day name at `pos`. Returns (index, new_pos)
    or (-1, pos). With `full` False the 3-letter abbreviation is accepted."""
    var parts = names.split(" ")
    for idx in range(len(parts)):
        var nm = parts[idx]
        var nb = nm.as_bytes()
        var want = len(nb) if full else 3
        if pos + want > len(v):
            continue
        var ok = True
        for k in range(want):
            var c = v[pos + k]
            if c >= 65 and c <= 90:
                c += 32
            if c != nb[k]:
                ok = False
                break
        if ok:
            return (idx, pos + want)
    return (-1, pos)


struct _Tm(Copyable, Movable):
    var year: Int
    var month: Int
    var day: Int
    var hour: Int
    var minute: Int
    var sec: Int
    var nanos: Int
    var off: Int
    var pm: Int  # -1 unset, 0 am, 1 pm
    var yday: Int
    var epoch: Int
    var has_epoch: Bool

    def __init__(out self):
        self.year = 1970
        self.month = 1
        self.day = 1
        self.hour = 0
        self.minute = 0
        self.sec = 0
        self.nanos = 0
        self.off = 0
        self.pm = -1
        self.yday = -1
        self.epoch = 0
        self.has_epoch = False


def _num(v: List[UInt8], mut pos: Int, maxd: Int, mind: Int = 1) -> Int:
    """Parse up to `maxd` digits; -1 when fewer than `mind`."""
    var n = 0
    var cnt = 0
    while pos < len(v) and cnt < maxd and _is_digit(v[pos]):
        n = n * 10 + Int(v[pos]) - 48
        pos += 1
        cnt += 1
    if cnt < mind:
        return -1
    return n


def _frac_nanos(v: List[UInt8], mut pos: Int, maxd: Int) -> Int:
    var n = 0
    var cnt = 0
    while pos < len(v) and cnt < maxd and _is_digit(v[pos]):
        if cnt < 9:
            n = n * 10 + Int(v[pos]) - 48
        pos += 1
        cnt += 1
    if cnt == 0:
        return -1
    for _ in range(cnt, 9):
        n *= 10
    return n


def _strptime_into(
    layout: List[UInt8], v: List[UInt8], mut tm: _Tm, mut vp: Int
) -> Bool:
    var li = 0
    while li < len(layout):
        var c = layout[li]
        if c != 37:
            if c == 32 or c == 9:
                while vp < len(v) and (v[vp] == 32 or v[vp] == 9):
                    vp += 1
            else:
                if vp >= len(v) or v[vp] != c:
                    return False
                vp += 1
            li += 1
            continue
        li += 1
        if li >= len(layout):
            return False
        var d = layout[li]
        li += 1
        if d == 89:  # Y
            var n = _num(v, vp, 4, 4)
            if n < 0:
                return False
            tm.year = n
        elif d == 121:  # y
            var n = _num(v, vp, 2, 2)
            if n < 0:
                return False
            tm.year = 1900 + n if n >= 69 else 2000 + n
        elif d == 109:  # m
            var n = _num(v, vp, 2)
            if n < 1 or n > 12:
                return False
            tm.month = n
        elif d == 100 or d == 101:  # d e
            while vp < len(v) and v[vp] == 32:
                vp += 1
            var n = _num(v, vp, 2)
            if n < 1 or n > 31:
                return False
            tm.day = n
        elif d == 72 or d == 107:  # H k
            var n = _num(v, vp, 2)
            if n < 0 or n > 23:
                return False
            tm.hour = n
        elif d == 73 or d == 108:  # I l
            var n = _num(v, vp, 2)
            if n < 1 or n > 12:
                return False
            tm.hour = n
            if tm.pm < 0:
                tm.pm = 0
        elif d == 77:  # M
            var n = _num(v, vp, 2)
            if n < 0 or n > 59:
                return False
            tm.minute = n
        elif d == 83:  # S
            var n = _num(v, vp, 2)
            if n < 0 or n > 60:
                return False
            tm.sec = n
        elif d == 76:  # L millis
            var n = _frac_nanos(v, vp, 3)
            if n < 0:
                return False
            tm.nanos = n
        elif d == 102 or d == 78:  # f N
            var n = _frac_nanos(v, vp, 9)
            if n < 0:
                return False
            tm.nanos = n
        elif d == 98 or d == 104 or d == 66:  # b h B
            var r = _match_name(v, vp, _MONTHS, d == 66)
            if r[0] < 0:
                return False
            tm.month = r[0] + 1
            vp = r[1]
        elif d == 97 or d == 65:  # a A
            var r = _match_name(v, vp, _DAYS, d == 65)
            if r[0] < 0:
                return False
            vp = r[1]
        elif d == 112:  # p
            if vp + 2 > len(v):
                return False
            var a = v[vp] | 32
            var m = v[vp + 1] | 32
            if m != 109 or (a != 97 and a != 112):
                return False
            tm.pm = 1 if a == 112 else 0
            vp += 2
        elif d == 106:  # j
            var n = _num(v, vp, 3)
            if n < 1 or n > 366:
                return False
            tm.yday = n
        elif d == 115:  # s
            var neg = False
            if vp < len(v) and v[vp] == 45:
                neg = True
                vp += 1
            var n = _num(v, vp, 19)
            if n < 0:
                return False
            tm.epoch = -n if neg else n
            tm.has_epoch = True
        elif d == 122:  # z
            if vp < len(v) and (v[vp] == 90 or v[vp] == 122):
                tm.off = 0
                vp += 1
            else:
                if vp >= len(v) or (v[vp] != 43 and v[vp] != 45):
                    return False
                var sign = -1 if v[vp] == 45 else 1
                vp += 1
                var hh = _num(v, vp, 2, 2)
                if hh < 0:
                    return False
                if vp < len(v) and v[vp] == 58:
                    vp += 1
                var mm = _num(v, vp, 2, 2)
                if mm < 0:
                    mm = 0
                tm.off = sign * (hh * 3600 + mm * 60)
        elif d == 90:  # Z
            var st = vp
            while vp < len(v) and (
                (v[vp] >= 65 and v[vp] <= 90) or (v[vp] >= 97 and v[vp] <= 122)
            ):
                vp += 1
            if vp == st:
                return False
        elif d == 84:  # T
            var sub_l = String("%H:%M:%S").as_bytes()
            var sl = List[UInt8]()
            for x in sub_l:
                sl.append(x)
            if not _strptime_into(sl, v, tm, vp):
                return False
        elif d == 82:  # R
            var sl = List[UInt8]()
            for x in String("%H:%M").as_bytes():
                sl.append(x)
            if not _strptime_into(sl, v, tm, vp):
                return False
        elif d == 70:  # F
            var sl = List[UInt8]()
            for x in String("%Y-%m-%d").as_bytes():
                sl.append(x)
            if not _strptime_into(sl, v, tm, vp):
                return False
        elif d == 68:  # D
            var sl = List[UInt8]()
            for x in String("%m/%d/%y").as_bytes():
                sl.append(x)
            if not _strptime_into(sl, v, tm, vp):
                return False
        elif d == 33:  # %! (internal): optional fraction of a second
            if (
                vp + 1 < len(v)
                and (v[vp] == 46 or v[vp] == 44)
                and _is_digit(v[vp + 1])
            ):
                vp += 1
                var n = _frac_nanos(v, vp, 9)
                if n >= 0:
                    tm.nanos = n
        elif d == 37:
            if vp >= len(v) or v[vp] != 37:
                return False
            vp += 1
        else:
            return False
    return True


def parse_strptime(layout: String, value: String) -> Optional[UInt64]:
    var lb = List[UInt8]()
    for x in layout.as_bytes():
        lb.append(x)
    var vb = List[UInt8]()
    for x in value.as_bytes():
        vb.append(x)
    var tm = _Tm()
    var vp = 0
    if not _strptime_into(lb, vb, tm, vp):
        return None
    if vp != len(vb):
        return None
    var secs: Int
    if tm.has_epoch:
        secs = tm.epoch
    else:
        var h = tm.hour
        if tm.pm == 1 and h < 12:
            h += 12
        elif tm.pm == 0 and h == 12:
            h = 0
        var days: Int
        if tm.yday > 0:
            days = _days_from_civil(tm.year, 1, 1) + tm.yday - 1
        else:
            days = _days_from_civil(tm.year, tm.month, tm.day)
        secs = days * 86400 + h * 3600 + tm.minute * 60 + tm.sec - tm.off
    var ns = secs * 1000000000 + tm.nanos
    if ns < 0:
        return None
    return UInt64(ns)


def gotime_to_strptime(layout: String) -> String:
    """Translate a Go reference-time layout to strptime directives."""
    var toks = List[String]()
    var outs = List[String]()
    toks.append("January")
    outs.append("%B")
    toks.append("Jan")
    outs.append("%b")
    toks.append("Monday")
    outs.append("%A")
    toks.append("Mon")
    outs.append("%a")
    toks.append("2006")
    outs.append("%Y")
    toks.append("-07:00")
    outs.append("%z")
    toks.append("-0700")
    outs.append("%z")
    toks.append("Z07:00")
    outs.append("%z")
    toks.append("Z0700")
    outs.append("%z")
    toks.append("MST")
    outs.append("%Z")
    toks.append("01")
    outs.append("%m")
    toks.append("02")
    outs.append("%d")
    toks.append("03")
    outs.append("%I")
    toks.append("04")
    outs.append("%M")
    toks.append("05")
    outs.append("%S")
    toks.append("06")
    outs.append("%y")
    toks.append("15")
    outs.append("%H")
    toks.append("PM")
    outs.append("%p")
    toks.append("_2")
    outs.append("%e")
    toks.append("1")
    outs.append("%m")
    toks.append("2")
    outs.append("%d")
    toks.append("3")
    outs.append("%I")
    toks.append("4")
    outs.append("%M")
    toks.append("5")
    outs.append("%S")
    var b = layout.as_bytes()
    var out = String()
    var i = 0
    while i < len(b):
        if (
            (b[i] == 46 or b[i] == 44)
            and i + 1 < len(b)
            and (b[i + 1] == 48 or b[i + 1] == 57)
        ):
            var j = i + 1
            while j < len(b) and b[j] == b[i + 1]:
                j += 1
            out += sub(layout, i, i + 1) + "%f"
            i = j
            continue
        var hit = False
        for t in range(len(toks)):
            var tb = toks[t].as_bytes()
            if i + len(tb) <= len(b):
                var ok = True
                for k in range(len(tb)):
                    if b[i + k] != tb[k]:
                        ok = False
                        break
                if ok:
                    out += outs[t]
                    i += len(tb)
                    if outs[t] == "%S" and not (
                        i < len(b) and (b[i] == 46 or b[i] == 44)
                    ):
                        out += "%!"
                    hit = True
                    break
        if hit:
            continue
        if b[i] == 37:
            out += "%%"
        else:
            out += sub(layout, i, i + 1)
        i += 1
    return out


struct TimestampCfg(Copyable, Movable):
    var enabled: Bool
    var from_: FieldRef
    var layout_type: String
    var layout: String  # strptime directives (gotime translated); epoch: unit

    def __init__(out self):
        self.enabled = False
        self.from_ = FieldRef(0, List[String]())
        self.layout_type = "strptime"
        self.layout = ""

    @staticmethod
    def from_node(n: Node) raises -> TimestampCfg:
        var t = TimestampCfg()
        if n.is_null():
            return t^
        t.enabled = True
        t.from_ = parse_field(n.str_("parse_from"))
        t.layout_type = n.str_("layout_type", "strptime")
        var lay = n.str_("layout")
        if lay == "":
            raise Error("timestamp: layout is required")
        if t.layout_type == "gotime":
            t.layout = gotime_to_strptime(lay)
        elif t.layout_type == "strptime" or t.layout_type == "epoch":
            t.layout = lay
        else:
            raise Error("timestamp: unsupported layout_type '" + t.layout_type + "'")
        return t^

    def apply(self, mut e: Entry) raises:
        if not self.enabled:
            return
        var v = get_field(e, self.from_)
        if not v:
            raise Error("timestamp: field not found")
        var s = _as_text(v.value())
        if self.layout_type == "epoch":
            var mult = 1
            if self.layout == "s":
                mult = 1000000000
            elif self.layout == "ms":
                mult = 1000000
            elif self.layout == "us":
                mult = 1000
            elif self.layout == "ns":
                mult = 1
            elif (
                self.layout == "s.ns" or self.layout == "s.us" or self.layout == "s.ms"
            ):
                mult = 1000000000
            else:
                raise Error("timestamp: unsupported epoch layout")
            var d: Float64
            if v.value().kind == AnyValue.INT:
                e.ts = UInt64(v.value().i * mult)
                e.has_ts = True
                return
            var dot = s.find(".")
            if dot and self.layout.startswith("s."):
                var ip = Int(sub(s, 0, dot.value()))
                var fr = sub(s, dot.value() + 1, s.byte_length())
                while fr.byte_length() < 9:
                    fr += "0"
                e.ts = UInt64(ip * 1000000000 + Int(sub(fr, 0, 9)))
                e.has_ts = True
                return
            d = Float64(Int(s))
            e.ts = UInt64(Int(d) * mult)
            e.has_ts = True
            return
        var r = parse_strptime(self.layout, s)
        if not r:
            raise Error("timestamp: cannot parse '" + s + "'")
        e.ts = r.value()
        e.has_ts = True


# ---------------------------------------------------------------- severity


struct SevMap(Copyable, Movable):
    """Exact (lowercased string) and numeric range entries -> severity number."""

    var names: List[String]
    var name_sev: List[Int]
    var lo: List[Int]
    var hi: List[Int]
    var range_sev: List[Int]

    def __init__(out self):
        self.names = List[String]()
        self.name_sev = List[Int]()
        self.lo = List[Int]()
        self.hi = List[Int]()
        self.range_sev = List[Int]()

    def add_name(mut self, name: String, sev: Int):
        self.names.append(lower(name))
        self.name_sev.append(sev)

    def add_range(mut self, lo: Int, hi: Int, sev: Int):
        self.lo.append(lo)
        self.hi.append(hi)
        self.range_sev.append(sev)

    def lookup(self, v: AnyValue) -> Int:
        var s = _as_text(v)
        var key = lower(s)
        for i in range(len(self.names)):
            if self.names[i] == key:
                return self.name_sev[i]
        if (
            v.kind == AnyValue.INT
            or v.kind == AnyValue.DOUBLE
            or v.kind == AnyValue.STR
        ):
            var n = -1
            var ok = s.byte_length() > 0
            var acc = 0
            for c in s.as_bytes():
                if not _is_digit(c):
                    ok = False
                    break
                acc = acc * 10 + Int(c) - 48
            if ok:
                n = acc
            if n >= 0:
                for i in range(len(self.lo)):
                    if n >= self.lo[i] and n <= self.hi[i]:
                        return self.range_sev[i]
        return 0


def _sev_name_number(name: String) -> Int:
    var n = lower(name)
    var base = List[String]()
    base.append("trace")
    base.append("debug")
    base.append("info")
    base.append("warn")
    base.append("error")
    base.append("fatal")
    var first = List[Int]()
    first.append(1)
    first.append(5)
    first.append(9)
    first.append(13)
    first.append(17)
    first.append(21)
    for i in range(6):
        if n == base[i]:
            return first[i]
        for k in range(2, 5):
            if n == base[i] + String(k):
                return first[i] + k - 1
    if n == "warning":
        return 13
    if n == "err":
        return 17
    return 0


def default_sev_map() -> SevMap:
    var m = SevMap()
    var base = List[String]()
    base.append("trace")
    base.append("debug")
    base.append("info")
    base.append("warn")
    base.append("error")
    base.append("fatal")
    for i in range(6):
        var first = _sev_name_number(base[i])
        m.add_name(base[i], first)
        for k in range(2, 5):
            m.add_name(base[i] + String(k), first + k - 1)
    m.add_name("warning", 13)
    m.add_name("err", 17)
    for k in range(1, 25):
        m.add_range(k, k, k)
    return m^


def _sev_add_item(mut m: SevMap, it: Node, sev: Int) raises:
    if it.is_map():
        m.add_range(it.int_("min"), it.int_("max"), sev)
        return
    var t = it.text
    var tl = lower(t)
    var b = tl.as_bytes()
    if len(b) == 3 and _is_digit(b[0]) and b[1] == 120 and b[2] == 120:
        var base = (Int(b[0]) - 48) * 100
        m.add_range(base, base + 99, sev)
        return
    m.add_name(t, sev)


struct SeverityCfg(Copyable, Movable):
    var enabled: Bool
    var from_: FieldRef
    var map: SevMap

    def __init__(out self):
        self.enabled = False
        self.from_ = FieldRef(0, List[String]())
        self.map = default_sev_map()

    @staticmethod
    def from_node(n: Node, from_default: String = "") raises -> SeverityCfg:
        var s = SeverityCfg()
        if n.is_null():
            return s^
        s.enabled = True
        var pf = n.str_("parse_from", from_default)
        if pf == "":
            raise Error("severity: parse_from is required")
        s.from_ = parse_field(pf)
        var preset = (
            SevMap() if n.str_("preset", "default") == "none" else default_sev_map()
        )
        var mp = n.get("mapping")
        if mp.is_map():
            var custom = SevMap()
            for i in range(len(mp.keys)):
                var sev = _sev_name_number(mp.keys[i])
                if sev == 0:
                    var kk = mp.keys[i]
                    var ok = kk.byte_length() > 0
                    var acc = 0
                    for c in kk.as_bytes():
                        if not _is_digit(c):
                            ok = False
                            break
                        acc = acc * 10 + Int(c) - 48
                    if ok:
                        sev = acc
                    else:
                        raise Error("severity: unknown severity name '" + kk + "'")
                var val = mp.items[i][].copy()
                if val.is_seq():
                    for j in range(val.size()):
                        _sev_add_item(custom, val.at(j), sev)
                else:
                    _sev_add_item(custom, val, sev)
            # custom entries take precedence over the preset
            for i in range(len(preset.names)):
                custom.names.append(preset.names[i])
                custom.name_sev.append(preset.name_sev[i])
            for i in range(len(preset.lo)):
                custom.lo.append(preset.lo[i])
                custom.hi.append(preset.hi[i])
                custom.range_sev.append(preset.range_sev[i])
            s.map = custom^
        else:
            s.map = preset^
        return s^

    def apply(self, mut e: Entry) raises:
        if not self.enabled:
            return
        var v = get_field(e, self.from_)
        if not v:
            raise Error("severity: field not found")
        e.sev_text = _as_text(v.value())
        e.sev_num = self.map.lookup(v.value())


# ---------------------------------------------------------------- operators


struct Op:
    comptime REGEX = 0
    comptime JSON = 1
    comptime MOVE = 2
    comptime COPY = 3
    comptime ADD = 4
    comptime REMOVE = 5
    comptime SEVERITY = 6


struct Operator(Movable):
    var kind: Int
    var id: String
    var drop_on_error: Bool
    var from_: FieldRef  # parse_from / move,copy from / add,remove field
    var to: FieldRef  # parse_to / move,copy to
    var regex: Regex
    var value: AnyValue
    var remove_all: Bool
    var ts: TimestampCfg
    var sev: SeverityCfg

    def __init__(out self, kind: Int) raises:
        self.kind = kind
        self.id = ""
        self.drop_on_error = False
        self.from_ = FieldRef(0, List[String]())
        self.to = FieldRef(1, List[String]())
        self.regex = Regex("")
        self.value = AnyValue(0)
        self.remove_all = False
        self.ts = TimestampCfg()
        self.sev = SeverityCfg()

    @staticmethod
    def from_node(n: Node) raises -> Operator:
        var ty = n.str_("type")
        if n.has("if"):
            raise Error("operator '" + ty + "': 'if' expressions are not supported")
        var op: Operator
        if ty == "regex_parser":
            op = Operator(Op.REGEX)
            op.regex = Regex(n.str_("regex"))
            if len(op.regex.names) < 2:
                raise Error("regex_parser: regex needs at least one capture group")
            var named = False
            for i in range(1, len(op.regex.names)):
                if op.regex.names[i] != "":
                    named = True
            if not named:
                raise Error("regex_parser: regex needs named capture groups")
        elif ty == "json_parser":
            op = Operator(Op.JSON)
        elif ty == "severity_parser":
            op = Operator(Op.SEVERITY)
            op.sev = SeverityCfg.from_node(n)
        elif ty == "move" or ty == "copy":
            op = Operator(Op.MOVE if ty == "move" else Op.COPY)
            op.from_ = parse_field(n.str_("from"))
            op.to = parse_field(n.str_("to"))
        elif ty == "add":
            op = Operator(Op.ADD)
            op.from_ = parse_field(n.str_("field"))
            var vn = n.get("value")
            if vn.is_scalar():
                if vn.text.startswith("EXPR("):
                    raise Error("add: EXPR values are not supported")
                if vn.quoted:
                    op.value = AnyValue(vn.text)
                elif vn.text == "true" or vn.text == "false":
                    op.value = AnyValue(vn.text == "true")
                else:
                    var isint = vn.text.byte_length() > 0
                    var k = 0
                    for c in vn.text.as_bytes():
                        if not (_is_digit(c) or (k == 0 and c == 45)):
                            isint = False
                        k += 1
                    op.value = AnyValue(Int(vn.text)) if isint else AnyValue(vn.text)
            elif vn.is_map():
                op.value = AnyValue.map()
                for i in range(len(vn.keys)):
                    op.value.put(vn.keys[i], AnyValue(vn.items[i][].text))
            else:
                raise Error("add: value is required")
        elif ty == "remove":
            op = Operator(Op.REMOVE)
            var f = n.str_("field")
            if f == "all":
                op.remove_all = True
            else:
                op.from_ = parse_field(f)
        else:
            raise Error("unsupported operator type '" + ty + "'")
        op.id = n.str_("id", ty)
        var oe = n.str_("on_error", "send")
        op.drop_on_error = oe == "drop" or oe == "drop_quiet"
        if ty == "regex_parser" or ty == "json_parser":
            if n.has("parse_from"):
                op.from_ = parse_field(n.str_("parse_from"))
            if n.has("parse_to"):
                op.to = parse_field(n.str_("parse_to"))
            op.ts = TimestampCfg.from_node(n.get("timestamp"))
            op.sev = SeverityCfg.from_node(n.get("severity"))
        return op^

    def _store_parsed(self, mut e: Entry, parsed: AnyValue) raises:
        if self.to.root == 1 and len(self.to.path) == 0:
            for i in range(len(parsed.keys)):
                _set_kv(e.attrs, parsed.keys[i], parsed.items[i][])
        else:
            set_field(e, self.to, parsed)

    def _finish(self, mut e: Entry) raises:
        """Timestamp and severity blocks: both run, the first error is raised."""
        var err = String("")
        try:
            self.sev.apply(e)
        except ex:
            err = String(ex)
        try:
            self.ts.apply(e)
        except ex:
            if err == "":
                err = String(ex)
        if err != "":
            raise Error(err)

    def run(mut self, mut e: Entry) raises:
        """Apply to `e`; raises on a per-entry error (the caller decides
        between send and drop)."""
        if self.kind == Op.REGEX:
            var v = get_field(e, self.from_)
            if not v or v.value().kind != AnyValue.STR:
                raise Error("regex_parser: field is not a string")
            var text = v.value().s
            if not self.regex.search(text):
                raise Error("regex_parser: regex did not match")
            var parsed = AnyValue.map()
            for g in range(1, len(self.regex.names)):
                if self.regex.names[g] == "":
                    continue
                var gv = self.regex.group(text, g)
                parsed.put(
                    self.regex.names[g], AnyValue(gv.value() if gv else String(""))
                )
            self._store_parsed(e, parsed)
            self._finish(e)
        elif self.kind == Op.JSON:
            var v = get_field(e, self.from_)
            if not v or v.value().kind != AnyValue.STR:
                raise Error("json_parser: field is not a string")
            var parsed = parse_any_json(v.value().s)
            if parsed.kind != AnyValue.MAP:
                raise Error("json_parser: not a JSON object")
            self._store_parsed(e, parsed)
            self._finish(e)
        elif self.kind == Op.SEVERITY:
            self.sev.apply(e)
        elif self.kind == Op.MOVE or self.kind == Op.COPY:
            var v = get_field(e, self.from_)
            if not v:
                raise Error("move/copy: source field not found")
            if self.kind == Op.MOVE:
                remove_field(e, self.from_)
            set_field(e, self.to, v.value())
        elif self.kind == Op.ADD:
            set_field(e, self.from_, self.value)
        elif self.kind == Op.REMOVE:
            if self.remove_all:
                e.attrs = List[KeyValue]()
                e.res = List[KeyValue]()
                e.body = AnyValue.empty()
            else:
                remove_field(e, self.from_)


def run_chain(mut ops: List[Operator], mut e: Entry) -> Bool:
    """Run every operator; False when the entry is dropped."""
    for i in range(len(ops)):
        try:
            ops[i].run(e)
        except:
            if ops[i].drop_on_error:
                return False
    return True
