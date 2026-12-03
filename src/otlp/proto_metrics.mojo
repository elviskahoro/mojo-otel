"""OTLP protobuf metrics codec (OTLP-PB-*): ExportMetricsServiceRequest /
ExportMetricsServiceResponse <-> `List[MetricGroup]`.

All five data kinds (gauge, sum, histogram, exponential histogram, summary),
exemplars, flags, min/max and metric metadata. Repeated numeric fields accept
packed and unpacked encodings on decode and are written packed.

Presence notes (the SDK model has no `has_sum`): a histogram / exponential
histogram `sum` is written when it is non-zero or `count > 0`; `min`/`max` are
written when `has_min`/`has_max`. A Metric whose data oneof is absent decodes
as an empty gauge.
"""

from mojo_otel.proto.wire import WT_VARINT, WT_I64, WT_LEN, WT_I32
from mojo_otel.otlp.proto_common import *
from mojo_otel.sdk.metrics import (
    Exemplar,
    ExpHistogramBuckets,
    ExpHistogramDataPoint,
    HistogramDataPoint,
    Metric,
    MetricGroup,
    MetricKind,
    NumberDataPoint,
    SummaryDataPoint,
    ValueAtQuantile,
)
from mojo_otel.sdk.types import KeyValue, Resource, Scope


# ----------------------------------------------------------------- encoding


def _enc_exemplar(x: Exemplar) -> List[UInt8]:
    var o = List[UInt8]()
    pb_fixed64(o, 2, x.time_unix_nano)
    if x.has_value and not x.is_int:
        pb_double_always(o, 3, x.double_value)
    pb_bytes(o, 4, x.span_id)
    pb_bytes(o, 5, x.trace_id)
    if x.has_value and x.is_int:
        pb_fixed64_always(o, 6, i2u(x.int_value))
    pb_attrs(o, 7, x.filtered_attributes)
    return o^


def _pb_exemplars(mut o: List[UInt8], field: Int, xs: List[Exemplar]):
    for i in range(len(xs)):
        pb_msg(o, field, _enc_exemplar(xs[i]))


def _enc_number_dp(p: NumberDataPoint) -> List[UInt8]:
    var o = List[UInt8]()
    pb_fixed64(o, 2, p.start_time_unix_nano)
    pb_fixed64(o, 3, p.time_unix_nano)
    if not p.is_int:
        pb_double_always(o, 4, p.double_value)
    _pb_exemplars(o, 5, p.exemplars)
    if p.is_int:
        pb_fixed64_always(o, 6, i2u(p.int_value))
    pb_attrs(o, 7, p.attributes)
    pb_uint32(o, 8, Int(p.flags))
    return o^


def _want_sum(sum: Float64, count: UInt64) -> Bool:
    return f2u(sum) != 0 or count > 0


def _enc_hist_dp(p: HistogramDataPoint) -> List[UInt8]:
    var o = List[UInt8]()
    pb_fixed64(o, 2, p.start_time_unix_nano)
    pb_fixed64(o, 3, p.time_unix_nano)
    pb_fixed64(o, 4, p.count)
    if _want_sum(p.sum, p.count):
        pb_double_always(o, 5, p.sum)
    pb_packed_fixed64(o, 6, p.bucket_counts)
    pb_packed_double(o, 7, p.explicit_bounds)
    _pb_exemplars(o, 8, p.exemplars)
    pb_attrs(o, 9, p.attributes)
    pb_uint32(o, 10, Int(p.flags))
    if p.has_min:
        pb_double_always(o, 11, p.min)
    if p.has_max:
        pb_double_always(o, 12, p.max)
    return o^


def _enc_buckets(b: ExpHistogramBuckets) -> List[UInt8]:
    var o = List[UInt8]()
    pb_sint32(o, 1, b.offset)
    pb_packed_varint(o, 2, b.bucket_counts)
    return o^


def _enc_exp_dp(p: ExpHistogramDataPoint) -> List[UInt8]:
    var o = List[UInt8]()
    pb_attrs(o, 1, p.attributes)
    pb_fixed64(o, 2, p.start_time_unix_nano)
    pb_fixed64(o, 3, p.time_unix_nano)
    pb_fixed64(o, 4, p.count)
    if _want_sum(p.sum, p.count):
        pb_double_always(o, 5, p.sum)
    pb_sint32(o, 6, p.scale)
    pb_fixed64(o, 7, p.zero_count)
    if p.positive.offset != 0 or len(p.positive.bucket_counts) > 0:
        pb_msg(o, 8, _enc_buckets(p.positive))
    if p.negative.offset != 0 or len(p.negative.bucket_counts) > 0:
        pb_msg(o, 9, _enc_buckets(p.negative))
    pb_uint32(o, 10, Int(p.flags))
    _pb_exemplars(o, 11, p.exemplars)
    if p.has_min:
        pb_double_always(o, 12, p.min)
    if p.has_max:
        pb_double_always(o, 13, p.max)
    pb_double(o, 14, p.zero_threshold)
    return o^


def _enc_summary_dp(p: SummaryDataPoint) -> List[UInt8]:
    var o = List[UInt8]()
    pb_fixed64(o, 2, p.start_time_unix_nano)
    pb_fixed64(o, 3, p.time_unix_nano)
    pb_fixed64(o, 4, p.count)
    pb_double(o, 5, p.sum)
    for i in range(len(p.quantiles)):
        var q = List[UInt8]()
        pb_double(q, 1, p.quantiles[i].quantile)
        pb_double(q, 2, p.quantiles[i].value)
        pb_msg(o, 6, q)
    pb_attrs(o, 7, p.attributes)
    pb_uint32(o, 8, Int(p.flags))
    return o^


def encode_metric(m: Metric) -> List[UInt8]:
    var o = List[UInt8]()
    pb_string(o, 1, m.name)
    pb_string(o, 2, m.description)
    pb_string(o, 3, m.unit)
    var body = List[UInt8]()
    if m.kind == MetricKind.HISTOGRAM:
        for i in range(len(m.histogram_points)):
            pb_msg(body, 1, _enc_hist_dp(m.histogram_points[i]))
        pb_int(body, 2, m.temporality)
        pb_msg(o, 9, body)
    elif m.kind == MetricKind.EXP_HISTOGRAM:
        for i in range(len(m.exp_histogram_points)):
            pb_msg(body, 1, _enc_exp_dp(m.exp_histogram_points[i]))
        pb_int(body, 2, m.temporality)
        pb_msg(o, 10, body)
    elif m.kind == MetricKind.SUMMARY:
        for i in range(len(m.summary_points)):
            pb_msg(body, 1, _enc_summary_dp(m.summary_points[i]))
        pb_msg(o, 11, body)
    else:
        for i in range(len(m.number_points)):
            pb_msg(body, 1, _enc_number_dp(m.number_points[i]))
        if m.kind == MetricKind.SUM:
            pb_int(body, 2, m.temporality)
            pb_varint(body, 3, UInt64(1) if m.is_monotonic else UInt64(0))
            pb_msg(o, 7, body)
        else:
            pb_msg(o, 5, body)
    pb_attrs(o, 12, m.metadata)
    return o^


def encode_metrics_request(groups: List[MetricGroup]) -> List[UInt8]:
    var out = List[UInt8]()
    for gi in range(len(groups)):
        ref g = groups[gi]
        var sm = List[UInt8]()
        pb_msg(sm, 1, encode_scope(g.scope))
        for i in range(len(g.metrics)):
            pb_msg(sm, 2, encode_metric(g.metrics[i]))
        pb_string(sm, 3, g.scope.schema_url)
        var rm = List[UInt8]()
        pb_msg(rm, 1, encode_resource(g.resource))
        pb_msg(rm, 2, sm)
        pb_string(rm, 3, g.resource.schema_url)
        pb_msg(out, 1, rm)
    return out^


# ----------------------------------------------------------------- decoding


def _dec_exemplar(data: Span[UInt8, _], s: Int, e: Int) raises -> Exemplar:
    var x = Exemplar(time_unix_nano=0)
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 2 and wt == WT_I64:
            x.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 3 and wt == WT_I64:
            x.has_value = True
            x.is_int = False
            x.int_value = 0
            x.double_value = u2f(rd_fixed64(data, pos, e))
        elif f == 6 and wt == WT_I64:
            x.has_value = True
            x.is_int = True
            x.double_value = 0.0
            x.int_value = u2i(rd_fixed64(data, pos, e))
        elif f == 4 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            x.span_id = rd_bytes(data, a, b)
        elif f == 5 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            x.trace_id = rd_bytes(data, a, b)
        elif f == 7:
            decode_attr(data, pos, e, wt, x.filtered_attributes)
        else:
            rd_skip(data, pos, e, wt)
    return x^


def _exemplar_into(
    data: Span[UInt8, _],
    mut pos: Int,
    end: Int,
    wt: Int,
    mut xs: List[Exemplar],
) raises:
    if wt != WT_LEN:
        rd_skip(data, pos, end, wt)
        return
    var a = 0
    var b = 0
    rd_len(data, pos, end, a, b)
    xs.append(_dec_exemplar(data, a, b))


def _dec_number_dp(
    data: Span[UInt8, _], s: Int, e: Int
) raises -> NumberDataPoint:
    var p = NumberDataPoint(0.0)
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 2 and wt == WT_I64:
            p.start_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 3 and wt == WT_I64:
            p.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 4 and wt == WT_I64:
            p.is_int = False
            p.int_value = 0
            p.double_value = u2f(rd_fixed64(data, pos, e))
        elif f == 6 and wt == WT_I64:
            p.is_int = True
            p.double_value = 0.0
            p.int_value = u2i(rd_fixed64(data, pos, e))
        elif f == 5:
            _exemplar_into(data, pos, e, wt, p.exemplars)
        elif f == 7:
            decode_attr(data, pos, e, wt, p.attributes)
        elif f == 8 and wt == WT_VARINT:
            p.flags = UInt32(rd_varint(data, pos, e) & 0xFFFFFFFF)
        else:
            rd_skip(data, pos, e, wt)
    return p^


def _dec_hist_dp(
    data: Span[UInt8, _], s: Int, e: Int
) raises -> HistogramDataPoint:
    var p = HistogramDataPoint()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 2 and wt == WT_I64:
            p.start_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 3 and wt == WT_I64:
            p.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 4 and wt == WT_I64:
            p.count = rd_fixed64(data, pos, e)
        elif f == 5 and wt == WT_I64:
            p.sum = u2f(rd_fixed64(data, pos, e))
        elif f == 6 and (wt == WT_LEN or wt == WT_I64):
            rd_packed_fixed64(data, pos, e, wt, p.bucket_counts)
        elif f == 7 and (wt == WT_LEN or wt == WT_I64):
            rd_packed_double(data, pos, e, wt, p.explicit_bounds)
        elif f == 8:
            _exemplar_into(data, pos, e, wt, p.exemplars)
        elif f == 9:
            decode_attr(data, pos, e, wt, p.attributes)
        elif f == 10 and wt == WT_VARINT:
            p.flags = UInt32(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 11 and wt == WT_I64:
            p.has_min = True
            p.min = u2f(rd_fixed64(data, pos, e))
        elif f == 12 and wt == WT_I64:
            p.has_max = True
            p.max = u2f(rd_fixed64(data, pos, e))
        else:
            rd_skip(data, pos, e, wt)
    return p^


def _dec_buckets(
    data: Span[UInt8, _], s: Int, e: Int
) raises -> ExpHistogramBuckets:
    var b = ExpHistogramBuckets()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_VARINT:
            b.offset = unzigzag32(rd_varint(data, pos, e))
        elif f == 2 and (wt == WT_LEN or wt == WT_VARINT):
            rd_packed_varint(data, pos, e, wt, b.bucket_counts)
        else:
            rd_skip(data, pos, e, wt)
    return b^


def _dec_exp_dp(
    data: Span[UInt8, _], s: Int, e: Int
) raises -> ExpHistogramDataPoint:
    var p = ExpHistogramDataPoint()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1:
            decode_attr(data, pos, e, wt, p.attributes)
        elif f == 2 and wt == WT_I64:
            p.start_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 3 and wt == WT_I64:
            p.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 4 and wt == WT_I64:
            p.count = rd_fixed64(data, pos, e)
        elif f == 5 and wt == WT_I64:
            p.sum = u2f(rd_fixed64(data, pos, e))
        elif f == 6 and wt == WT_VARINT:
            p.scale = unzigzag32(rd_varint(data, pos, e))
        elif f == 7 and wt == WT_I64:
            p.zero_count = rd_fixed64(data, pos, e)
        elif f == 8 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            p.positive = _dec_buckets(data, a, b)
        elif f == 9 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            p.negative = _dec_buckets(data, a, b)
        elif f == 10 and wt == WT_VARINT:
            p.flags = UInt32(rd_varint(data, pos, e) & 0xFFFFFFFF)
        elif f == 11:
            _exemplar_into(data, pos, e, wt, p.exemplars)
        elif f == 12 and wt == WT_I64:
            p.has_min = True
            p.min = u2f(rd_fixed64(data, pos, e))
        elif f == 13 and wt == WT_I64:
            p.has_max = True
            p.max = u2f(rd_fixed64(data, pos, e))
        elif f == 14 and wt == WT_I64:
            p.zero_threshold = u2f(rd_fixed64(data, pos, e))
        else:
            rd_skip(data, pos, e, wt)
    return p^


def _dec_quantile(
    data: Span[UInt8, _], s: Int, e: Int
) raises -> ValueAtQuantile:
    var q = ValueAtQuantile(0.0, 0.0)
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_I64:
            q.quantile = u2f(rd_fixed64(data, pos, e))
        elif f == 2 and wt == WT_I64:
            q.value = u2f(rd_fixed64(data, pos, e))
        else:
            rd_skip(data, pos, e, wt)
    return q^


def _dec_summary_dp(
    data: Span[UInt8, _], s: Int, e: Int
) raises -> SummaryDataPoint:
    var p = SummaryDataPoint()
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 2 and wt == WT_I64:
            p.start_time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 3 and wt == WT_I64:
            p.time_unix_nano = rd_fixed64(data, pos, e)
        elif f == 4 and wt == WT_I64:
            p.count = rd_fixed64(data, pos, e)
        elif f == 5 and wt == WT_I64:
            p.sum = u2f(rd_fixed64(data, pos, e))
        elif f == 6 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            p.quantiles.append(_dec_quantile(data, a, b))
        elif f == 7:
            decode_attr(data, pos, e, wt, p.attributes)
        elif f == 8 and wt == WT_VARINT:
            p.flags = UInt32(rd_varint(data, pos, e) & 0xFFFFFFFF)
        else:
            rd_skip(data, pos, e, wt)
    return p^


def _dec_data(
    data: Span[UInt8, _], s: Int, e: Int, kind: Int, mut m: Metric
) raises:
    """Gauge / Sum / Histogram / ExponentialHistogram / Summary body."""
    m.kind = kind
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            if kind == MetricKind.HISTOGRAM:
                m.histogram_points.append(_dec_hist_dp(data, a, b))
            elif kind == MetricKind.EXP_HISTOGRAM:
                m.exp_histogram_points.append(_dec_exp_dp(data, a, b))
            elif kind == MetricKind.SUMMARY:
                m.summary_points.append(_dec_summary_dp(data, a, b))
            else:
                m.number_points.append(_dec_number_dp(data, a, b))
        elif f == 2 and wt == WT_VARINT and kind != MetricKind.SUMMARY:
            m.temporality = u2i32(rd_varint(data, pos, e))
        elif f == 3 and wt == WT_VARINT and kind == MetricKind.SUM:
            m.is_monotonic = rd_varint(data, pos, e) != 0
        else:
            rd_skip(data, pos, e, wt)


def decode_metric(data: Span[UInt8, _], s: Int, e: Int) raises -> Metric:
    var m = Metric("", MetricKind.GAUGE, 0, False)
    var pos = s
    while pos < e:
        var f = 0
        var wt = 0
        rd_tag(data, pos, e, f, wt)
        if f == 1 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            m.name = rd_string(data, a, b)
        elif f == 2 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            m.description = rd_string(data, a, b)
        elif f == 3 and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            m.unit = rd_string(data, a, b)
        elif (f == 5 or f == 7 or f == 9 or f == 10 or f == 11) and wt == WT_LEN:
            var a = 0
            var b = 0
            rd_len(data, pos, e, a, b)
            # a repeated oneof member replaces the previous data (last wins)
            m.number_points = List[NumberDataPoint]()
            m.histogram_points = List[HistogramDataPoint]()
            m.exp_histogram_points = List[ExpHistogramDataPoint]()
            m.summary_points = List[SummaryDataPoint]()
            m.temporality = 0
            m.is_monotonic = False
            var kind = MetricKind.GAUGE
            if f == 7:
                kind = MetricKind.SUM
            elif f == 9:
                kind = MetricKind.HISTOGRAM
            elif f == 10:
                kind = MetricKind.EXP_HISTOGRAM
            elif f == 11:
                kind = MetricKind.SUMMARY
            _dec_data(data, a, b, kind, m)
        elif f == 12:
            decode_attr(data, pos, e, wt, m.metadata)
        else:
            rd_skip(data, pos, e, wt)
    return m^


def decode_metrics_request(data: Span[UInt8, _]) raises -> List[MetricGroup]:
    """Parse an ExportMetricsServiceRequest (or MetricsData). Raises on
    malformed input."""
    check_request_size(data)
    var groups = List[MetricGroup]()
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
            _decode_resource_metrics(data, a, b, groups)
        else:
            rd_skip(data, pos, end, wt)
    return groups^


def _decode_resource_metrics(
    data: Span[UInt8, _], s: Int, e: Int, mut groups: List[MetricGroup]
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
        var metrics = List[Metric]()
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
                metrics.append(decode_metric(data, a, b))
            elif f == 3 and wt == WT_LEN:
                var a = 0
                var b = 0
                rd_len(data, p, pe, a, b)
                sc.schema_url = rd_string(data, a, b)
            else:
                rd_skip(data, p, pe, wt)
        var g = MetricGroup(res, sc)
        g.metrics = metrics^
        groups.append(g^)


def encode_metrics_response(rejected: Int = 0, error_message: String = "") -> List[UInt8]:
    """ExportMetricsServiceResponse; `rejected` = rejected_data_points."""
    return encode_export_response(rejected, error_message)


def decode_metrics_response(data: Span[UInt8, _]) raises -> ExportResponse:
    return decode_export_response(data)
