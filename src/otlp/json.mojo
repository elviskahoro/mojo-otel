"""OTLP/JSON encoding of logs (OTLP-JSON-*), per the OTLP/HTTP JSON mapping.

int64/uint64 values are emitted as decimal strings, trace/span ids as hex.
"""

from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    LogRecord,
    Resource,
    Scope,
    id_is_set,
)


def _hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for x in b:
        out += String(digits[byte=Int(x >> 4)])
        out += String(digits[byte=Int(x & 15)])
    return out^


def _b64(data: List[UInt8]) -> String:
    var t = (
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".as_bytes()
    )
    var out = List[UInt8]()
    var i = 0
    var n = len(data)
    while i < n:
        var b0 = Int(data[i])
        var b1 = Int(data[i + 1]) if i + 1 < n else 0
        var b2 = Int(data[i + 2]) if i + 2 < n else 0
        out.append(t[b0 >> 2])
        out.append(t[((b0 & 3) << 4) | (b1 >> 4)])
        out.append(t[((b1 & 15) << 2) | (b2 >> 6)] if i + 1 < n else 61)
        out.append(t[b2 & 63] if i + 2 < n else 61)
        i += 3
    return String(from_utf8_lossy=Span(out))


def json_string(s: String) -> String:
    var digits = "0123456789abcdef"
    var sb = s.as_bytes()
    var plain = True
    for b in sb:
        if b < 32 or b == 34 or b == 92:
            plain = False
            break
    var out = List[UInt8](capacity=len(sb) + 2)
    out.append(34)
    if plain:
        # BENCH-056: nothing to escape (the common case): one bulk copy.
        out.extend(sb)
        out.append(34)
        return String(unsafe_from_utf8=Span(out))
    for b in s.as_bytes():
        if b == 34 or b == 92:
            out.append(92)
            out.append(b)
        elif b == 10:
            out.append(92)
            out.append(110)
        elif b == 13:
            out.append(92)
            out.append(114)
        elif b == 9:
            out.append(92)
            out.append(116)
        elif b < 32:
            for c in "\\u00".as_bytes():
                out.append(c)
            out.append(digits.as_bytes()[Int(b >> 4)])
            out.append(digits.as_bytes()[Int(b & 15)])
        else:
            out.append(b)  # bytes >= 0x80 pass through: UTF-8 stays intact
    out.append(34)
    return String(
        unsafe_from_utf8=Span(out)
    )  # input was valid UTF-8; escapes are ASCII


def _any_value(v: AnyValue) -> String:
    if v.kind == AnyValue.EMPTY:
        return "{}"
    if v.kind == AnyValue.STR:
        return '{"stringValue":' + json_string(v.s) + "}"
    if v.kind == AnyValue.BOOL:
        return '{"boolValue":' + ("true" if v.i != 0 else "false") + "}"
    if v.kind == AnyValue.INT:
        return '{"intValue":"' + String(v.i) + '"}'
    if v.kind == AnyValue.BYTES:
        return '{"bytesValue":"' + _b64(v.b) + '"}'
    if v.kind == AnyValue.ARRAY:
        var out = String('{"arrayValue":{"values":[')
        for i in range(len(v.items)):
            if i > 0:
                out += ","
            out += _any_value(v.items[i][])
        out += "]}}"
        return out^
    if v.kind == AnyValue.MAP:
        var out = String('{"kvlistValue":{"values":[')
        for i in range(len(v.items)):
            if i > 0:
                out += ","
            out += '{"key":' + json_string(v.keys[i]) + ',"value":'
            out += _any_value(v.items[i][]) + "}"
        out += "]}}"
        return out^
    return '{"doubleValue":' + String(v.d) + "}"


def _attrs(kvs: List[KeyValue]) -> String:
    var out = String("[")
    for i in range(len(kvs)):
        if i > 0:
            out += ","
        out += (
            '{"key":'
            + json_string(kvs[i].key)
            + ',"value":'
            + _any_value(kvs[i].value)
            + "}"
        )
    out += "]"
    return out^


def _record(r: LogRecord) -> String:
    var out = String("{")
    out += '"timeUnixNano":"' + String(r.time_unix_nano) + '"'
    out += ',"observedTimeUnixNano":"' + String(r.observed_time_unix_nano) + '"'
    out += ',"severityNumber":' + String(r.severity_number)
    if r.severity_text.byte_length() > 0:
        out += ',"severityText":' + json_string(r.severity_text)
    out += ',"body":' + _any_value(r.body_any())
    out += ',"attributes":' + _attrs(r.attributes)
    if r.dropped_attributes_count != 0:
        out += ',"droppedAttributesCount":' + String(r.dropped_attributes_count)
    if r.flags != 0:
        out += ',"flags":' + String(r.flags)
    if id_is_set(r.trace_id):
        out += ',"traceId":"' + _hex(r.trace_id) + '"'
    if id_is_set(r.span_id):
        out += ',"spanId":"' + _hex(r.span_id) + '"'
    if r.event_name.byte_length() > 0:
        out += ',"eventName":' + json_string(r.event_name)
    out += "}"
    return out^


def resource_json(r: Resource) -> String:
    """`"resource":{...}` member (attributes, droppedAttributesCount)."""
    var o = String('"resource":{"attributes":') + _attrs(r.attributes)
    if r.dropped_attributes_count != 0:
        o += ',"droppedAttributesCount":' + String(r.dropped_attributes_count)
    return o + "}"


def scope_json(s: Scope) -> String:
    """`"scope":{...}` member (name, version, attributes, dropped count)."""
    var o = String('"scope":{"name":') + json_string(s.name)
    o += ',"version":' + json_string(s.version)
    if len(s.attributes) > 0:
        o += ',"attributes":' + _attrs(s.attributes)
    if s.dropped_attributes_count != 0:
        o += ',"droppedAttributesCount":' + String(s.dropped_attributes_count)
    return o + "}"


def schema_url_json(url: String) -> String:
    """`,"schemaUrl":"..."` or "" when empty."""
    if url.byte_length() == 0:
        return ""
    return ',"schemaUrl":' + json_string(url)


def encode_log_groups(groups: List[LogGroup]) -> String:
    """Encode an ExportLogsServiceRequest, one ResourceLogs/ScopeLogs per
    non-empty group."""
    var out = String('{"resourceLogs":[')
    var first = True
    for g in range(len(groups)):
        ref grp = groups[g]
        if len(grp.records) == 0:
            continue
        if not first:
            out += ","
        first = False
        out += "{" + resource_json(grp.resource)
        out += schema_url_json(grp.resource.schema_url)
        out += ',"scopeLogs":[{' + scope_json(grp.scope)
        out += schema_url_json(grp.scope.schema_url) + ',"logRecords":['
        for i in range(len(grp.records)):
            if i > 0:
                out += ","
            out += _record(grp.records[i])
        out += "]}]}"
    out += "]}"
    return out^


def encode_logs(resource: Resource, scope: Scope, records: List[LogRecord]) -> String:
    """Encode an ExportLogsServiceRequest with one ResourceLogs/ScopeLogs."""
    var g = LogGroup(resource, scope)
    g.records = records.copy()
    var gs = List[LogGroup]()
    gs.append(g^)
    return encode_log_groups(gs)
