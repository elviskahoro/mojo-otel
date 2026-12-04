"""Shared OTAP building blocks: AnyValue type codes, attribute tables with
sorting and quasi-delta `parent_id` encoding (spec 5.4, 6.4.3), and a persistent
per-payload-type Arrow IPC stream (OTAP-COMMON-*).

AnyValue type codes follow docs/decisions.md.
"""

from mojo_otel.arrow import *
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from mojo_otel.otap.cbor import encode_cbor
from mojo_otel.proto.arrow import ArrowPayload
from std.collections import Dict
from mojo_otel.arrow.schema import K_INT, K_UTF8, K_FIXED_BINARY, K_STRUCT
from std.memory import ArcPointer

comptime T_EMPTY = 0
comptime T_STR = 1
comptime T_INT = 2
comptime T_DOUBLE = 3
comptime T_BOOL = 4
comptime T_MAP = 5
comptime T_SLICE = 6
comptime T_BYTES = 7


def attrs_schema(parent_bits: Int) -> Schema:
    """Attributes schema (spec 5.4): parent_bits 16 (U16) or 32 (U32)."""
    var s = Schema()
    s.add_field(int_field("parent_id", parent_bits, False, nullable=False))
    s.add_field(utf8_field("key", nullable=False))
    s.add_field(int_field("type", 8, False, nullable=False))
    s.add_field(utf8_field("str"))
    s.add_field(int_field("int", 64, True))
    s.add_field(float64_field("double"))
    s.add_field(bool_field("bool"))
    s.add_field(binary_field("bytes"))
    s.add_field(binary_field("ser"))  # CBOR for Map (5) / Slice (6)
    return s^


struct Row(Copyable, Movable):
    var parent: Int
    var kind: Int
    var key: String
    var s: String
    var i: Int
    var d: Float64
    var b: List[UInt8]

    def __init__(out self, parent: Int, kv: KeyValue):
        self.parent = parent
        self.key = kv.key
        self.s = ""
        self.i = 0
        self.d = 0.0
        self.b = List[UInt8]()
        var k = kv.value.kind
        if k == AnyValue.STR:
            self.kind = T_STR
            self.s = kv.value.s
        elif k == AnyValue.INT:
            self.kind = T_INT
            self.i = kv.value.i
        elif k == AnyValue.DOUBLE:
            self.kind = T_DOUBLE
            self.d = kv.value.d
        elif k == AnyValue.BYTES:
            self.kind = T_BYTES
            self.b = kv.value.b.copy()
        elif k == AnyValue.EMPTY:
            self.kind = T_EMPTY  # type 0, every value column null
        elif k == AnyValue.MAP or k == AnyValue.ARRAY:
            self.kind = T_MAP if k == AnyValue.MAP else T_SLICE
            self.b = encode_cbor(kv.value)  # CBOR in the `ser` column
        else:
            self.kind = T_BOOL
            self.i = kv.value.i


def same_value(a: Row, b: Row) -> Bool:
    """type, key and active value equal (the quasi-delta equality columns)."""
    if a.kind != b.kind or a.key != b.key:
        return False
    if a.kind == T_MAP or a.kind == T_SLICE or a.kind == T_EMPTY:
        return False  # map/slice/empty rows are never delta encoded (spec 6.4.3)
    if a.kind == T_STR:
        return a.s == b.s
    if a.kind == T_DOUBLE:
        return a.d == b.d
    if a.kind == T_BYTES:
        return bytes_cmp(a.b, b.b) == 0
    return a.i == b.i


def bytes_cmp(a: List[UInt8], b: List[UInt8]) -> Int:
    var n = len(a) if len(a) < len(b) else len(b)
    for i in range(n):
        if a[i] != b[i]:
            return -1 if a[i] < b[i] else 1
    if len(a) == len(b):
        return 0
    return -1 if len(a) < len(b) else 1


def less(a: Row, b: Row) -> Bool:
    """Sort order: type, key, value, then parent id."""
    if a.kind != b.kind:
        return a.kind < b.kind
    if a.key != b.key:
        return a.key < b.key
    if a.kind == T_STR:
        if a.s != b.s:
            return a.s < b.s
    elif a.kind == T_DOUBLE:
        if a.d != b.d:
            return a.d < b.d
    elif a.kind == T_BYTES or a.kind == T_MAP or a.kind == T_SLICE:
        var c = bytes_cmp(a.b, b.b)
        if c != 0:
            return c < 0
    elif a.i != b.i:
        return a.i < b.i
    return a.parent < b.parent


def sort_rows(mut rows: List[Row]):
    """Stable merge sort (BENCH-050: was a binary-insertion sort that shifted
    whole Rows, O(n^2) copies; 97% of the collector's CPU on 1000-record OTAP
    batches). Sorts an index permutation, then moves each row once. Equal rows
    keep their input order, exactly like the insertion sort it replaces."""
    var n = len(rows)
    if n < 2:
        return
    var idx = List[Int](capacity=n)
    for i in range(n):
        idx.append(i)
    var tmp = List[Int](length=n, fill=0)
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var a = lo
            var b = mid
            var o = lo
            while a < mid and b < hi:
                if less(rows[idx[b]], rows[idx[a]]):
                    tmp[o] = idx[b]
                    b += 1
                else:
                    tmp[o] = idx[a]
                    a += 1
                o += 1
            while a < mid:
                tmp[o] = idx[a]
                a += 1
                o += 1
            while b < hi:
                tmp[o] = idx[b]
                b += 1
                o += 1
            lo += 2 * width
        swap(idx, tmp)
        width *= 2
    var out = List[Row](capacity=n)
    for i in range(n):
        out.append(rows[idx[i]].copy())
    rows = out^


struct AttrRows(Movable):
    var rows: List[Row]
    var n: Int
    var parent_width: Int  # bytes: 2 (U16) or 4 (U32)

    def __init__(out self, parent_width: Int):
        self.rows = List[Row]()
        self.n = 0
        self.parent_width = parent_width

    def add(mut self, parent_id: Int, kv: KeyValue) raises:
        self.rows.append(Row(parent_id, kv))
        self.n += 1

    def finish(mut self) raises -> RecordBatchBuilder:
        """Sort, then quasi-delta encode parent_id (spec 6.4.3)."""
        sort_rows(self.rows)
        var parent = ArrayBuilder.fixed(self.parent_width)
        var key = ArrayBuilder.varlen()
        var kind = ArrayBuilder.fixed(1)
        var vs = ArrayBuilder.varlen()
        var vi = ArrayBuilder.fixed(8)
        var vd = ArrayBuilder.fixed(8)
        var vb = ArrayBuilder.boolean()
        var vy = ArrayBuilder.varlen()
        var vser = ArrayBuilder.varlen()
        for r in range(len(self.rows)):
            ref row = self.rows[r]
            if r > 0 and same_value(row, self.rows[r - 1]):
                parent.append_int(row.parent - self.rows[r - 1].parent)
            else:
                parent.append_int(row.parent)
            key.append_str(row.key)
            kind.append_int(row.kind)
            if row.kind == T_STR:
                vs.append_str(row.s)
            else:
                vs.append_null()
            if row.kind == T_INT:
                vi.append_int(row.i)
            else:
                vi.append_null()
            if row.kind == T_DOUBLE:
                vd.append_f64(row.d)
            else:
                vd.append_null()
            if row.kind == T_BOOL:
                vb.append_bool(row.i != 0)
            else:
                vb.append_null()
            if row.kind == T_BYTES:
                vy.append_bytes(row.b)
            else:
                vy.append_null()
            if row.kind == T_MAP or row.kind == T_SLICE:
                vser.append_bytes(row.b)
            else:
                vser.append_null()
        var rb = RecordBatchBuilder()
        rb.add_column(parent.finish())
        rb.add_column(key.finish())
        rb.add_column(kind.finish())
        rb.add_column(vs.finish())
        rb.add_column(vi.finish())
        rb.add_column(vd.finish())
        rb.add_column(vb.finish())
        rb.add_column(vy.finish())
        rb.add_column(vser.finish())
        return rb^


struct DictSpec(Copyable, Movable):
    """A column eligible for dictionary encoding (spec section 5, "Optimized
    Encodings"). `path` is the dotted field path ("key", "scope.name");
    `min_bits` the smallest index width the spec allows (8 or 16)."""

    var path: String
    var min_bits: Int

    def __init__(out self, path: String, min_bits: Int):
        self.path = path
        self.min_bits = min_bits


def dspec(path: String, min_bits: Int = 8) -> DictSpec:
    return DictSpec(path, min_bits)


def attrs_specs() -> List[DictSpec]:
    """Attribute tables: `key` Dict(u8/u16); str/bytes/ser Dict(u16) only."""
    var l = List[DictSpec]()
    l.append(dspec("key", 8))
    l.append(dspec("str", 16))
    l.append(dspec("int", 16))  # Int64 values: Dict(u16) only
    l.append(dspec("bytes", 16))
    l.append(dspec("ser", 16))
    return l^


comptime PLAIN = 99  # width marker: column is not dictionary encoded


def dkey(b: List[UInt8]) -> String:
    """Dictionary lookup key: the value's bytes as a String (only hashed and
    compared bytewise, never validated or printed). BENCH-051: one memcpy
    instead of a `chr` + append per byte."""
    return String(unsafe_from_utf8=Span(b))


struct _Raw(Movable):
    """Per-row values of one eligible column in the current batch."""

    var rows: List[List[UInt8]]
    var valid: List[Bool]
    var fixed_width: Int  # FixedSizeBinary width or integer byte width
    var is_string: Bool

    def __init__(out self):
        self.rows = List[List[UInt8]]()
        self.valid = List[Bool]()
        self.fixed_width = 0
        self.is_string = True


struct _DState(Movable):
    """Persistent dictionary of one column within the current IPC stream."""

    var values: List[List[UInt8]]
    var lookup: Dict[String, Int]
    var bits: Int  # 0 unset, 8, 16, PLAIN
    var idx: List[Int]  # per-row dictionary index of the current batch, -1 null

    def __init__(out self):
        self.values = List[List[UInt8]]()
        self.lookup = Dict[String, Int]()
        self.bits = 0
        self.idx = List[Int]()

    def clear(mut self):
        self.values = List[List[UInt8]]()
        self.lookup = Dict[String, Int]()
        self.idx = List[Int]()

    def intern(mut self, raw: _Raw):
        self.idx = List[Int]()
        for r in range(len(raw.rows)):
            if not raw.valid[r]:
                self.idx.append(-1)
                continue
            var k = dkey(raw.rows[r])
            var hit = self.lookup.get(k)
            if hit:
                self.idx.append(hit.value())
            else:
                var n = len(self.values)
                self.values.append(raw.rows[r].copy())
                self.lookup[k] = n
                self.idx.append(n)


def _le32(b: List[UInt8], at: Int) -> Int:
    return (
        Int(b[at])
        | (Int(b[at + 1]) << 8)
        | (Int(b[at + 2]) << 16)
        | (Int(b[at + 3]) << 24)
    )


def _fill_raw(f: Field, c: Column, mut raw: _Raw):
    raw.is_string = f.kind == K_UTF8
    raw.fixed_width = f.byte_width if f.kind == K_FIXED_BINARY else 0
    if f.kind == K_INT:
        raw.fixed_width = f.bits // 8  # integer dictionary: LE value bytes
    for r in range(c.length):
        var ok = True
        if c.null_count > 0:
            ok = (Int(c.validity[r >> 3]) >> (r & 7)) & 1 == 1
        raw.valid.append(ok)
        var v = List[UInt8]()
        if ok:
            if f.kind == K_FIXED_BINARY or f.kind == K_INT:
                var w = raw.fixed_width
                for j in range(w):
                    v.append(c.buffers[0][r * w + j])
            else:
                var a = _le32(c.buffers[0], r * 4)
                var e = _le32(c.buffers[0], r * 4 + 4)
                v.extend(Span(c.buffers[1])[a:e])
        raw.rows.append(v^)


def _extract(
    f: Field, c: Column, path: String, specs: List[DictSpec], mut raws: List[_Raw]
):
    for k in range(len(specs)):
        if specs[k].path == path:
            _fill_raw(f, c, raws[k])
            return
    if f.kind == K_STRUCT:
        for j in range(len(f.children)):
            _extract(
                f.children[j][],
                c.children[j][],
                path + "." + f.children[j][].name,
                specs,
                raws,
            )


def _rewrite(
    f: Field,
    c: Column,
    path: String,
    specs: List[DictSpec],
    states: List[_DState],
    mut nf: Field,
    mut nc: Column,
) raises:
    for k in range(len(specs)):
        if specs[k].path == path and states[k].bits != PLAIN:
            nf = f.copy()
            nf.dict_id = k
            nf.index_bits = states[k].bits
            var ab = ArrayBuilder.fixed(states[k].bits // 8)
            for r in range(len(states[k].idx)):
                if states[k].idx[r] < 0:
                    ab.append_null()
                else:
                    ab.append_int(states[k].idx[r])
            nc = ab.finish()
            return
    nf = f.copy()
    nc = c.copy()
    if f.kind == K_STRUCT:
        nf.children = List[ArcPointer[Field]]()
        nc.children = List[ArcPointer[Column]]()
        for j in range(len(f.children)):
            var cf = Field("", K_INT)
            var cc = Column(0)
            _rewrite(
                f.children[j][],
                c.children[j][],
                path + "." + f.children[j][].name,
                specs,
                states,
                cf,
                cc,
            )
            nf.children.append(ArcPointer(cf^))
            nc.children.append(ArcPointer(cc^))


struct Table(Movable):
    """One payload type's persistent IPC stream with adaptive dictionary
    encoding (spec 4.2, 4.3).

    Eligible columns (`DictSpec`) are dictionary encoded with the narrowest
    index type (u8 up to 256 distinct values, then u16, then plain Utf8 /
    Binary / integer above 65536). Integer columns (Int32/Int64) use integer
    dictionaries whose values are stored as little-endian bytes. Dictionaries persist across batches (delta
    dictionaries). Any change of a column's encoding is a schema reset: the
    `schema_id` (base id plus the per-column widths) changes, a new IPC stream
    starts with a fresh schema message, and all dictionary state restarts.
    Widths only grow, so a schema id is never reused."""

    var writer: StreamWriter
    var started: Bool
    var states: List[_DState]
    var sent: List[Int]  # per column: dictionary entries already sent in this stream
    var schema_id: String
    var resets: Int
    var base_id: String  # base schema id of the current stream
    var dictionaries: Bool  # False: always plain columns (size baseline)

    def __init__(out self):
        self.dictionaries = True
        self.writer = StreamWriter()
        self.started = False
        self.states = List[_DState]()
        self.sent = List[Int]()
        self.schema_id = String("")
        self.resets = 0
        self.base_id = String("")

    def encode(
        mut self, schema: Schema, batch: RecordBatchBuilder
    ) raises -> List[UInt8]:
        """Plain (no dictionary) encoding of one batch."""
        var out = List[UInt8]()
        if not self.started:
            out = self.writer.write_schema(schema)
            self.started = True
        var b = self.writer.write_batch(batch)
        for x in b:
            out.append(x)
        return out^

    def payload(
        mut self,
        base: String,
        ptype: Int,
        schema: Schema,
        batch: RecordBatchBuilder,
        all_specs: List[DictSpec],
    ) raises -> ArrowPayload:
        var specs = all_specs.copy() if self.dictionaries else List[DictSpec]()
        var n = len(specs)
        while len(self.states) < n:
            self.states.append(_DState())
            self.sent.append(0)
        var raws = List[_Raw]()
        for _ in range(n):
            raws.append(_Raw())
        for i in range(len(schema.fields)):
            _extract(
                schema.fields[i], batch.columns[i], schema.fields[i].name, specs, raws
            )

        # Intern into the running dictionaries and pick each column's width.
        var reset = not self.started
        if self.started and base != self.base_id:
            reset = True  # column set changed: new schema, new stream
        self.base_id = base
        var want = List[Int]()
        for k in range(n):
            if self.states[k].bits == PLAIN:
                want.append(PLAIN)
                continue
            self.states[k].intern(raws[k])
            var cnt = len(self.states[k].values)
            var need = 8
            if cnt > 65536:
                need = PLAIN
            elif cnt > 256:
                need = 16
            var w = specs[k].min_bits
            if need > w:
                w = need
            if self.states[k].bits > w:
                w = self.states[k].bits
            want.append(w)
            if w != self.states[k].bits:
                reset = True
        if reset and self.started:
            # Schema reset: a fresh IPC stream, dictionaries restart from
            # this batch alone; the new widths are never narrower.
            for k in range(n):
                self.states[k].clear()
                self.sent[k] = 0
                if want[k] != PLAIN:
                    self.states[k].intern(raws[k])
            self.resets += 1
        for k in range(n):
            self.states[k].bits = want[k]
            if want[k] == PLAIN:
                self.states[k].clear()

        var ns = Schema()
        ns.meta_keys = schema.meta_keys.copy()
        ns.meta_vals = schema.meta_vals.copy()
        var nb = RecordBatchBuilder()
        for i in range(len(schema.fields)):
            var nf = Field("", K_INT)
            var nc = Column(0)
            _rewrite(
                schema.fields[i],
                batch.columns[i],
                schema.fields[i].name,
                specs,
                self.states,
                nf,
                nc,
            )
            ns.add_field(nf^)
            nb.add_column(nc^)
        for k in range(n):
            if self.states[k].bits != PLAIN:
                # Only entries not yet sent in this stream are copied.
                var d = DictValues(k, raws[k].is_string, raws[k].fixed_width)
                var total = len(self.states[k].values)
                d.offset = self.sent[k]
                for j in range(self.sent[k], total):
                    d.values.append(self.states[k].values[j].copy())
                self.sent[k] = total
                nb.add_dictionary(d^)

        var out = List[UInt8]()
        if reset:
            var sid = base
            sid += "/"
            for k in range(n):
                if k > 0:
                    sid += "."
                if want[k] == PLAIN:
                    sid += "p"
                else:
                    sid += String(want[k])
            self.schema_id = sid
            if self.started:
                self.writer = StreamWriter()
            out = self.writer.write_schema(ns)
            self.started = True
        var bytes = self.writer.write_batch(nb)
        for x in bytes:
            out.append(x)
        return ArrowPayload(self.schema_id, ptype, out^)


def id_delta(row: Int, first_in_group: Bool) -> Int:
    """Delta-encoded `resource.id` / `scope.id` of one row when ids are
    assigned 0, 1, 2.. per non-empty group: 0 for row 0, 1 on the first row of
    a later group, else 0."""
    if row == 0 or not first_in_group:
        return 0
    return 1


struct RootCols(Copyable, Movable):
    """Optional resource / scope columns of a root table (LOGS, UNIVARIATE
    _METRICS): `resource.schema_url`, `resource.dropped_attributes_count`,
    `scope.dropped_attributes_count` and the top-level `schema_url` (the
    scope's). Like the optional SPANS columns they appear when first non-empty
    and then stay (null when empty); the set is part of the base schema id."""

    var res_schema_url: Bool
    var res_dropped: Bool
    var scope_dropped: Bool
    var schema_url: Bool

    def __init__(out self):
        self.res_schema_url = False
        self.res_dropped = False
        self.scope_dropped = False
        self.schema_url = False

    def suffix(self) -> String:
        var s = String()
        if self.schema_url:
            s += "u"
        if self.res_schema_url:
            s += "r"
        if self.res_dropped:
            s += "d"
        if self.scope_dropped:
            s += "s"
        return s^

    def absorb(mut self, res: Resource, sc: Scope):
        if res.schema_url.byte_length() > 0:
            self.res_schema_url = True
        if res.dropped_attributes_count != 0:
            self.res_dropped = True
        if sc.schema_url.byte_length() > 0:
            self.schema_url = True
        if sc.dropped_attributes_count != 0:
            self.scope_dropped = True

    def add_resource_fields(self, mut f: List[Field]):
        if self.res_schema_url:
            f.append(utf8_field("schema_url"))
        if self.res_dropped:
            f.append(int_field("dropped_attributes_count", 32, False))

    def add_scope_fields(self, mut f: List[Field]):
        if self.scope_dropped:
            f.append(int_field("dropped_attributes_count", 32, False))

    def add_top_field(self, mut s: Schema):
        if self.schema_url:
            s.add_field(utf8_field("schema_url"))


struct RootBuilders(Movable):
    """Per-row builders of the `RootCols` columns."""

    var res_url: ArrayBuilder
    var res_drop: ArrayBuilder
    var sc_drop: ArrayBuilder
    var sc_url: ArrayBuilder

    def __init__(out self):
        self.res_url = ArrayBuilder.varlen()
        self.res_drop = ArrayBuilder.fixed(4)
        self.sc_drop = ArrayBuilder.fixed(4)
        self.sc_url = ArrayBuilder.varlen()

    def add(mut self, res: Resource, sc: Scope):
        if res.schema_url.byte_length() > 0:
            self.res_url.append_str(res.schema_url)
        else:
            self.res_url.append_null()
        if res.dropped_attributes_count != 0:
            self.res_drop.append_int(res.dropped_attributes_count)
        else:
            self.res_drop.append_null()
        if sc.dropped_attributes_count != 0:
            self.sc_drop.append_int(sc.dropped_attributes_count)
        else:
            self.sc_drop.append_null()
        if sc.schema_url.byte_length() > 0:
            self.sc_url.append_str(sc.schema_url)
        else:
            self.sc_url.append_null()

    def resource_cols(mut self, o: RootCols, mut c: List[Column]) raises:
        if o.res_schema_url:
            c.append(self.res_url.finish())
        if o.res_dropped:
            c.append(self.res_drop.finish())

    def scope_cols(mut self, o: RootCols, mut c: List[Column]) raises:
        if o.scope_dropped:
            c.append(self.sc_drop.finish())

    def top_col(mut self, o: RootCols, mut rb: RecordBatchBuilder) raises:
        if o.schema_url:
            rb.add_column(self.sc_url.finish())


def base_id(base: String, suffix: String) -> String:
    """`base` or `base+suffix` (the schema id of a column set)."""
    if suffix.byte_length() == 0:
        return base
    return base + "+" + suffix
