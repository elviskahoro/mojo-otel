"""OTAP logs decoder (OTAP-DEC-*): LOGS, LOG_ATTRS, RESOURCE_ATTRS and
SCOPE_ATTRS tables to `LogGroup`s (inverse of `otap/logs.mojo`).

A new group starts whenever the (cumulative) resource id or scope id changes
between consecutive rows.
"""

from mojo_otel.arrow.reader import RecordBatch
from mojo_otel.otap.decode.common import (
    AnyCols,
    RootIds,
    AttrStore,
    W_INT,
    W_STR,
    W_FLOAT,
    W_BOOL,
    W_BIN,
    W_FIXED,
    W_TS,
    W_STRUCT,
    any_cols,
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
    PAYLOAD_LOGS,
    PAYLOAD_LOG_ATTRS,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_SCOPE_ATTRS,
)
from mojo_otel.sdk.types import AnyValue, LogGroup, LogRecord


def _attrs_of(p: Payloads, ptype: Int) raises -> AttrStore:
    var i = p.find(ptype)
    if i < 0:
        return AttrStore()
    return attrs_from(p.batches[i])


def decode_logs_batch(
    batch: RecordBatch,
    var res_attrs: AttrStore,
    var scope_attrs: AttrStore,
    var log_attrs: AttrStore,
) raises -> List[LogGroup]:
    var n = batch.num_rows
    var out = List[LogGroup]()
    var ids = RootIds(batch, res_attrs^, scope_attrs^)
    var id = top(batch, "id", W_INT)
    var abs_ids = delta_ids(id, n)
    var ts = top(batch, "time_unix_nano", W_TS)
    var ots = top(batch, "observed_time_unix_nano", W_TS)
    var tid = top(batch, "trace_id", W_FIXED)
    var sid = top(batch, "span_id", W_FIXED)
    var sev = top(batch, "severity_number", W_INT)
    var sevt = top(batch, "severity_text", W_STR)
    var dropped = top(batch, "dropped_attributes_count", W_INT)
    var flags = top(batch, "flags", W_INT)
    var ename = top(batch, "event_name", W_STR)
    var body = top(batch, "body", W_STRUCT)
    var bv = any_cols(
        sub(body, "str", W_STR),
        sub(body, "int", W_INT),
        sub(body, "double", W_FLOAT),
        sub(body, "bool", W_BOOL),
        sub(body, "bytes", W_BIN),
        sub(body, "ser", W_BIN),
        sub(body, "type", W_INT),
    )
    for r in range(n):
        if ids.new_group(r):
            out.append(LogGroup(ids.resource(r), ids.scope(r)))
        var rec = LogRecord("")
        rec.time_unix_nano = UInt64(ts.ts(r))
        rec.observed_time_unix_nano = UInt64(ots.ts(r))
        rec.trace_id = fixed_bytes(tid, r, 16, "trace_id")
        rec.span_id = fixed_bytes(sid, r, 8, "span_id")
        rec.severity_number = sev.int(r)
        rec.severity_text = sevt.string(r)
        rec.flags = u32(flags.int(r))
        rec.dropped_attributes_count = dropped.int(r)
        rec.event_name = ename.string(r)
        if body.ok and not body.is_null(r):
            var v = bv.value(r)
            if v.kind == AnyValue.STR:
                rec.body = v.s
            else:
                rec.set_body(v)
        else:
            rec.set_body(AnyValue.empty())
        rec.attributes = take_attrs(log_attrs, abs_ids[r])
        out[len(out) - 1].records.append(rec^)
    return out^


def decode_logs(
    bar: BatchArrowRecords, mut state: OtapDecodeState
) raises -> List[LogGroup]:
    """Decode the payloads of one logs BatchArrowRecords into groups of
    records (one group per resource / scope run). Raises on malformed data."""
    var allowed = List[Int]()
    allowed.append(PAYLOAD_LOGS)
    allowed.append(PAYLOAD_LOG_ATTRS)
    allowed.append(PAYLOAD_RESOURCE_ATTRS)
    allowed.append(PAYLOAD_SCOPE_ATTRS)
    var p = read_payloads(bar, state, allowed)
    var root = p.find(PAYLOAD_LOGS)
    if root < 0:
        if len(p.types) > 0:
            raise Error("logs batch without a LOGS payload")
        return List[LogGroup]()
    return decode_logs_batch(
        p.batches[root],
        _attrs_of(p, PAYLOAD_RESOURCE_ATTRS),
        _attrs_of(p, PAYLOAD_SCOPE_ATTRS),
        _attrs_of(p, PAYLOAD_LOG_ATTRS),
    )
