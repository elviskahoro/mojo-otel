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
(schema message only with the first batch).

Groups (resource, scope) get distinct `resource.id` / `scope.id` values (delta
encoded: 0 on the first row, 1 on the first row of a later group, else 0);
resource attributes go to RESOURCE_ATTRS and scope attributes to SCOPE_ATTRS,
keyed by those ids.

Optional columns (`dropped_attributes_count`, `dropped_events_count`,
`dropped_links_count`, `flags`, `schema_url`, `resource.schema_url`,
`resource.dropped_attributes_count`, `scope.dropped_attributes_count`) appear
only once a span, resource or scope carries a non-zero / non-empty value, and
then stay (null when zero). Adding a column changes the schema, so the
payload's schema_id gets a suffix naming the column set and the table starts a
fresh IPC stream (`Table.payload`); the set only grows, so a schema_id is never
reused.
"""

from mojo_otel.arrow import *
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_SCOPE_ATTRS,
    PAYLOAD_SPANS,
    PAYLOAD_SPAN_ATTRS,
    PAYLOAD_SPAN_EVENTS,
    PAYLOAD_SPAN_LINKS,
    PAYLOAD_SPAN_EVENT_ATTRS,
    PAYLOAD_SPAN_LINK_ATTRS,
)
from mojo_otel.otap.common import (
    attrs_schema,
    attrs_specs,
    dspec,
    DictSpec,
    AttrRows,
    Table,
    base_id,
    T_EMPTY,
    T_STR,
    T_INT,
    T_DOUBLE,
    T_BOOL,
    T_BYTES,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope, id_is_set, norm_id
from mojo_otel.sdk.trace import SpanGroup


struct SpanCols(Copyable, Movable):
    """Which optional SPANS columns are present (sticky across batches)."""

    var dropped_attrs: Bool
    var dropped_events: Bool
    var dropped_links: Bool
    var flags: Bool
    var schema_url: Bool
    var res_schema_url: Bool
    var res_dropped: Bool
    var scope_dropped: Bool

    def __init__(out self):
        self.dropped_attrs = False
        self.dropped_events = False
        self.dropped_links = False
        self.flags = False
        self.schema_url = False
        self.res_schema_url = False
        self.res_dropped = False
        self.scope_dropped = False

    def suffix(self) -> String:
        """Schema id suffix naming the present columns ("" when none)."""
        var s = String()
        if self.dropped_attrs:
            s += "a"
        if self.dropped_events:
            s += "e"
        if self.dropped_links:
            s += "l"
        if self.flags:
            s += "f"
        if self.schema_url:
            s += "u"
        if self.res_schema_url:
            s += "r"
        if self.res_dropped:
            s += "d"
        if self.scope_dropped:
            s += "s"
        return s^

    def absorb(mut self, groups: List[SpanGroup]):
        """Turn on every column that has a non-zero value in `groups`."""
        for g in range(len(groups)):
            ref grp = groups[g]
            if len(grp.spans) == 0:
                continue
            if grp.resource.schema_url.byte_length() > 0:
                self.res_schema_url = True
            if grp.resource.dropped_attributes_count != 0:
                self.res_dropped = True
            if grp.scope.schema_url.byte_length() > 0:
                self.schema_url = True
            if grp.scope.dropped_attributes_count != 0:
                self.scope_dropped = True
            for s in range(len(grp.spans)):
                ref sp = grp.spans[s]
                if sp.dropped_attributes_count != 0:
                    self.dropped_attrs = True
                if sp.dropped_events_count != 0:
                    self.dropped_events = True
                if sp.dropped_links_count != 0:
                    self.dropped_links = True
                if sp.flags != 0:
                    self.flags = True


def spans_schema(o: SpanCols = SpanCols()) -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 16, False))
    var res = List[Field]()
    res.append(int_field("id", 16, False))
    if o.res_schema_url:
        res.append(utf8_field("schema_url"))
    if o.res_dropped:
        res.append(int_field("dropped_attributes_count", 32, False))
    s.add_field(struct_field("resource", res^))
    var sc = List[Field]()
    sc.append(int_field("id", 16, False))
    sc.append(utf8_field("name"))
    sc.append(utf8_field("version"))
    if o.scope_dropped:
        sc.append(int_field("dropped_attributes_count", 32, False))
    s.add_field(struct_field("scope", sc^))
    if o.schema_url:
        s.add_field(utf8_field("schema_url"))
    s.add_field(timestamp_field("start_time_unix_nano", nullable=False))
    s.add_field(duration_field("duration_time_unix_nano", nullable=False))
    s.add_field(fixed_binary_field("trace_id", 16, nullable=False))
    s.add_field(fixed_binary_field("span_id", 8, nullable=False))
    s.add_field(utf8_field("trace_state"))
    s.add_field(fixed_binary_field("parent_span_id", 8))
    s.add_field(utf8_field("name", nullable=False))
    s.add_field(int_field("kind", 32, True))
    if o.dropped_attrs:
        s.add_field(int_field("dropped_attributes_count", 32, False))
    if o.dropped_events:
        s.add_field(int_field("dropped_events_count", 32, False))
    if o.dropped_links:
        s.add_field(int_field("dropped_links_count", 32, False))
    if o.flags:
        s.add_field(int_field("flags", 32, False))
    var st = List[Field]()
    st.append(int_field("code", 32, True))
    st.append(utf8_field("status_message"))
    s.add_field(struct_field("status", st^))
    return s^


def split_span_groups(
    var groups: List[SpanGroup], max_spans: Int = 65535
) -> List[List[SpanGroup]]:
    """Split `groups` into batches of at most `max_spans` spans each (the
    OTAP u16 span id limit), keeping span order and every group's
    resource/scope. A group's spans may continue in the next batch."""
    var out = List[List[SpanGroup]]()
    var cur = List[SpanGroup]()
    var n = 0
    for g in range(len(groups)):
        var part = SpanGroup(groups[g].resource, groups[g].scope)
        for s in range(len(groups[g].spans)):
            if n == max_spans:
                cur.append(part^)
                out.append(cur^)
                cur = List[SpanGroup]()
                part = SpanGroup(groups[g].resource, groups[g].scope)
                n = 0
            part.spans.append(groups[g].spans[s].copy())
            n += 1
        cur.append(part^)
    if n > 0:
        out.append(cur^)
    return out^


def events_schema(dropped: Bool = False) -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(timestamp_field("time_unix_nano"))
    s.add_field(utf8_field("name", nullable=False))
    if dropped:
        s.add_field(int_field("dropped_attributes_count", 32, False))
    return s^


def links_schema(dropped: Bool = False, flags: Bool = False) -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(fixed_binary_field("trace_id", 16, nullable=False))
    s.add_field(fixed_binary_field("span_id", 8, nullable=False))
    s.add_field(utf8_field("trace_state"))
    if dropped:
        s.add_field(int_field("dropped_attributes_count", 32, False))
    if flags:
        s.add_field(int_field("flags", 32, False))
    return s^


def spans_specs(dict_parent_span_id: Bool = True) -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("scope.name"))
    l.append(dspec("scope.version"))
    l.append(dspec("trace_id"))
    if dict_parent_span_id:
        l.append(dspec("parent_span_id"))
    l.append(dspec("name"))
    l.append(dspec("status.code"))
    l.append(dspec("status.status_message"))
    return l^


def events_specs() -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("name"))
    return l^


def links_specs() -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("trace_id"))
    return l^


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


def _opt_str(mut b: ArrayBuilder, v: String):
    if v.byte_length() > 0:
        b.append_str(v)
    else:
        b.append_null()


def _opt_id(mut b: ArrayBuilder, v: List[UInt8]) raises:
    """An id column cell: null for an absent (empty or all-zero) id."""
    if id_is_set(v):
        b.append_fixed(v)
    else:
        b.append_null()


def _req_id(mut b: ArrayBuilder, v: List[UInt8], width: Int) raises:
    """A required id column cell (span / link `trace_id` and `span_id`): the Go
    receiver rejects a null or short id ("invalid trace id length"), so an
    absent id is sent as `width` zero bytes, exactly what the Go exporter sends;
    decoders read all-zero as absent (`norm_id`)."""
    if id_is_set(v):
        b.append_fixed(v)
    else:
        b.append_fixed(List[UInt8](length=width, fill=0))


def _opt_u32(mut b: ArrayBuilder, v: Int):
    if v != 0:
        b.append_int(v)
    else:
        b.append_null()


struct OtapTracesEncoder(Movable):
    var spans: Table
    var span_attrs: Table
    var events: Table
    var links: Table
    var event_attrs: Table
    var link_attrs: Table
    var res_attrs: Table
    var scope_attrs: Table
    var cols: SpanCols
    # Optional EVENTS / LINKS columns, sticky like `cols`.
    var ev_dropped: Bool
    var lk_dropped: Bool
    var lk_flags: Bool
    var next_batch_id: Int64
    # The spec allows a dictionary on `parent_span_id`, but the Rust
    # otap-dataflow receiver rejects it (InvalidSchemaForPayload); set False
    # to send it plain.
    var dict_parent_span_id: Bool

    def __init__(out self):
        self.dict_parent_span_id = True
        self.spans = Table()
        self.span_attrs = Table()
        self.events = Table()
        self.links = Table()
        self.event_attrs = Table()
        self.link_attrs = Table()
        self.res_attrs = Table()
        self.scope_attrs = Table()
        self.cols = SpanCols()
        self.ev_dropped = False
        self.lk_dropped = False
        self.lk_flags = False
        self.next_batch_id = 0

    def set_dictionaries(mut self, on: Bool):
        """Disable dictionary encoding (plain columns), e.g. as a size baseline."""
        self.spans.dictionaries = on
        self.span_attrs.dictionaries = on
        self.events.dictionaries = on
        self.links.dictionaries = on
        self.event_attrs.dictionaries = on
        self.link_attrs.dictionaries = on
        self.res_attrs.dictionaries = on
        self.scope_attrs.dictionaries = on

    def encode_all(mut self, groups: List[SpanGroup]) raises -> List[BatchArrowRecords]:
        """Like `encode`, but splits into several batches of at most 65535
        spans (the u16 span id limit) when `groups` holds more."""
        var out = List[BatchArrowRecords]()
        var parts = split_span_groups(groups.copy())
        for i in range(len(parts)):
            out.append(self.encode(parts[i]))
        return out^

    def encode(mut self, groups: List[SpanGroup]) raises -> BatchArrowRecords:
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

        self.cols.absorb(groups)
        for g in range(len(groups)):
            for s in range(len(groups[g].spans)):
                ref sp = groups[g].spans[s]
                for e in range(len(sp.events)):
                    if sp.events[e].dropped_attributes_count != 0:
                        self.ev_dropped = True
                for l in range(len(sp.links)):
                    if sp.links[l].dropped_attributes_count != 0:
                        self.lk_dropped = True
                    if sp.links[l].flags != 0:
                        self.lk_flags = True
        var id = ArrayBuilder.fixed(2)
        var res_id = ArrayBuilder.fixed(2)
        var res_url = ArrayBuilder.varlen()
        var res_drop = ArrayBuilder.fixed(4)
        var sc_drop = ArrayBuilder.fixed(4)
        var sc_url = ArrayBuilder.varlen()
        var d_attrs = ArrayBuilder.fixed(4)
        var d_events = ArrayBuilder.fixed(4)
        var d_links = ArrayBuilder.fixed(4)
        var sflags = ArrayBuilder.fixed(4)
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
        var sa = AttrRows(2)
        var ra = AttrRows(2)
        var sca = AttrRows(2)
        var ea = AttrRows(4)
        var la = AttrRows(4)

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
            for j in range(len(grp.scope.attributes)):
                sca.add(res_n, grp.scope.attributes[j])
            for s in range(len(grp.spans)):
                ref sp = grp.spans[s]
                id.append_int(0 if row == 0 else 1)
                # resource.id and scope.id: one per group, delta encoded.
                res_id.append_int(0 if (row == 0 or s > 0) else 1)
                sc_id.append_int(0 if (row == 0 or s > 0) else 1)
                sc_name.append_str(grp.scope.name)
                sc_ver.append_str(grp.scope.version)
                _opt_str(res_url, grp.resource.schema_url)
                _opt_u32(res_drop, grp.resource.dropped_attributes_count)
                _opt_u32(sc_drop, grp.scope.dropped_attributes_count)
                _opt_str(sc_url, grp.scope.schema_url)
                _opt_u32(d_attrs, sp.dropped_attributes_count)
                _opt_u32(d_events, sp.dropped_events_count)
                _opt_u32(d_links, sp.dropped_links_count)
                _opt_u32(sflags, Int(sp.flags))
                start.append_int(Int(sp.start_time_unix_nano))
                # Duration is a signed Int64: end before start is a negative
                # duration and decodes back to the same end (wrapping sum).
                dur.append_int(
                    Int(sp.end_time_unix_nano) - Int(sp.start_time_unix_nano)
                )
                _req_id(tid, sp.trace_id, 16)
                _req_id(sid, sp.span_id, 8)
                if sp.trace_state.byte_length() > 0:
                    tstate.append_str(sp.trace_state)
                else:
                    tstate.append_null()
                _opt_id(psid, sp.parent_span_id)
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
                    lk_key.append(_hex(norm_id(sp.links[l].trace_id)))  # zero == absent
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
        if self.cols.res_schema_url:
            rc.append(res_url.finish())
        if self.cols.res_dropped:
            rc.append(res_drop.finish())
        rb.add_column(struct_column(total, rc^))
        var scc = List[Column]()
        scc.append(sc_id.finish())
        scc.append(sc_name.finish())
        scc.append(sc_ver.finish())
        if self.cols.scope_dropped:
            scc.append(sc_drop.finish())
        rb.add_column(struct_column(total, scc^))
        if self.cols.schema_url:
            rb.add_column(sc_url.finish())
        rb.add_column(start.finish())
        rb.add_column(dur.finish())
        rb.add_column(tid.finish())
        rb.add_column(sid.finish())
        rb.add_column(tstate.finish())
        rb.add_column(psid.finish())
        rb.add_column(name.finish())
        rb.add_column(kind.finish())
        if self.cols.dropped_attrs:
            rb.add_column(d_attrs.finish())
        if self.cols.dropped_events:
            rb.add_column(d_events.finish())
        if self.cols.dropped_links:
            rb.add_column(d_links.finish())
        if self.cols.flags:
            rb.add_column(sflags.finish())
        var stc = List[Column]()
        stc.append(st_code.finish())
        stc.append(st_msg.finish())
        rb.add_column(struct_column(total, stc^))
        bar.arrow_payloads.append(
            self.spans.payload(
                self._spans_base(),
                PAYLOAD_SPANS,
                spans_schema(self.cols),
                rb,
                spans_specs(self.dict_parent_span_id),
            )
        )
        if sa.n > 0:
            bar.arrow_payloads.append(
                self.span_attrs.payload(
                    "span-attrs-v1",
                    PAYLOAD_SPAN_ATTRS,
                    attrs_schema(16),
                    sa.finish(),
                    attrs_specs(),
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
            var edrop = ArrayBuilder.fixed(4)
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
                _opt_u32(edrop, ev.dropped_attributes_count)
                for j in range(len(ev.attributes)):
                    ea.add(k, ev.attributes[j])
            var erb = RecordBatchBuilder()
            erb.add_column(eid.finish())
            erb.add_column(epar.finish())
            erb.add_column(etime.finish())
            erb.add_column(ename.finish())
            if self.ev_dropped:
                erb.add_column(edrop.finish())
            bar.arrow_payloads.append(
                self.events.payload(
                    base_id("span-events-v1", "d" if self.ev_dropped else ""),
                    PAYLOAD_SPAN_EVENTS,
                    events_schema(self.ev_dropped),
                    erb,
                    events_specs(),
                )
            )
            if ea.n > 0:
                bar.arrow_payloads.append(
                    self.event_attrs.payload(
                        "span-event-attrs-v1",
                        PAYLOAD_SPAN_EVENT_ATTRS,
                        attrs_schema(32),
                        ea.finish(),
                        attrs_specs(),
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
            var ldrop = ArrayBuilder.fixed(4)
            var lflags = ArrayBuilder.fixed(4)
            for k in range(nlk):
                var i = order[k]
                ref lk = groups[lk_g[i]].spans[lk_s[i]].links[lk_x[i]]
                lid.append_int(0 if k == 0 else 1)
                if k > 0 and lk_key[i] == lk_key[order[k - 1]]:
                    lpar.append_int(lk_parent[i] - lk_parent[order[k - 1]])
                else:
                    lpar.append_int(lk_parent[i])
                _req_id(ltid, lk.trace_id, 16)
                _req_id(lsid, lk.span_id, 8)
                if lk.trace_state.byte_length() > 0:
                    lts.append_str(lk.trace_state)
                else:
                    lts.append_null()
                _opt_u32(ldrop, lk.dropped_attributes_count)
                _opt_u32(lflags, Int(lk.flags))
                for j in range(len(lk.attributes)):
                    la.add(k, lk.attributes[j])
            var lrb = RecordBatchBuilder()
            lrb.add_column(lid.finish())
            lrb.add_column(lpar.finish())
            lrb.add_column(ltid.finish())
            lrb.add_column(lsid.finish())
            lrb.add_column(lts.finish())
            if self.lk_dropped:
                lrb.add_column(ldrop.finish())
            if self.lk_flags:
                lrb.add_column(lflags.finish())
            var lsfx = String("d") if self.lk_dropped else String("")
            if self.lk_flags:
                lsfx += "f"
            bar.arrow_payloads.append(
                self.links.payload(
                    base_id("span-links-v1", lsfx),
                    PAYLOAD_SPAN_LINKS,
                    links_schema(self.lk_dropped, self.lk_flags),
                    lrb,
                    links_specs(),
                )
            )
            if la.n > 0:
                bar.arrow_payloads.append(
                    self.link_attrs.payload(
                        "span-link-attrs-v1",
                        PAYLOAD_SPAN_LINK_ATTRS,
                        attrs_schema(32),
                        la.finish(),
                        attrs_specs(),
                    )
                )

        if ra.n > 0:
            bar.arrow_payloads.append(
                self.res_attrs.payload(
                    "resource-attrs-v1",
                    PAYLOAD_RESOURCE_ATTRS,
                    attrs_schema(16),
                    ra.finish(),
                    attrs_specs(),
                )
            )
        if sca.n > 0:
            bar.arrow_payloads.append(
                self.scope_attrs.payload(
                    "scope-attrs-v1",
                    PAYLOAD_SCOPE_ATTRS,
                    attrs_schema(16),
                    sca.finish(),
                    attrs_specs(),
                )
            )
        return bar^

    def _spans_base(self) -> String:
        var sfx = self.cols.suffix()
        if sfx.byte_length() == 0:
            return "spans-v1"
        return "spans-v1+" + sfx
