"""OTAP logs encoder (OTAP-LOGS-*): SDK log records to Arrow IPC payloads.

Produces the LOGS, LOG_ATTRS, RESOURCE_ATTRS and SCOPE_ATTRS tables of the
OTel Arrow protocol (otel-arrow docs/otap-spec.md, section 5.1 and 5.4).
Id columns use the default transport encodings (spec 6.4: delta for `id`,
quasi-delta for `parent_id`, no metadata), AnyValue type codes
follow the reference implementation (docs/decisions.md).

One `OtapLogsEncoder` owns one persistent Arrow IPC stream per payload type:
the schema message is sent with the first batch only.
"""

from mojo_otel.arrow import *
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    PAYLOAD_LOGS,
    PAYLOAD_LOG_ATTRS,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_SCOPE_ATTRS,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope

# AnyValue discriminants (docs/decisions.md).
comptime T_EMPTY = 0
comptime T_STR = 1
comptime T_INT = 2
comptime T_DOUBLE = 3
comptime T_BOOL = 4
comptime T_BYTES = 7


def attrs_schema() -> Schema:
    """U16 attributes schema (spec 5.4.2), without bytes/ser columns."""
    var s = Schema()
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(utf8_field("key", nullable=False))
    s.add_field(int_field("type", 8, False, nullable=False))
    s.add_field(utf8_field("str"))
    s.add_field(int_field("int", 64, True))
    s.add_field(float64_field("double"))
    s.add_field(bool_field("bool"))
    s.add_field(binary_field("bytes"))
    return s^


def logs_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 16, False))
    var res = List[Field]()
    res.append(int_field("id", 16, False))
    s.add_field(struct_field("resource", res^))
    var sc = List[Field]()
    sc.append(int_field("id", 16, False))
    sc.append(utf8_field("name"))
    sc.append(utf8_field("version"))
    s.add_field(struct_field("scope", sc^))
    s.add_field(timestamp_field("time_unix_nano"))
    s.add_field(timestamp_field("observed_time_unix_nano"))
    s.add_field(fixed_binary_field("trace_id", 16))
    s.add_field(fixed_binary_field("span_id", 8))
    s.add_field(int_field("severity_number", 32, True))
    s.add_field(utf8_field("severity_text"))
    var body = List[Field]()
    body.append(int_field("type", 8, False, nullable=False))
    body.append(utf8_field("str"))
    s.add_field(struct_field("body", body^))
    return s^


struct _Row(Copyable, Movable):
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
        else:
            self.kind = T_BOOL
            self.i = kv.value.i


def _same_value(a: _Row, b: _Row) -> Bool:
    """type, key and active value equal (the quasi-delta equality columns)."""
    if a.kind != b.kind or a.key != b.key:
        return False
    if a.kind == T_STR:
        return a.s == b.s
    if a.kind == T_DOUBLE:
        return a.d == b.d
    if a.kind == T_BYTES:
        return _bytes_cmp(a.b, b.b) == 0
    return a.i == b.i


def _bytes_cmp(a: List[UInt8], b: List[UInt8]) -> Int:
    var n = len(a) if len(a) < len(b) else len(b)
    for i in range(n):
        if a[i] != b[i]:
            return -1 if a[i] < b[i] else 1
    if len(a) == len(b):
        return 0
    return -1 if len(a) < len(b) else 1


def _less(a: _Row, b: _Row) -> Bool:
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
    elif a.kind == T_BYTES:
        var c = _bytes_cmp(a.b, b.b)
        if c != 0:
            return c < 0
    elif a.i != b.i:
        return a.i < b.i
    return a.parent < b.parent


def _sort_rows(mut rows: List[_Row]):
    """Stable insertion/merge hybrid: binary-insertion sort, fine for batches."""
    for i in range(1, len(rows)):
        var cur = rows[i].copy()
        var lo = 0
        var hi = i
        while lo < hi:
            var mid = (lo + hi) // 2
            if _less(cur, rows[mid]):
                hi = mid
            else:
                lo = mid + 1
        var j = i
        while j > lo:
            rows[j] = rows[j - 1].copy()
            j -= 1
        rows[lo] = cur^


struct _AttrRows(Movable):
    var rows: List[_Row]
    var n: Int

    def __init__(out self):
        self.rows = List[_Row]()
        self.n = 0

    def add(mut self, parent_id: Int, kv: KeyValue) raises:
        self.rows.append(_Row(parent_id, kv))
        self.n += 1

    def finish(mut self) raises -> RecordBatchBuilder:
        """Sort, then quasi-delta encode parent_id (spec 6.4.3)."""
        _sort_rows(self.rows)
        var parent = ArrayBuilder.fixed(2)
        var key = ArrayBuilder.varlen()
        var kind = ArrayBuilder.fixed(1)
        var vs = ArrayBuilder.varlen()
        var vi = ArrayBuilder.fixed(8)
        var vd = ArrayBuilder.fixed(8)
        var vb = ArrayBuilder.boolean()
        var vy = ArrayBuilder.varlen()
        for r in range(len(self.rows)):
            ref row = self.rows[r]
            if r > 0 and _same_value(row, self.rows[r - 1]):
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
        var rb = RecordBatchBuilder()
        rb.add_column(parent.finish())
        rb.add_column(key.finish())
        rb.add_column(kind.finish())
        rb.add_column(vs.finish())
        rb.add_column(vi.finish())
        rb.add_column(vd.finish())
        rb.add_column(vb.finish())
        rb.add_column(vy.finish())
        return rb^


struct _Table(Movable):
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


struct OtapLogsEncoder(Movable):
    var logs: _Table
    var log_attrs: _Table
    var res_attrs: _Table
    var scope_attrs: _Table
    var next_batch_id: Int64

    def __init__(out self):
        self.logs = _Table()
        self.log_attrs = _Table()
        self.res_attrs = _Table()
        self.scope_attrs = _Table()
        self.next_batch_id = 0

    def encode(
        mut self,
        resource: Resource,
        scope: Scope,
        records: List[LogRecord],
    ) raises -> BatchArrowRecords:
        """Encode records into one BatchArrowRecords (resource id 0, scope id 0)."""
        var n = len(records)
        var bar = BatchArrowRecords()
        bar.batch_id = self.next_batch_id
        self.next_batch_id += 1

        var id = ArrayBuilder.fixed(2)
        var res_id = ArrayBuilder.fixed(2)
        var sc_id = ArrayBuilder.fixed(2)
        var sc_name = ArrayBuilder.varlen()
        var sc_ver = ArrayBuilder.varlen()
        var ts = ArrayBuilder.fixed(8)
        var ots = ArrayBuilder.fixed(8)
        var tid = ArrayBuilder.fixed(16)
        var sid = ArrayBuilder.fixed(8)
        var sev = ArrayBuilder.fixed(4)
        var sevt = ArrayBuilder.varlen()
        var btype = ArrayBuilder.fixed(1)
        var bstr = ArrayBuilder.varlen()
        var la = _AttrRows()
        for i in range(n):
            var r = records[i].copy()
            id.append_int(0 if i == 0 else 1)  # delta of ids 0..n-1
            res_id.append_int(0)  # delta: resource id stays 0
            sc_id.append_int(0)
            sc_name.append_str(scope.name)
            sc_ver.append_str(scope.version)
            ts.append_int(Int(r.time_unix_nano))
            ots.append_int(Int(r.observed_time_unix_nano))
            if len(r.trace_id) == 16:
                tid.append_fixed(r.trace_id)
            else:
                tid.append_null()
            if len(r.span_id) == 8:
                sid.append_fixed(r.span_id)
            else:
                sid.append_null()
            sev.append_int(r.severity_number)
            if r.severity_text.byte_length() > 0:
                sevt.append_str(r.severity_text)
            else:
                sevt.append_null()
            btype.append_int(T_STR)
            bstr.append_str(r.body)
            for j in range(len(r.attributes)):
                la.add(i, r.attributes[j])

        var rb = RecordBatchBuilder()
        rb.add_column(id.finish())
        var rc = List[Column]()
        rc.append(res_id.finish())
        rb.add_column(struct_column(n, rc^))
        var scc = List[Column]()
        scc.append(sc_id.finish())
        scc.append(sc_name.finish())
        scc.append(sc_ver.finish())
        rb.add_column(struct_column(n, scc^))
        rb.add_column(ts.finish())
        rb.add_column(ots.finish())
        rb.add_column(tid.finish())
        rb.add_column(sid.finish())
        rb.add_column(sev.finish())
        rb.add_column(sevt.finish())
        var bc = List[Column]()
        bc.append(btype.finish())
        bc.append(bstr.finish())
        rb.add_column(struct_column(n, bc^))
        bar.arrow_payloads.append(
            ArrowPayload("logs-v1", PAYLOAD_LOGS, self.logs.encode(logs_schema(), rb))
        )

        if la.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "log-attrs-v1",
                    PAYLOAD_LOG_ATTRS,
                    self.log_attrs.encode(attrs_schema(), la.finish()),
                )
            )
        var ra = _AttrRows()
        for j in range(len(resource.attributes)):
            ra.add(0, resource.attributes[j])
        if ra.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "resource-attrs-v1",
                    PAYLOAD_RESOURCE_ATTRS,
                    self.res_attrs.encode(attrs_schema(), ra.finish()),
                )
            )
        return bar^
