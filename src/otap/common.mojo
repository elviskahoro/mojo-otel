"""Shared OTAP building blocks: AnyValue type codes, attribute tables with
sorting and quasi-delta `parent_id` encoding (spec 5.4, 6.4.3), and a persistent
per-payload-type Arrow IPC stream (OTAP-COMMON-*).

AnyValue type codes follow docs/decisions.md.
"""

from mojo_otel.arrow import *
from mojo_otel.sdk.types import AnyValue, KeyValue
from mojo_otel.otap.cbor import encode_cbor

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
    if a.kind == T_MAP or a.kind == T_SLICE:
        return False  # map/slice rows are never delta encoded (spec 6.4.3)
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
    """Stable insertion/merge hybrid: binary-insertion sort, fine for batches."""
    for i in range(1, len(rows)):
        var cur = rows[i].copy()
        var lo = 0
        var hi = i
        while lo < hi:
            var mid = (lo + hi) // 2
            if less(cur, rows[mid]):
                hi = mid
            else:
                lo = mid + 1
        var j = i
        while j > lo:
            rows[j] = rows[j - 1].copy()
            j -= 1
        rows[lo] = cur^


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


struct Table(Movable):
    """One payload type's persistent IPC stream."""

    var writer: StreamWriter
    var started: Bool

    def __init__(out self):
        self.writer = StreamWriter()
        self.started = False

    def encode(
        mut self, schema: Schema, batch: RecordBatchBuilder
    ) raises -> List[UInt8]:
        var out = List[UInt8]()
        if not self.started:
            out = self.writer.write_schema(schema)
            self.started = True
        var b = self.writer.write_batch(batch)
        for x in b:
            out.append(x)
        return out^
