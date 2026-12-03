"""OTLP protobuf traces codec (OTLP-PB-*): ExportTraceServiceRequest /
ExportTraceServiceResponse <-> `List[SpanGroup]`."""

from mojo_otel.proto.wire import WT_VARINT, WT_I64, WT_LEN, WT_I32
from mojo_otel.otlp.proto_common import *
from mojo_otel.sdk.trace import (
    Span as TraceSpan,
    SpanEvent,
    SpanGroup,
    SpanLink,
    Status,
)
from mojo_otel.sdk.types import KeyValue, Resource, Scope


def encode_span(sp: TraceSpan) -> List[UInt8]:
    var o = List[UInt8]()
    pb_bytes(o, 1, sp.trace_id)
    pb_bytes(o, 2, sp.span_id)
    pb_string(o, 3, sp.trace_state)
    pb_bytes(o, 4, sp.parent_span_id)
    pb_string(o, 5, sp.name)
    pb_int(o, 6, sp.kind)
    pb_fixed64(o, 7, sp.start_time_unix_nano)
    pb_fixed64(o, 8, sp.end_time_unix_nano)
    pb_attrs(o, 9, sp.attributes)
    pb_uint32(o, 10, sp.dropped_attributes_count)
    for i in range(len(sp.events)):
        ref ev = sp.events[i]
        var eb = List[UInt8]()
        pb_fixed64(eb, 1, ev.time_unix_nano)
        pb_string(eb, 2, ev.name)
        pb_attrs(eb, 3, ev.attributes)
        pb_uint32(eb, 4, ev.dropped_attributes_count)
        pb_msg(o, 11, eb)
    pb_uint32(o, 12, sp.dropped_events_count)
    for i in range(len(sp.links)):
        ref lk = sp.links[i]
        var lb = List[UInt8]()
        pb_bytes(lb, 1, lk.trace_id)
        pb_bytes(lb, 2, lk.span_id)
        pb_string(lb, 3, lk.trace_state)
        pb_attrs(lb, 4, lk.attributes)
        pb_uint32(lb, 5, lk.dropped_attributes_count)
        pb_fixed32(lb, 6, lk.flags)
        pb_msg(o, 13, lb)
    pb_uint32(o, 14, sp.dropped_links_count)
    if sp.status.code != 0 or sp.status.message.byte_length() > 0:
        var st = List[UInt8]()
        pb_string(st, 2, sp.status.message)
        pb_int(st, 3, sp.status.code)
        pb_msg(o, 15, st)
    pb_fixed32(o, 16, sp.flags)
    return o^


def encode_traces_request(groups: List[SpanGroup]) -> List[UInt8]:
    var out = List[UInt8]()
    for gi in range(len(groups)):
        ref g = groups[gi]
        var ss = List[UInt8]()
        pb_msg(ss, 1, encode_scope(g.scope))
        for i in range(len(g.spans)):
            pb_msg(ss, 2, encode_span(g.spans[i]))
        pb_string(ss, 3, g.scope.schema_url)
        var rs = List[UInt8]()
        pb_msg(rs, 1, encode_resource(g.resource))
        pb_msg(rs, 2, ss)
        pb_string(rs, 3, g.resource.schema_url)
        pb_msg(out, 1, rs)
    return out^


def _decode_event(data: Span[UInt8, _], s: Int, e: Int) raises -> SpanEvent:
    var ev = SpanEvent("")
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_I64:
            ev.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            ev.name = rd_string(data, a, b)
        elif f == 3:
            decode_attr(data, pos, e, wt, ev.attributes)
        elif f == 4 and wt == WT_VARINT:
            ev.dropped_attributes_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        else:
            rd_skip(data, pos, e, wt)
    return ev^


def _decode_link(data: Span[UInt8, _], s: Int, e: Int) raises -> SpanLink:
    var lk = SpanLink(List[UInt8](), List[UInt8]())
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            lk.trace_id = rd_bytes(data, a, b)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            lk.span_id = rd_bytes(data, a, b)
        elif f == 3 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            lk.trace_state = rd_string(data, a, b)
        elif f == 4:
            decode_attr(data, pos, e, wt, lk.attributes)
        elif f == 5 and wt == WT_VARINT:
            lk.dropped_attributes_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 6 and wt == WT_I32:
            lk.flags = rd_fixed32(data, pos, e)
        else:
            rd_skip(data, pos, e, wt)
    return lk^


def decode_span(data: Span[UInt8, _], s: Int, e: Int) raises -> TraceSpan:
    var sp = TraceSpan("", List[UInt8](), List[UInt8](), 0)
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.trace_id = rd_bytes(data, a, b)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.span_id = rd_bytes(data, a, b)
        elif f == 3 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.trace_state = rd_string(data, a, b)
        elif f == 4 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.parent_span_id = rd_bytes(data, a, b)
        elif f == 5 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.name = rd_string(data, a, b)
        elif f == 6 and wt == WT_VARINT:
            sp.kind = u2i32(rd_varint(data, pos, e))
        elif f == 7 and wt == WT_I64:
            sp.start_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 8 and wt == WT_I64:
            sp.end_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 9:
            decode_attr(data, pos, e, wt, sp.attributes)
        elif f == 10 and wt == WT_VARINT:
            sp.dropped_attributes_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 11 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.events.append(_decode_event(data, a, b))
        elif f == 12 and wt == WT_VARINT:
            sp.dropped_events_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 13 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            sp.links.append(_decode_link(data, a, b))
        elif f == 14 and wt == WT_VARINT:
            sp.dropped_links_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 15 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            var p = a
            var st = Status()
            while p < b:
                var f2 = 0
                var w2 = 0
                rd_tag(data, p, b, f2, w2)
                if f2 == 2 and w2 == WT_LEN:
                    var c = 0
                    var d = 0
                    rd_len(data, p, b, c, d)
                    st.message = rd_string(data, c, d)
                elif f2 == 3 and w2 == WT_VARINT:
                    st.code = u2i32(rd_varint(data, p, b))
                else:
                    rd_skip(data, p, b, w2)
            sp.status = st^
        elif f == 16 and wt == WT_I32:
            sp.flags = rd_fixed32(data, pos, e)
        else:
            rd_skip(data, pos, e, wt)
    return sp^


def decode_traces_request(data: Span[UInt8, _]) raises -> List[SpanGroup]:
    """Parse an ExportTraceServiceRequest (or TracesData). Raises on malformed
    input."""
    check_request_size(data)
    var groups = List[SpanGroup]()
    var pos = 0
    var end = len(data)
    while pos < end:
        var f = 0
        var wt = 0
        rd_tag(data, pos, end, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, end, a, b)
            _decode_resource_spans(data, a, b, groups)
        else:
            rd_skip(data, pos, end, wt)
    return groups^


def _decode_resource_spans(
    data: Span[UInt8, _], s: Int, e: Int, mut groups: List[SpanGroup]
) raises:
    var res = Resource()
    var scopes = List[Int]()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            var schema = res.schema_url
            res = Resource()
            res.schema_url = schema
            decode_resource(data, a, b, res)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            scopes.append(a)
            scopes.append(b)
        elif f == 3 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            res.schema_url = rd_string(data, a, b)
        else:
            rd_skip(data, pos, e, wt)
    for i in range(0, len(scopes), 2):
        var sc = Scope("", "")
        var spans = List[TraceSpan]()
        var p = scopes[i]
        var pe = scopes[i + 1]
        while p < pe:
            var f = 0
            var wt = 0
            rd_tag(data, p, pe, f, wt)
            if f == 1 and wt == WT_LEN:
                var a = 0
                var b = 0
                rd_len(data, p, pe, a, b)
                var schema = sc.schema_url
                sc = decode_scope(data, a, b)
                sc.schema_url = schema
            elif f == 2 and wt == WT_LEN:
                var a = 0
                var b = 0
                rd_len(data, p, pe, a, b)
                spans.append(decode_span(data, a, b))
            elif f == 3 and wt == WT_LEN:
                var a = 0
                var b = 0
                rd_len(data, p, pe, a, b)
                sc.schema_url = rd_string(data, a, b)
            else:
                rd_skip(data, p, pe, wt)
        var g = SpanGroup(res, sc)
        g.spans = spans^
        groups.append(g^)


def encode_traces_response(rejected: Int = 0, error_message: String = "") -> List[UInt8]:
    """ExportTraceServiceResponse; `rejected` = rejected_spans."""
    return encode_export_response(rejected, error_message)


def decode_traces_response(data: Span[UInt8, _]) raises -> ExportResponse:
    return decode_export_response(data)
