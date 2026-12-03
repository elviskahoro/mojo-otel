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
from mojo_otel.otap.common import (
    attrs_schema,
    attrs_specs,
    dspec,
    DictSpec,
    AttrRows,
    Table,
    T_EMPTY,
    T_STR,
    T_INT,
    T_DOUBLE,
    T_BOOL,
    T_BYTES,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from mojo_otel.sdk.trace import SpanGroup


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


def spans_specs() -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("scope.name"))
    l.append(dspec("scope.version"))
    l.append(dspec("trace_id"))
    l.append(dspec("parent_span_id"))
    l.append(dspec("name"))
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


struct OtapTracesEncoder(Movable):
    var spans: Table
    var span_attrs: Table
    var events: Table
    var links: Table
    var event_attrs: Table
    var link_attrs: Table
    var res_attrs: Table
    var next_batch_id: Int64

    def __init__(out self):
        self.spans = Table()
        self.span_attrs = Table()
        self.events = Table()
        self.links = Table()
        self.event_attrs = Table()
        self.link_attrs = Table()
        self.res_attrs = Table()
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
        var sa = AttrRows(2)
        var ra = AttrRows(2)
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
            self.spans.payload(
                "spans-v1", PAYLOAD_SPANS, spans_schema(), rb, spans_specs()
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
                self.events.payload(
                    "span-events-v1",
                    PAYLOAD_SPAN_EVENTS,
                    events_schema(),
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
                self.links.payload(
                    "span-links-v1",
                    PAYLOAD_SPAN_LINKS,
                    links_schema(),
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
        return bar^
