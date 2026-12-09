"""OTLP/JSON encoding of metrics (OTLP-METRIC-*): ExportMetricsServiceRequest.

int64/uint64 as decimal strings, ids as hex, enums as ints. Non-finite doubles
use the proto3 JSON strings "NaN", "Infinity", "-Infinity".
"""

from std.math import isinf, isnan
from mojo_otel.otlp.json import (
    _attrs,
    _hex,
    json_string,
    resource_json,
    scope_json,
    schema_url_json,
)
from mojo_otel.sdk.metrics import (
    Exemplar,
    ExpHistogramBuckets,
    ExpHistogramDataPoint,
    HistogramDataPoint,
    Metric,
    MetricKind,
    NumberDataPoint,
    MetricGroup,
    SummaryDataPoint,
)
from mojo_otel.sdk.types import Resource, Scope, id_is_set


def _dbl(d: Float64) -> String:
    if isnan(d):
        return '"NaN"'
    if isinf(d):
        return '"Infinity"' if d > 0 else '"-Infinity"'
    return String(d)


def _u64s(l: List[UInt64]) -> String:
    var o = String("[")
    for i in range(len(l)):
        if i > 0:
            o += ","
        o += '"' + String(l[i]) + '"'
    return o + "]"


def _exemplars(l: List[Exemplar]) -> String:
    var o = String("[")
    for i in range(len(l)):
        if i > 0:
            o += ","
        ref e = l[i]
        o += '{"filteredAttributes":' + _attrs(e.filtered_attributes)
        o += ',"timeUnixNano":"' + String(e.time_unix_nano) + '"'
        if e.has_value:
            if e.is_int:
                o += ',"asInt":"' + String(e.int_value) + '"'
            else:
                o += ',"asDouble":' + _dbl(e.double_value)
        if id_is_set(e.span_id):
            o += ',"spanId":"' + _hex(e.span_id) + '"'
        if id_is_set(e.trace_id):
            o += ',"traceId":"' + _hex(e.trace_id) + '"'
        o += "}"
    return o + "]"


def _times(start: UInt64, t: UInt64) -> String:
    return (
        ',"startTimeUnixNano":"'
        + String(start)
        + '","timeUnixNano":"'
        + String(t)
        + '"'
    )


def _number_dp(p: NumberDataPoint) -> String:
    var o = (
        String('{"attributes":')
        + _attrs(p.attributes)
        + _times(p.start_time_unix_nano, p.time_unix_nano)
    )
    if p.is_int:
        o += ',"asInt":"' + String(p.int_value) + '"'
    else:
        o += ',"asDouble":' + _dbl(p.double_value)
    o += ',"exemplars":' + _exemplars(p.exemplars) + ',"flags":' + String(p.flags) + "}"
    return o^


def _hist_dp(p: HistogramDataPoint) -> String:
    var o = (
        String('{"attributes":')
        + _attrs(p.attributes)
        + _times(p.start_time_unix_nano, p.time_unix_nano)
    )
    o += ',"count":"' + String(p.count) + '"'
    if p.has_sum:
        o += ',"sum":' + _dbl(p.sum)
    o += ',"bucketCounts":' + _u64s(p.bucket_counts) + ',"explicitBounds":['
    for i in range(len(p.explicit_bounds)):
        if i > 0:
            o += ","
        o += _dbl(p.explicit_bounds[i])
    o += "]"
    if p.has_min:
        o += ',"min":' + _dbl(p.min)
    if p.has_max:
        o += ',"max":' + _dbl(p.max)
    o += ',"exemplars":' + _exemplars(p.exemplars) + ',"flags":' + String(p.flags) + "}"
    return o^


def _buckets(b: ExpHistogramBuckets) -> String:
    return (
        '{"offset":'
        + String(b.offset)
        + ',"bucketCounts":'
        + _u64s(b.bucket_counts)
        + "}"
    )


def _exp_dp(p: ExpHistogramDataPoint) -> String:
    var o = (
        String('{"attributes":')
        + _attrs(p.attributes)
        + _times(p.start_time_unix_nano, p.time_unix_nano)
    )
    o += ',"count":"' + String(p.count) + '"'
    if p.has_sum:
        o += ',"sum":' + _dbl(p.sum)
    o += ',"scale":' + String(p.scale) + ',"zeroCount":"' + String(p.zero_count) + '"'
    o += ',"positive":' + _buckets(p.positive) + ',"negative":' + _buckets(p.negative)
    o += ',"zeroThreshold":' + _dbl(p.zero_threshold)
    if p.has_min:
        o += ',"min":' + _dbl(p.min)
    if p.has_max:
        o += ',"max":' + _dbl(p.max)
    o += ',"exemplars":' + _exemplars(p.exemplars) + ',"flags":' + String(p.flags) + "}"
    return o^


def _summary_dp(p: SummaryDataPoint) -> String:
    var o = (
        String('{"attributes":')
        + _attrs(p.attributes)
        + _times(p.start_time_unix_nano, p.time_unix_nano)
    )
    o += (
        ',"count":"'
        + String(p.count)
        + '","sum":'
        + _dbl(p.sum)
        + ',"quantileValues":['
    )
    for i in range(len(p.quantiles)):
        if i > 0:
            o += ","
        o += (
            '{"quantile":'
            + _dbl(p.quantiles[i].quantile)
            + ',"value":'
            + _dbl(p.quantiles[i].value)
            + "}"
        )
    o += '],"flags":' + String(p.flags) + "}"
    return o^


def _metric(m: Metric) -> String:
    var o = String('{"name":') + json_string(m.name)
    if m.description.byte_length() > 0:
        o += ',"description":' + json_string(m.description)
    if m.unit.byte_length() > 0:
        o += ',"unit":' + json_string(m.unit)
    var dps = String("[")
    if m.kind == MetricKind.HISTOGRAM:
        for i in range(len(m.histogram_points)):
            dps += ("," if i > 0 else "") + _hist_dp(m.histogram_points[i])
    elif m.kind == MetricKind.EXP_HISTOGRAM:
        for i in range(len(m.exp_histogram_points)):
            dps += ("," if i > 0 else "") + _exp_dp(m.exp_histogram_points[i])
    elif m.kind == MetricKind.SUMMARY:
        for i in range(len(m.summary_points)):
            dps += ("," if i > 0 else "") + _summary_dp(m.summary_points[i])
    else:
        for i in range(len(m.number_points)):
            dps += ("," if i > 0 else "") + _number_dp(m.number_points[i])
    dps += "]"
    var temp = ',"aggregationTemporality":' + String(m.temporality)
    if m.kind == MetricKind.GAUGE:
        o += ',"gauge":{"dataPoints":' + dps + "}"
    elif m.kind == MetricKind.SUM:
        o += (
            ',"sum":{"dataPoints":'
            + dps
            + temp
            + ',"isMonotonic":'
            + ("true" if m.is_monotonic else "false")
            + "}"
        )
    elif m.kind == MetricKind.HISTOGRAM:
        o += ',"histogram":{"dataPoints":' + dps + temp + "}"
    elif m.kind == MetricKind.EXP_HISTOGRAM:
        o += ',"exponentialHistogram":{"dataPoints":' + dps + temp + "}"
    else:
        o += ',"summary":{"dataPoints":' + dps + "}"
    if len(m.metadata) > 0:
        o += ',"metadata":' + _attrs(m.metadata)
    o += "}"
    return o^


def encode_metric_groups(groups: List[MetricGroup]) -> String:
    """Encode an ExportMetricsServiceRequest, one ResourceMetrics/ScopeMetrics
    per non-empty group."""
    var o = String('{"resourceMetrics":[')
    var first = True
    for g in range(len(groups)):
        ref grp = groups[g]
        if len(grp.metrics) == 0:
            continue
        if not first:
            o += ","
        first = False
        o += "{" + resource_json(grp.resource)
        o += schema_url_json(grp.resource.schema_url)
        o += ',"scopeMetrics":[{' + scope_json(grp.scope)
        o += schema_url_json(grp.scope.schema_url) + ',"metrics":['
        for i in range(len(grp.metrics)):
            if i > 0:
                o += ","
            o += _metric(grp.metrics[i])
        o += "]}]}"
    o += "]}"
    return o^


def encode_metrics(resource: Resource, scope: Scope, metrics: List[Metric]) -> String:
    """Encode an ExportMetricsServiceRequest with one ResourceMetrics/ScopeMetrics."""
    var g = MetricGroup(resource, scope)
    g.metrics = metrics.copy()
    var gs = List[MetricGroup]()
    gs.append(g^)
    return encode_metric_groups(gs)
