"""OTLP/JSON encoding of traces (OTLP-TRACE-*): ExportTraceServiceRequest.

int64/uint64 as decimal strings, ids as hex, enums (kind, status code) as ints.
"""

from mojo_otel.otlp.json import _attrs, _hex, json_string
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.types import Resource, Scope


def _span(s: Span) -> String:
    var o = String('{"traceId":"') + _hex(s.trace_id) + '","spanId":"' + _hex(s.span_id) + '"'
    if s.trace_state.byte_length() > 0:
        o += ',"traceState":' + json_string(s.trace_state)
    if len(s.parent_span_id) == 8:
        o += ',"parentSpanId":"' + _hex(s.parent_span_id) + '"'
    o += ',"name":' + json_string(s.name) + ',"kind":' + String(s.kind)
    o += ',"startTimeUnixNano":"' + String(s.start_time_unix_nano) + '"'
    o += ',"endTimeUnixNano":"' + String(s.end_time_unix_nano) + '"'
    o += ',"attributes":' + _attrs(s.attributes)
    o += ',"events":['
    for i in range(len(s.events)):
        if i > 0:
            o += ","
        ref e = s.events[i]
        o += '{"timeUnixNano":"' + String(e.time_unix_nano) + '","name":' + json_string(e.name)
        o += ',"attributes":' + _attrs(e.attributes) + "}"
    o += '],"links":['
    for i in range(len(s.links)):
        if i > 0:
            o += ","
        ref l = s.links[i]
        o += '{"traceId":"' + _hex(l.trace_id) + '","spanId":"' + _hex(l.span_id) + '"'
        if l.trace_state.byte_length() > 0:
            o += ',"traceState":' + json_string(l.trace_state)
        o += ',"attributes":' + _attrs(l.attributes) + "}"
    o += '],"status":{'
    if s.status.message.byte_length() > 0:
        o += '"message":' + json_string(s.status.message) + ","
    o += '"code":' + String(s.status.code) + "}}"
    return o^


def encode_trace_groups(groups: List[SpanGroup]) -> String:
    """Encode an ExportTraceServiceRequest, one ResourceSpans per group."""
    var o = String('{"resourceSpans":[')
    var first = True
    for g in range(len(groups)):
        if len(groups[g].spans) == 0:
            continue
        if not first:
            o += ","
        first = False
        o += '{"resource":{"attributes":' + _attrs(groups[g].resource.attributes)
        o += '},"scopeSpans":[{"scope":{"name":' + json_string(groups[g].scope.name)
        o += ',"version":' + json_string(groups[g].scope.version) + '},"spans":['
        for i in range(len(groups[g].spans)):
            if i > 0:
                o += ","
            o += _span(groups[g].spans[i])
        o += "]}]}"
    o += "]}"
    return o^


def encode_traces(resource: Resource, scope: Scope, spans: List[Span]) -> String:
    """Encode an ExportTraceServiceRequest with one ResourceSpans/ScopeSpans."""
    var g = SpanGroup(resource, scope)
    for i in range(len(spans)):
        g.spans.append(spans[i].copy())
    var gs = List[SpanGroup]()
    gs.append(g^)
    return encode_trace_groups(gs)
