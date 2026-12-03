"""OTLP protobuf logs codec (OTLP-PB-*): ExportLogsServiceRequest /
ExportLogsServiceResponse <-> `List[LogGroup]`.

One `LogGroup` per (ResourceLogs, ScopeLogs); the encoder writes one
ResourceLogs with one ScopeLogs per group.
"""

from mojo_otel.proto.wire import WT_VARINT, WT_I64, WT_LEN, WT_I32
from mojo_otel.otlp.proto_common import *
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    LogRecord,
    Resource,
    Scope,
)


def encode_log_record(r: LogRecord) -> List[UInt8]:
    var o = List[UInt8]()
    pb_fixed64(o, 1, r.time_unix_nano)
    pb_int(o, 2, r.severity_number)
    pb_string(o, 3, r.severity_text)
    if r.has_body_value:
        pb_msg(o, 5, encode_any_value(r.body_value))
    elif r.body.byte_length() > 0:
        pb_msg(o, 5, encode_any_value(AnyValue(r.body)))
    pb_attrs(o, 6, r.attributes)
    pb_uint32(o, 7, r.dropped_attributes_count)
    pb_fixed32(o, 8, r.flags)
    pb_bytes(o, 9, r.trace_id)
    pb_bytes(o, 10, r.span_id)
    pb_fixed64(o, 11, r.observed_time_unix_nano)
    pb_string(o, 12, r.event_name)
    return o^


def encode_logs_request(groups: List[LogGroup]) -> List[UInt8]:
    var out = List[UInt8]()
    for gi in range(len(groups)):
        ref g = groups[gi]
        var scope_logs = List[UInt8]()
        pb_msg(scope_logs, 1, encode_scope(g.scope))
        for i in range(len(g.records)):
            pb_msg(scope_logs, 2, encode_log_record(g.records[i]))
        pb_string(scope_logs, 3, g.scope.schema_url)
        var rl = List[UInt8]()
        pb_msg(rl, 1, encode_resource(g.resource))
        pb_msg(rl, 2, scope_logs)
        pb_string(rl, 3, g.resource.schema_url)
        pb_msg(out, 1, rl)
    return out^


def decode_log_record(data: Span[UInt8, _], s: Int, e: Int) raises -> LogRecord:
    var r = LogRecord("", 0)
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_I64:
            r.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 11 and wt == WT_I64:
            r.observed_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 2 and wt == WT_VARINT:
            r.severity_number = u2i32(rd_varint(data, pos, e))
        elif f == 3 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            r.severity_text = rd_string(data, a, b)
        elif f == 5 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            var v = decode_any_value(data, a, b, 0)
            if v.kind == AnyValue.STR:
                r.body = v.s
                r.has_body_value = False
            else:
                r.body = ""
                r.set_body(v)
        elif f == 6:
            decode_attr(data, pos, e, wt, r.attributes)
        elif f == 7 and wt == WT_VARINT:
            r.dropped_attributes_count = Int(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 8 and wt == WT_I32:
            r.flags = rd_fixed32(data, pos, e)
        elif f == 9 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            r.trace_id = rd_bytes(data, a, b)
        elif f == 10 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            r.span_id = rd_bytes(data, a, b)
        elif f == 12 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            r.event_name = rd_string(data, a, b)
        else:
            rd_skip(data, pos, e, wt)
    return r^


def decode_logs_request(data: Span[UInt8, _]) raises -> List[LogGroup]:
    """Parse an ExportLogsServiceRequest (or LogsData). Raises on malformed
    input."""
    check_request_size(data)
    var groups = List[LogGroup]()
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
            _decode_resource_logs(data, a, b, groups)
        else:
            rd_skip(data, pos, end, wt)
    return groups^


def _decode_resource_logs(
    data: Span[UInt8, _], s: Int, e: Int, mut groups: List[LogGroup]
) raises:
    var res = Resource()
    var scopes = List[Int]()  # start, end pairs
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
        var records = List[LogRecord]()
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
                records.append(decode_log_record(data, a, b))
            elif f == 3 and wt == WT_LEN:
                var a = 0
                var b = 0
                rd_len(data, p, pe, a, b)
                sc.schema_url = rd_string(data, a, b)
            else:
                rd_skip(data, p, pe, wt)
        var g = LogGroup(res, sc)
        g.records = records^
        groups.append(g^)


def encode_logs_response(rejected: Int = 0, error_message: String = "") -> List[UInt8]:
    """ExportLogsServiceResponse; `rejected` = rejected_log_records."""
    return encode_export_response(rejected, error_message)


def decode_logs_response(data: Span[UInt8, _]) raises -> ExportResponse:
    return decode_export_response(data)
