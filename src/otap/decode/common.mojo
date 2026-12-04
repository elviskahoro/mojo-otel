"""Shared OTAP decoding pieces (OTAP-DEC-*): typed column handles, id delta and
quasi-delta decoding (OTAP spec 6.4), attribute tables, the AnyValue `type`
columns and resource / scope grouping of the root tables.

Column semantics follow the reference Go decoder (go/pkg/otel/*/otlp): absent
or null optional columns read as zero / empty, `id` columns are delta encoded
(null ids are skipped), attribute / event / link / exemplar `parent_id`s are
quasi-delta encoded, and a field metadata `encoding` of `plain` switches the
transformation off.
"""

from std.collections import Dict
from std.memory import ArcPointer

from mojo_otel.arrow.reader import ArrowArray, RecordBatch, field_meta
from mojo_otel.arrow.schema import (
    Field,
    K_INT,
    K_FLOAT64,
    K_FLOAT32,
    K_BOOL,
    K_UTF8,
    K_BINARY,
    K_FIXED_BINARY,
    K_TIMESTAMP,
    K_DURATION,
    K_STRUCT,
    K_LIST,
)
from mojo_otel.otap.decode.cbor import decode_cbor
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope, any_equal, norm_id

comptime W_INT = 1
comptime W_FLOAT = 2
comptime W_BOOL = 3
comptime W_STR = 4
comptime W_BIN = 5
comptime W_FIXED = 6
comptime W_TS = 7
comptime W_DUR = 8
comptime W_STRUCT = 9
comptime W_LIST = 10


def _kind_ok(kind: Int, want: Int) -> Bool:
    if want == W_INT:
        return kind == K_INT
    if want == W_FLOAT:
        return kind == K_FLOAT64 or kind == K_FLOAT32
    if want == W_BOOL:
        return kind == K_BOOL
    if want == W_STR:
        return kind == K_UTF8
    if want == W_BIN:
        return kind == K_BINARY or kind == K_UTF8
    if want == W_FIXED:
        return kind == K_FIXED_BINARY
    if want == W_TS:
        return kind == K_TIMESTAMP
    if want == W_DUR:
        return kind == K_DURATION or kind == K_TIMESTAMP
    if want == W_STRUCT:
        return kind == K_STRUCT
    if want == W_LIST:
        return kind == K_LIST
    return False


struct Col(Copyable, Movable):
    """A column of a decoded record batch, possibly absent (`ok` False). Row
    accessors return zero / empty values for absent and null cells."""

    var a: ArcPointer[ArrowArray]
    var f: Field
    var ok: Bool

    def __init__(out self):
        self.a = ArcPointer(ArrowArray(0, 0))
        self.f = Field("", K_INT)
        self.ok = False

    def __init__(out self, var a: ArcPointer[ArrowArray], var f: Field):
        self.a = a^
        self.f = f^
        self.ok = True

    def is_null(self, i: Int) -> Bool:
        return (not self.ok) or (not self.a[].valid_at(i))

    def is_plain(self) -> Bool:
        return field_meta(self.f, "encoding") == "plain"

    def int(self, i: Int) -> Int:
        if self.is_null(i):
            return 0
        return self.a[].int_at(i)

    def ts(self, i: Int) -> Int:
        if self.is_null(i):
            return 0
        return self.a[].timestamp_ns(i)

    def f64(self, i: Int) -> Float64:
        if self.is_null(i):
            return 0.0
        return self.a[].f64_at(i)

    def bool(self, i: Int) -> Bool:
        if self.is_null(i):
            return False
        return self.a[].bool_at(i)

    def string(self, i: Int) raises -> String:
        if self.is_null(i):
            return String("")
        return self.a[].str_at(i)

    def bytes(self, i: Int) -> List[UInt8]:
        if self.is_null(i):
            return List[UInt8]()
        return self.a[].bytes_at(i)

    def mask(self) -> Int:
        """All-ones mask of an unsigned integer column's width (-1 for 64 bit)."""
        if not self.ok or self.a[].width >= 8 or self.a[].width <= 0:
            return -1
        return (1 << (8 * self.a[].width)) - 1


def top(
    batch: RecordBatch, name: String, want: Int, required: Bool = False
) raises -> Col:
    """Top-level column `name` of the expected type; absent -> `Col()` unless
    `required`."""
    var i = batch.index_of(name)
    if i < 0:
        if required:
            raise Error("missing required column " + name)
        return Col()
    if not _kind_ok(batch.columns[i][].kind, want):
        raise Error("column " + name + " has an unexpected type")
    return Col(batch.columns[i], batch.fields[i].copy())


def sub(parent: Col, name: String, want: Int) raises -> Col:
    """Child `name` of a struct column (absent parent or child -> `Col()`)."""
    if not parent.ok:
        return Col()
    var i = parent.a[].child(name)
    if i < 0:
        return Col()
    if not _kind_ok(parent.a[].children[i][].kind, want):
        raise Error("column " + parent.f.name + "." + name + " has an unexpected type")
    return Col(parent.a[].children[i], parent.f.children[i][].copy())


def fixed_bytes(c: Col, i: Int, width: Int, what: String) raises -> List[UInt8]:
    """Row of a FixedSizeBinary(width) id column. Null, absent and all-zero ids
    (the Go exporter writes absent ids as zero bytes) all decode as absent
    (empty), the way the Collector treats them."""
    if c.is_null(i):
        return List[UInt8]()
    if c.a[].width != width:
        raise Error(what + " must be FixedSizeBinary(" + String(width) + ")")
    return norm_id(c.a[].bytes_at(i))


# ---------------------------------------------------------------------------
# id columns
# ---------------------------------------------------------------------------


def delta_ids(c: Col, n: Int) -> List[Int]:
    """Absolute values of a delta encoded nullable `id` column: running sum
    over the non-null rows, -1 for null rows (and for an absent column)."""
    var out = List[Int](capacity=n)
    var acc = 0
    var plain = c.is_plain()
    var m = c.mask()
    for i in range(n):
        if c.is_null(i):
            out.append(-1)
            continue
        var v = c.int(i)
        if plain:
            acc = v
        else:
            acc = (acc + v) & m
        out.append(acc)
    return out^


def delta_dense(c: Col, n: Int) -> List[Int]:
    """Running sum where a null (or absent) delta counts as 0 (data point
    `parent_id`, resource / scope id)."""
    var out = List[Int](capacity=n)
    var acc = 0
    var plain = c.is_plain()
    var m = c.mask()
    for i in range(n):
        var v = c.int(i)
        if plain:
            acc = v
        else:
            acc = (acc + v) & m
        out.append(acc)
    return out^


# ---------------------------------------------------------------------------
# AnyValue columns and attribute tables
# ---------------------------------------------------------------------------


struct AnyCols(Movable):
    """The `str`/`int`/`double`/`bool`/`bytes`/`ser` value columns of an
    attribute table or of the LOGS `body` struct."""

    var type: Col
    var s: Col
    var i: Col
    var d: Col
    var b: Col
    var y: Col
    var ser: Col

    def __init__(out self):
        self.type = Col()
        self.s = Col()
        self.i = Col()
        self.d = Col()
        self.b = Col()
        self.y = Col()
        self.ser = Col()

    def value(self, row: Int) raises -> AnyValue:
        """AnyValue of `row` selected by the `type` column (OTAP type codes:
        0 empty, 1 str, 2 int, 3 double, 4 bool, 5 map, 6 slice, 7 bytes)."""
        var t = self.type.int(row)
        if self.type.is_null(row) or t == 0:
            return AnyValue.empty()
        if t == 1:
            if not self.s.ok:
                return AnyValue.empty()
            return AnyValue(self.s.string(row))
        if t == 2:
            if not self.i.ok:
                return AnyValue.empty()
            return AnyValue(self.i.int(row))
        if t == 3:
            if not self.d.ok:
                return AnyValue.empty()
            return AnyValue(self.d.f64(row))
        if t == 4:
            if not self.b.ok:
                return AnyValue.empty()
            return AnyValue(self.b.bool(row))
        if t == 5 or t == 6:
            if not self.ser.ok or self.ser.is_null(row):
                return AnyValue.empty()
            return decode_cbor(self.ser.bytes(row))
        if t == 7:
            if not self.y.ok:
                return AnyValue.empty()
            return AnyValue(self.y.bytes(row))
        raise Error("AnyValue type " + String(t) + " is out of range 0-7")


def any_cols(
    s: Col, i: Col, d: Col, b: Col, y: Col, ser: Col, type: Col
) -> AnyCols:
    var c = AnyCols()
    c.s = s.copy()
    c.i = i.copy()
    c.d = d.copy()
    c.b = b.copy()
    c.y = y.copy()
    c.ser = ser.copy()
    c.type = type.copy()
    return c^


def _same_value(a: AnyValue, b: AnyValue) -> Bool:
    """Quasi-delta equality: map, slice and empty values never match."""
    if a.kind != b.kind:
        return False
    if (
        a.kind == AnyValue.MAP
        or a.kind == AnyValue.ARRAY
        or a.kind == AnyValue.EMPTY
    ):
        return False
    return any_equal(a, b)


comptime AttrStore = Dict[Int, List[KeyValue]]


def attrs_from(batch: RecordBatch) raises -> AttrStore:
    """Decode an attributes table (spec 5.4) into parent id -> attributes in
    row order. `parent_id` is quasi-delta decoded (type, key, value)."""
    var out = AttrStore()
    var n = batch.num_rows
    var parent = top(batch, "parent_id", W_INT, True)
    var key = top(batch, "key", W_STR, True)
    var vals = any_cols(
        top(batch, "str", W_STR),
        top(batch, "int", W_INT),
        top(batch, "double", W_FLOAT),
        top(batch, "bool", W_BOOL),
        top(batch, "bytes", W_BIN),
        top(batch, "ser", W_BIN),
        top(batch, "type", W_INT, True),
    )
    var plain = parent.is_plain()
    var m = parent.mask()
    var have_prev = False
    var prev_key = String("")
    var prev_val = AnyValue.empty()
    var prev_pid = 0
    for r in range(n):
        var k = key.string(r)
        var v = vals.value(r)
        var d = parent.int(r)
        var pid = d
        if (
            not plain
            and have_prev
            and k == prev_key
            and _same_value(prev_val, v)
        ):
            pid = (prev_pid + d) & m
        have_prev = True
        prev_key = k
        prev_val = v.copy()
        prev_pid = pid
        if pid not in out:
            out[pid] = List[KeyValue]()
        out[pid].append(KeyValue(k, v))
    return out^


def take_attrs(store: AttrStore, id: Int) raises -> List[KeyValue]:
    """Attributes of `id` (empty for a null id or unknown parent)."""
    if id < 0 or id not in store:
        return List[KeyValue]()
    return store[id].copy()


# ---------------------------------------------------------------------------
# Root tables: resource / scope runs
# ---------------------------------------------------------------------------


struct RootIds(Movable):
    """The resource, scope and schema_url columns of a LOGS / SPANS / METRICS
    table. `new_group(row)` is True when a row starts a new (resource, scope)
    run: the reference decoder opens a new ResourceX when the cumulative
    resource id changes and a new ScopeX when the scope id changes (or the
    resource did)."""

    var res_id: Col
    var res_url: Col
    var res_dropped: Col
    var sc_id: Col
    var sc_name: Col
    var sc_ver: Col
    var sc_dropped: Col
    var url: Col
    var res_abs: List[Int]
    var sc_abs: List[Int]
    var res_attrs: AttrStore
    var scope_attrs: AttrStore

    def __init__(
        out self,
        batch: RecordBatch,
        var res_attrs: AttrStore,
        var scope_attrs: AttrStore,
    ) raises:
        var res = top(batch, "resource", W_STRUCT)
        var sc = top(batch, "scope", W_STRUCT)
        self.res_id = sub(res, "id", W_INT)
        self.res_url = sub(res, "schema_url", W_STR)
        self.res_dropped = sub(res, "dropped_attributes_count", W_INT)
        self.sc_id = sub(sc, "id", W_INT)
        self.sc_name = sub(sc, "name", W_STR)
        self.sc_ver = sub(sc, "version", W_STR)
        self.sc_dropped = sub(sc, "dropped_attributes_count", W_INT)
        self.url = top(batch, "schema_url", W_STR)
        # A null struct row makes its children read as null (valid bitmap of
        # the struct is ignored by `sub`, so fold it in here).
        self.res_abs = delta_dense(self.res_id, batch.num_rows)
        self.sc_abs = delta_dense(self.sc_id, batch.num_rows)
        self.res_attrs = res_attrs^
        self.scope_attrs = scope_attrs^

    def new_group(self, row: Int) -> Bool:
        if row == 0:
            return True
        return (
            self.res_abs[row] != self.res_abs[row - 1]
            or self.sc_abs[row] != self.sc_abs[row - 1]
        )

    def resource(self, row: Int) raises -> Resource:
        var r = Resource()
        if not self.res_id.is_null(row):
            r.attributes = take_attrs(self.res_attrs, self.res_abs[row])
        r.schema_url = self.res_url.string(row)
        r.dropped_attributes_count = self.res_dropped.int(row)
        return r^

    def scope(self, row: Int) raises -> Scope:
        var s = Scope(self.sc_name.string(row), self.sc_ver.string(row))
        if not self.sc_id.is_null(row):
            s.attributes = take_attrs(self.scope_attrs, self.sc_abs[row])
        s.schema_url = self.url.string(row)
        s.dropped_attributes_count = self.sc_dropped.int(row)
        return s^


def u64(v: Int) -> UInt64:
    return UInt64(v)


def u32(v: Int) -> UInt32:
    return UInt32(v & 0xFFFFFFFF)
