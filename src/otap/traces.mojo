"""OTAP traces encoder (OTAP-TRACE-*): SDK spans to Arrow IPC payloads.

Produces SPANS, SPAN_ATTRS, SPAN_EVENTS, SPAN_LINKS, SPAN_EVENT_ATTRS,
SPAN_LINK_ATTRS and RESOURCE_ATTRS (otel-arrow docs/otap-spec.md 5.2, 5.4).
Default transport encodings (spec 6.4, no metadata):
- `id`, `resource.id`, `scope.id`: delta.
- attribute `parent_id`: quasi-delta over (type, key, value); rows sorted by
  type, key, value, parent_id. SPAN_ATTRS/RESOURCE_ATTRS are U16, the event
  and link attribute tables are U32.
- SPAN_EVENTS `parent_id`: quasi-delta over `name`; rows sorted by name,
  parent_id. SPAN_LINKS: over `trace_id`, sorted by trace_id, parent_id.
  Event/link ids are assigned after sorting (so the delta of `id` is 0,1,1..).
  Consequence (inherent to OTAP): events of one span come back sorted by
  name, links by trace id, not in the order they were added.

Each payload type has its own schema_id and its own persistent IPC stream
(schema message only with the first batch). Optional columns that carry no
information here (dropped_*_count, flags, schema_url) are not emitted, so the
schemas never change during a stream.
"""

from mojo_otel.arrow import *
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_SPANS,
    PAYLOAD_SPAN_ATTRS,
    PAYLOAD_SPAN_EVENTS,
    PAYLOAD_SPAN_LINKS,
    PAYLOAD_SPAN_EVENT_ATTRS,
    PAYLOAD_SPAN_LINK_ATTRS,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from mojo_otel.sdk.trace import SpanGroup

# AnyValue discriminants (docs/decisions.md).
comptime T_STR = 1
comptime T_INT = 2
comptime T_DOUBLE = 3
comptime T_BOOL = 4


def attrs_schema(parent_bits: Int) -> Schema:
    """Attributes schema (spec 5.4): 16 = U16 table, 32 = U32 table."""
    var s = Schema()
    s.add_field(int_field("parent_id", parent_bits, False, nullable=False))
    s.add_field(utf8_field("key", nullable=False))
    s.add_field(int_field("type", 8, False, nullable=False))
    s.add_field(utf8_field("str"))
    s.add_field(int_field("int", 64, True))
    s.add_field(float64_field("double"))
    s.add_field(bool_field("bool"))
    return s^


def spans_schema() -> Schema:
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
    s.add_field(timestamp_field("start_time_unix_nano", nullable=False))
    s.add_field(duration_field("duration_time_unix_nano", nullable=False))
    s.add_field(fixed_binary_field("trace_id", 16, nullable=False))
    s.add_field(fixed_binary_field("span_id", 8, nullable=False))
    s.add_field(utf8_field("trace_state"))
    s.add_field(fixed_binary_field("parent_span_id", 8))
    s.add_field(utf8_field("name", nullable=False))
    s.add_field(int_field("kind", 32, True))
    var st = List[Field]()
    st.append(int_field("code", 32, True))
    st.append(utf8_field("status_message"))
    s.add_field(struct_field("status", st^))
    return s^


def events_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(timestamp_field("time_unix_nano"))
    s.add_field(utf8_field("name", nullable=False))
    return s^


def links_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(fixed_binary_field("trace_id", 16, nullable=False))
    s.add_field(fixed_binary_field("span_id", 8, nullable=False))
    s.add_field(utf8_field("trace_state"))
    return s^


struct _Row(Copyable, Movable):
    var parent: Int
    var kind: Int
    var key: String
    var s: String
    var i: Int
    var d: Float64

    def __init__(out self, parent: Int, kv: KeyValue):
        self.parent = parent
        self.key = kv.key
        self.s = ""
        self.i = 0
        self.d = 0.0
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
    return a.i == b.i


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
    elif a.i != b.i:
        return a.i < b.i
    return a.parent < b.parent


def _sort_rows(mut rows: List[_Row]):
    """Stable binary-insertion sort."""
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


def _sort_order(keys: List[String], parents: List[Int]) -> List[Int]:
    """Indices ordered by (key, parent, original index)."""
    var order = List[Int]()
    for i in range(len(keys)):
        var lo = 0
        var hi = len(order)
        while lo < hi:
            var mid = (lo + hi) // 2
            var m = order[mid]
            var before: Bool
            if keys[i] != keys[m]:
                before = keys[i] < keys[m]
            else:
                before = parents[i] < parents[m]
            if before:
                hi = mid
            else:
                lo = mid + 1
        order.insert(lo, i)
    return order^


def _hex(b: List[UInt8]) -> String:
    var out = String()
    for i in range(len(b)):
        var hi = Int(b[i]) >> 4
        var lo = Int(b[i]) & 15
        out += chr(48 + hi if hi < 10 else 87 + hi)
        out += chr(48 + lo if lo < 10 else 87 + lo)
    return out^


struct _AttrRows(Movable):
    var rows: List[_Row]
    var n: Int
    var parent_width: Int  # bytes: 2 (U16) or 4 (U32)

    def __init__(out self, parent_width: Int):
        self.rows = List[_Row]()
        self.n = 0
        self.parent_width = parent_width

    def add(mut self, parent_id: Int, kv: KeyValue) raises:
        self.rows.append(_Row(parent_id, kv))
        self.n += 1

    def finish(mut self) raises -> RecordBatchBuilder:
        """Sort, then quasi-delta encode parent_id (spec 6.4.3)."""
        _sort_rows(self.rows)
        var parent = ArrayBuilder.fixed(self.parent_width)
        var key = ArrayBuilder.varlen()
        var kind = ArrayBuilder.fixed(1)
        var vs = ArrayBuilder.varlen()
        var vi = ArrayBuilder.fixed(8)
        var vd = ArrayBuilder.fixed(8)
        var vb = ArrayBuilder.boolean()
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
        var rb = RecordBatchBuilder()
        rb.add_column(parent.finish())
        rb.add_column(key.finish())
        rb.add_column(kind.finish())
        rb.add_column(vs.finish())
        rb.add_column(vi.finish())
        rb.add_column(vd.finish())
        rb.add_column(vb.finish())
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


struct OtapTracesEncoder(Movable):
    var spans: _Table
    var span_attrs: _Table
    var events: _Table
    var links: _Table
    var event_attrs: _Table
    var link_attrs: _Table
    var res_attrs: _Table
    var next_batch_id: Int64

    def __init__(out self):
        self.spans = _Table()
        self.span_attrs = _Table()
        self.events = _Table()
        self.links = _Table()
        self.event_attrs = _Table()
        self.link_attrs = _Table()
        self.res_attrs = _Table()
        self.next_batch_id = 0

    def encode(
        mut self, groups: List[SpanGroup]
    ) raises -> BatchArrowRecords:
        """Encode all spans of `groups` into one BatchArrowRecords. Each
        non-empty group becomes one resource id and one scope id."""
        var bar = BatchArrowRecords()
        bar.batch_id = self.next_batch_id
        self.next_batch_id += 1

        var total = 0
        for g in range(len(groups)):
            total += len(groups[g].spans)
        if total == 0:
            raise Error("OtapTracesEncoder: no spans")
        if total > 65535:
            raise Error("OtapTracesEncoder: more than 65535 spans in one batch")

        var id = ArrayBuilder.fixed(2)
        var res_id = ArrayBuilder.fixed(2)
        var sc_id = ArrayBuilder.fixed(2)
        var sc_name = ArrayBuilder.varlen()
        var sc_ver = ArrayBuilder.varlen()
        var start = ArrayBuilder.fixed(8)
        var dur = ArrayBuilder.fixed(8)
        var tid = ArrayBuilder.fixed(16)
        var sid = ArrayBuilder.fixed(8)
        var tstate = ArrayBuilder.varlen()
        var psid = ArrayBuilder.fixed(8)
        var name = ArrayBuilder.varlen()
        var kind = ArrayBuilder.fixed(4)
        var st_code = ArrayBuilder.fixed(4)
        var st_msg = ArrayBuilder.varlen()
        var sa = _AttrRows(2)
        var ra = _AttrRows(2)
        var ea = _AttrRows(4)
        var la = _AttrRows(4)

        # Event/link rows collected in span order, then sorted.
        var ev_key = List[String]()
        var ev_parent = List[Int]()
        var ev_g = List[Int]()
        var ev_s = List[Int]()
        var ev_x = List[Int]()
        var lk_key = List[String]()
        var lk_parent = List[Int]()
        var lk_g = List[Int]()
        var lk_s = List[Int]()
        var lk_x = List[Int]()

        var row = 0
        var res_n = 0
        for g in range(len(groups)):
            ref grp = groups[g]
            if len(grp.spans) == 0:
                continue
            for j in range(len(grp.resource.attributes)):
                ra.add(res_n, grp.resource.attributes[j])
            for s in range(len(grp.spans)):
                ref sp = grp.spans[s]
                id.append_int(0 if row == 0 else 1)
                # resource.id and scope.id: one per group, delta encoded.
                res_id.append_int(0 if (row == 0 or s > 0) else 1)
                sc_id.append_int(0 if (row == 0 or s > 0) else 1)
                sc_name.append_str(grp.scope.name)
                sc_ver.append_str(grp.scope.version)
                start.append_int(Int(sp.start_time_unix_nano))
                var d = 0
                if sp.end_time_unix_nano > sp.start_time_unix_nano:
                    d = Int(sp.end_time_unix_nano - sp.start_time_unix_nano)
                dur.append_int(d)
                tid.append_fixed(sp.trace_id)
                sid.append_fixed(sp.span_id)
                if sp.trace_state.byte_length() > 0:
                    tstate.append_str(sp.trace_state)
                else:
                    tstate.append_null()
                if len(sp.parent_span_id) == 8:
                    psid.append_fixed(sp.parent_span_id)
                else:
                    psid.append_null()
                name.append_str(sp.name)
                kind.append_int(sp.kind)
                st_code.append_int(sp.status.code)
                if sp.status.message.byte_length() > 0:
                    st_msg.append_str(sp.status.message)
                else:
                    st_msg.append_null()
                for j in range(len(sp.attributes)):
                    sa.add(row, sp.attributes[j])
                for e in range(len(sp.events)):
                    ev_key.append(sp.events[e].name)
                    ev_parent.append(row)
                    ev_g.append(g)
                    ev_s.append(s)
                    ev_x.append(e)
                for l in range(len(sp.links)):
                    lk_key.append(_hex(sp.links[l].trace_id))
                    lk_parent.append(row)
                    lk_g.append(g)
                    lk_s.append(s)
                    lk_x.append(l)
                row += 1
            res_n += 1

        var rb = RecordBatchBuilder()
        rb.add_column(id.finish())
        var rc = List[Column]()
        rc.append(res_id.finish())
        rb.add_column(struct_column(total, rc^))
        var scc = List[Column]()
        scc.append(sc_id.finish())
        scc.append(sc_name.finish())
        scc.append(sc_ver.finish())
        rb.add_column(struct_column(total, scc^))
        rb.add_column(start.finish())
        rb.add_column(dur.finish())
        rb.add_column(tid.finish())
        rb.add_column(sid.finish())
        rb.add_column(tstate.finish())
        rb.add_column(psid.finish())
        rb.add_column(name.finish())
        rb.add_column(kind.finish())
        var stc = List[Column]()
        stc.append(st_code.finish())
        stc.append(st_msg.finish())
        rb.add_column(struct_column(total, stc^))
        bar.arrow_payloads.append(
            ArrowPayload(
                "spans-v1", PAYLOAD_SPANS, self.spans.encode(spans_schema(), rb)
            )
        )
        if sa.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "span-attrs-v1",
                    PAYLOAD_SPAN_ATTRS,
                    self.span_attrs.encode(attrs_schema(16), sa.finish()),
                )
            )

        # SPAN_EVENTS: sorted by (name, parent_id); ids assigned after sort.
        var nev = len(ev_key)
        if nev > 0:
            var order = _sort_order(ev_key, ev_parent)
            var eid = ArrayBuilder.fixed(4)
            var epar = ArrayBuilder.fixed(2)
            var etime = ArrayBuilder.fixed(8)
            var ename = ArrayBuilder.varlen()
            for k in range(nev):
                var i = order[k]
                ref ev = groups[ev_g[i]].spans[ev_s[i]].events[ev_x[i]]
                eid.append_int(0 if k == 0 else 1)
                if k > 0 and ev_key[i] == ev_key[order[k - 1]]:
                    epar.append_int(ev_parent[i] - ev_parent[order[k - 1]])
                else:
                    epar.append_int(ev_parent[i])
                etime.append_int(Int(ev.time_unix_nano))
                ename.append_str(ev.name)
                for j in range(len(ev.attributes)):
                    ea.add(k, ev.attributes[j])
            var erb = RecordBatchBuilder()
            erb.add_column(eid.finish())
            erb.add_column(epar.finish())
            erb.add_column(etime.finish())
            erb.add_column(ename.finish())
            bar.arrow_payloads.append(
                ArrowPayload(
                    "span-events-v1",
                    PAYLOAD_SPAN_EVENTS,
                    self.events.encode(events_schema(), erb),
                )
            )
            if ea.n > 0:
                bar.arrow_payloads.append(
                    ArrowPayload(
                        "span-event-attrs-v1",
                        PAYLOAD_SPAN_EVENT_ATTRS,
                        self.event_attrs.encode(attrs_schema(32), ea.finish()),
                    )
                )

        # SPAN_LINKS: sorted by (trace_id, parent_id).
        var nlk = len(lk_key)
        if nlk > 0:
            var order = _sort_order(lk_key, lk_parent)
            var lid = ArrayBuilder.fixed(4)
            var lpar = ArrayBuilder.fixed(2)
            var ltid = ArrayBuilder.fixed(16)
            var lsid = ArrayBuilder.fixed(8)
            var lts = ArrayBuilder.varlen()
            for k in range(nlk):
                var i = order[k]
                ref lk = groups[lk_g[i]].spans[lk_s[i]].links[lk_x[i]]
                lid.append_int(0 if k == 0 else 1)
                if k > 0 and lk_key[i] == lk_key[order[k - 1]]:
                    lpar.append_int(lk_parent[i] - lk_parent[order[k - 1]])
                else:
                    lpar.append_int(lk_parent[i])
                ltid.append_fixed(lk.trace_id)
                lsid.append_fixed(lk.span_id)
                if lk.trace_state.byte_length() > 0:
                    lts.append_str(lk.trace_state)
                else:
                    lts.append_null()
                for j in range(len(lk.attributes)):
                    la.add(k, lk.attributes[j])
            var lrb = RecordBatchBuilder()
            lrb.add_column(lid.finish())
            lrb.add_column(lpar.finish())
            lrb.add_column(ltid.finish())
            lrb.add_column(lsid.finish())
            lrb.add_column(lts.finish())
            bar.arrow_payloads.append(
                ArrowPayload(
                    "span-links-v1",
                    PAYLOAD_SPAN_LINKS,
                    self.links.encode(links_schema(), lrb),
                )
            )
            if la.n > 0:
                bar.arrow_payloads.append(
                    ArrowPayload(
                        "span-link-attrs-v1",
                        PAYLOAD_SPAN_LINK_ATTRS,
                        self.link_attrs.encode(attrs_schema(32), la.finish()),
                    )
                )

        if ra.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "resource-attrs-v1",
                    PAYLOAD_RESOURCE_ATTRS,
                    self.res_attrs.encode(attrs_schema(16), ra.finish()),
                )
            )
        return bar^
