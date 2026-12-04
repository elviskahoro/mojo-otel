"""OTAP traces decoder (OTAP-DEC-*): SPANS, SPAN_ATTRS, SPAN_EVENTS,
SPAN_EVENT_ATTRS, SPAN_LINKS, SPAN_LINK_ATTRS, RESOURCE_ATTRS and SCOPE_ATTRS
to `SpanGroup`s (inverse of `otap/traces.mojo`).

Events are ordered as in the table (sorted by name, then span), links likewise
(by trace id): OTAP does not keep the order they were added in. The span end
time is `start + duration`.
"""

from std.collections import Dict

from mojo_otel.arrow.reader import RecordBatch
from mojo_otel.otap.decode.common import (
    AttrStore,
    RootIds,
    W_DUR,
    W_FIXED,
    W_INT,
    W_STR,
    W_STRUCT,
    W_TS,
    attrs_from,
    delta_ids,
    fixed_bytes,
    sub,
    take_attrs,
    top,
    u32,
)
from mojo_otel.otap.decode.state import OtapDecodeState, Payloads, read_payloads
from mojo_otel.proto.arrow import (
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
from mojo_otel.sdk.trace import (
    Span,
    SpanEvent,
    SpanGroup,
    SpanLink,
    Status,
)
from mojo_otel.sdk.types import KeyValue


def _attrs_of(p: Payloads, ptype: Int) raises -> AttrStore:
    var i = p.find(ptype)
    if i < 0:
        return AttrStore()
    return attrs_from(p.batches[i])


def _same_bytes(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def decode_events(
    batch: RecordBatch, attrs: AttrStore
) raises -> Dict[Int, List[SpanEvent]]:
    """Span events by span id. `parent_id` is quasi-delta encoded on `name`."""
    var out = Dict[Int, List[SpanEvent]]()
    var n = batch.num_rows
    var id = top(batch, "id", W_INT)
    var ids = delta_ids(id, n)
    var parent = top(batch, "parent_id", W_INT, True)
    var time = top(batch, "time_unix_nano", W_TS)
    var name = top(batch, "name", W_STR, True)
    var dropped = top(batch, "dropped_attributes_count", W_INT)
    var plain = parent.is_plain()
    var m = parent.mask()
    var prev_name = String("")
    var prev_pid = 0
    for r in range(n):
        var nm = name.string(r)
        var d = parent.int(r)
        var pid = d
        if not plain and nm == prev_name:
            pid = (prev_pid + d) & m
        prev_name = nm
        prev_pid = pid
        var ev = SpanEvent(nm, UInt64(time.ts(r)))
        ev.dropped_attributes_count = dropped.int(r)
        ev.attributes = take_attrs(attrs, ids[r])
        if pid not in out:
            out[pid] = List[SpanEvent]()
        out[pid].append(ev^)
    return out^


def decode_links(
    batch: RecordBatch, attrs: AttrStore
) raises -> Dict[Int, List[SpanLink]]:
    """Span links by span id. `parent_id` is quasi-delta encoded on `trace_id`."""
    var out = Dict[Int, List[SpanLink]]()
    var n = batch.num_rows
    var id = top(batch, "id", W_INT)
    var ids = delta_ids(id, n)
    var parent = top(batch, "parent_id", W_INT, True)
    var tid = top(batch, "trace_id", W_FIXED)
    var sid = top(batch, "span_id", W_FIXED)
    var tstate = top(batch, "trace_state", W_STR)
    var dropped = top(batch, "dropped_attributes_count", W_INT)
    var lflags = top(batch, "flags", W_INT)
    var plain = parent.is_plain()
    var m = parent.mask()
    var prev_tid = List[UInt8]()
    var have_prev = False
    var prev_pid = 0
    for r in range(n):
        var t = fixed_bytes(tid, r, 16, "link trace_id")
        var d = parent.int(r)
        var pid = d
        if not plain and have_prev and _same_bytes(t, prev_tid):
            pid = (prev_pid + d) & m
        have_prev = True
        prev_tid = t.copy()
        prev_pid = pid
        var lk = SpanLink(t^, fixed_bytes(sid, r, 8, "link span_id"))
        lk.trace_state = tstate.string(r)
        lk.dropped_attributes_count = dropped.int(r)
        lk.flags = u32(lflags.int(r))
        lk.attributes = take_attrs(attrs, ids[r])
        if pid not in out:
            out[pid] = List[SpanLink]()
        out[pid].append(lk^)
    return out^


def decode_spans_batch(
    batch: RecordBatch,
    var res_attrs: AttrStore,
    var scope_attrs: AttrStore,
    span_attrs: AttrStore,
    events: Dict[Int, List[SpanEvent]],
    links: Dict[Int, List[SpanLink]],
) raises -> List[SpanGroup]:
    var n = batch.num_rows
    var out = List[SpanGroup]()
    var ids = RootIds(batch, res_attrs^, scope_attrs^)
    var id = top(batch, "id", W_INT)
    var abs_ids = delta_ids(id, n)
    var start = top(batch, "start_time_unix_nano", W_TS)
    var dur = top(batch, "duration_time_unix_nano", W_DUR)
    var tid = top(batch, "trace_id", W_FIXED)
    var sid = top(batch, "span_id", W_FIXED)
    var tstate = top(batch, "trace_state", W_STR)
    var psid = top(batch, "parent_span_id", W_FIXED)
    var name = top(batch, "name", W_STR, True)
    var kind = top(batch, "kind", W_INT)
    var d_attrs = top(batch, "dropped_attributes_count", W_INT)
    var d_events = top(batch, "dropped_events_count", W_INT)
    var d_links = top(batch, "dropped_links_count", W_INT)
    var flags = top(batch, "flags", W_INT)
    var status = top(batch, "status", W_STRUCT)
    var st_code = sub(status, "code", W_INT)
    var st_msg = sub(status, "status_message", W_STR)
    for r in range(n):
        if ids.new_group(r):
            out.append(SpanGroup(ids.resource(r), ids.scope(r)))
        var t = fixed_bytes(tid, r, 16, "trace_id")
        var s = fixed_bytes(sid, r, 8, "span_id")
        var sp = Span(name.string(r), t^, s^, kind.int(r))
        sp.parent_span_id = fixed_bytes(psid, r, 8, "parent_span_id")
        sp.trace_state = tstate.string(r)
        sp.start_time_unix_nano = UInt64(start.ts(r))
        sp.end_time_unix_nano = UInt64(start.ts(r) + dur.ts(r))
        sp.dropped_attributes_count = d_attrs.int(r)
        sp.dropped_events_count = d_events.int(r)
        sp.dropped_links_count = d_links.int(r)
        sp.flags = u32(flags.int(r))
        sp.status = Status(st_code.int(r), st_msg.string(r))
        var key = abs_ids[r]
        sp.attributes = take_attrs(span_attrs, key)
        if key >= 0 and key in events:
            sp.events = events[key].copy()
        if key >= 0 and key in links:
            sp.links = links[key].copy()
        out[len(out) - 1].spans.append(sp^)
    return out^


def decode_traces(
    bar: BatchArrowRecords, mut state: OtapDecodeState
) raises -> List[SpanGroup]:
    """Decode the payloads of one traces BatchArrowRecords into groups of
    spans (one group per resource / scope run). Raises on malformed data."""
    var allowed = List[Int]()
    allowed.append(PAYLOAD_SPANS)
    allowed.append(PAYLOAD_SPAN_ATTRS)
    allowed.append(PAYLOAD_SPAN_EVENTS)
    allowed.append(PAYLOAD_SPAN_LINKS)
    allowed.append(PAYLOAD_SPAN_EVENT_ATTRS)
    allowed.append(PAYLOAD_SPAN_LINK_ATTRS)
    allowed.append(PAYLOAD_RESOURCE_ATTRS)
    allowed.append(PAYLOAD_SCOPE_ATTRS)
    var p = read_payloads(bar, state, allowed)
    var root = p.find(PAYLOAD_SPANS)
    if root < 0:
        if len(p.types) > 0:
            raise Error("traces batch without a SPANS payload")
        return List[SpanGroup]()
    var events = Dict[Int, List[SpanEvent]]()
    var ei = p.find(PAYLOAD_SPAN_EVENTS)
    if ei >= 0:
        events = decode_events(p.batches[ei], _attrs_of(p, PAYLOAD_SPAN_EVENT_ATTRS))
    var links = Dict[Int, List[SpanLink]]()
    var li = p.find(PAYLOAD_SPAN_LINKS)
    if li >= 0:
        links = decode_links(p.batches[li], _attrs_of(p, PAYLOAD_SPAN_LINK_ATTRS))
    return decode_spans_batch(
        p.batches[root],
        _attrs_of(p, PAYLOAD_RESOURCE_ATTRS),
        _attrs_of(p, PAYLOAD_SCOPE_ATTRS),
        _attrs_of(p, PAYLOAD_SPAN_ATTRS),
        events,
        links,
    )
