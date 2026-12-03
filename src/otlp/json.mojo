"""OTLP/JSON encoding of logs (OTLP-JSON-*), per the OTLP/HTTP JSON mapping.

int64/uint64 values are emitted as decimal strings, trace/span ids as hex.
"""

from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope


def _hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for x in b:
        out += String(digits[byte = Int(x >> 4)])
        out += String(digits[byte = Int(x & 15)])
    return out^


def _b64(data: List[UInt8]) -> String:
    var t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".as_bytes()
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
    var out = List[UInt8]()
    out.append(34)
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
    return String(from_utf8_lossy=Span(out))


def _any_value(v: AnyValue) -> String:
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
        out += '{"key":' + json_string(kvs[i].key) + ',"value":' + _any_value(kvs[i].value) + "}"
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
    if len(r.trace_id) == 16:
        out += ',"traceId":"' + _hex(r.trace_id) + '"'
    if len(r.span_id) == 8:
        out += ',"spanId":"' + _hex(r.span_id) + '"'
    out += "}"
    return out^


def encode_logs(
    resource: Resource, scope: Scope, records: List[LogRecord]
) -> String:
    """Encode an ExportLogsServiceRequest with one ResourceLogs/ScopeLogs."""
    var out = String('{"resourceLogs":[{"resource":{"attributes":')
    out += _attrs(resource.attributes)
    out += '},"scopeLogs":[{"scope":{"name":' + json_string(scope.name)
    out += ',"version":' + json_string(scope.version) + '},"logRecords":['
    for i in range(len(records)):
        if i > 0:
            out += ","
        out += _record(records[i])
    out += "]}]}]}"
    return out^
