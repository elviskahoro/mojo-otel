"""OTLP/JSON encoding of traces (OTLP-TRACE-*): ExportTraceServiceRequest.

int64/uint64 as decimal strings, ids as hex, enums (kind, status code) as ints.
"""

from mojo_otel.otlp.json import (
    _attrs,
    _hex,
    json_string,
    resource_json,
    scope_json,
    schema_url_json,
)
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.types import Resource, Scope, id_is_set, norm_id


def _ids(trace_id: List[UInt8], span_id: List[UInt8]) -> String:
    """`"traceId":"..","spanId":".."` members for the ids that are set (the
    Collector omits absent and all-zero ids), no leading comma."""
    var o = String()
    if id_is_set(trace_id):
        o += '"traceId":"' + _hex(trace_id) + '"'
    if id_is_set(span_id):
        if o.byte_length() > 0:
            o += ","
        o += '"spanId":"' + _hex(span_id) + '"'
    return o^


def _span(s: Span) -> String:
    var ids = _ids(s.trace_id, s.span_id)
    var o = String("{") + ids
    o += ("," if ids.byte_length() > 0 else "") + '"name":' + json_string(s.name)
    if s.trace_state.byte_length() > 0:
        o += ',"traceState":' + json_string(s.trace_state)
    if id_is_set(s.parent_span_id):
        o += ',"parentSpanId":"' + _hex(s.parent_span_id) + '"'
    o += ',"kind":' + String(s.kind)
    o += ',"startTimeUnixNano":"' + String(s.start_time_unix_nano) + '"'
    o += ',"endTimeUnixNano":"' + String(s.end_time_unix_nano) + '"'
    o += ',"attributes":' + _attrs(s.attributes)
    if s.dropped_attributes_count != 0:
        o += ',"droppedAttributesCount":' + String(s.dropped_attributes_count)
    if s.dropped_events_count != 0:
        o += ',"droppedEventsCount":' + String(s.dropped_events_count)
    if s.dropped_links_count != 0:
        o += ',"droppedLinksCount":' + String(s.dropped_links_count)
    if s.flags != 0:
        o += ',"flags":' + String(s.flags)
    o += ',"events":['
    for i in range(len(s.events)):
        if i > 0:
            o += ","
        ref e = s.events[i]
        o += (
            '{"timeUnixNano":"'
            + String(e.time_unix_nano)
            + '","name":'
            + json_string(e.name)
        )
        o += ',"attributes":' + _attrs(e.attributes)
        if e.dropped_attributes_count != 0:
            o += ',"droppedAttributesCount":' + String(e.dropped_attributes_count)
        o += "}"
    o += '],"links":['
    for i in range(len(s.links)):
        if i > 0:
            o += ","
        ref l = s.links[i]
        var lids = _ids(l.trace_id, l.span_id)
        o += "{" + lids + ("," if lids.byte_length() > 0 else "")
        o += '"attributes":' + _attrs(l.attributes)
        if l.trace_state.byte_length() > 0:
            o += ',"traceState":' + json_string(l.trace_state)
        if l.dropped_attributes_count != 0:
            o += ',"droppedAttributesCount":' + String(l.dropped_attributes_count)
        if l.flags != 0:
            o += ',"flags":' + String(l.flags)
        o += "}"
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
        o += "{" + resource_json(groups[g].resource)
        o += schema_url_json(groups[g].resource.schema_url)
        o += ',"scopeSpans":[{' + scope_json(groups[g].scope)
        o += schema_url_json(groups[g].scope.schema_url) + ',"spans":['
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
