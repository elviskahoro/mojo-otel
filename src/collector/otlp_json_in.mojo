"""OTLP/JSON request decoding for the `otlp` HTTP receiver (COL-092):
ExportLogsServiceRequest, ExportTraceServiceRequest and
ExportMetricsServiceRequest (gauge, sum, histogram, exponentialHistogram,
summary, with exemplars, flags, min/max and metric metadata) from a JSON
document into the SDK groups.

Follows the OTLP/JSON mapping: lowerCamelCase names, 64-bit integers as
decimal strings or numbers, ids as hex, bytes as base64, enums as numbers or
names."""

from mojo_otel.collector.ottl import _severity_const
from mojo_otel.collector.util import from_bytes, starts_with, sub
from mojo_otel.collector.yaml import Node, parse_float, parse_json
from std.math import inf, nan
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
    Temporality,
    ValueAtQuantile,
)
from mojo_otel.sdk.trace import Span, SpanEvent, SpanGroup, SpanLink
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    LogRecord,
    Resource,
    Scope,
    norm_id,
)


def _u64(n: Node) raises -> UInt64:
    if n.is_null():
        return 0
    if not n.is_scalar():
        raise Error("json: expected a number")
    var v = UInt64(0)
    var seen = False
    for c in n.text.as_bytes():
        if c < 48 or c > 57:
            var f = parse_float(n.text)
            if f:
                return UInt64(Int(f.value()))
            raise Error("json: bad integer '" + n.text + "'")
        v = v * 10 + UInt64(c - 48)
        seen = True
    if not seen:
        return 0
    return v


def _i(n: Node) raises -> Int:
    if n.is_null():
        return 0
    if n.is_scalar() and starts_with(n.text, "-"):
        return -Int(_u64(Node(Node.SCALAR, sub(n.text, 1, n.text.byte_length()))))
    return Int(_u64(n))


def _f(n: Node) raises -> Float64:
    if n.is_null():
        return 0.0  # the Collector's JSON omits zero doubles (e.g. quantile 0)
    if n.text == "NaN":
        return nan[DType.float64]()
    if n.text == "Infinity":
        return inf[DType.float64]()
    if n.text == "-Infinity":
        return -inf[DType.float64]()
    # `parse_float` accumulates digit by digit and is off by an ulp for many
    # decimals; a correctly rounded conversion keeps doubles bit exact.
    if not parse_float(n.text):
        raise Error("json: bad number '" + n.text + "'")
    return Float64(n.text)


def _hex(n: Node) raises -> List[UInt8]:
    var out = List[UInt8]()
    if n.is_null():
        return out^
    var b = n.text.as_bytes()
    if len(b) % 2 != 0:
        raise Error("json: odd-length hex id")
    var i = 0
    while i + 1 < len(b):
        var v = 0
        for k in range(2):
            var c = Int(b[i + k])
            if c >= 48 and c <= 57:
                v = v * 16 + c - 48
            elif c >= 97 and c <= 102:
                v = v * 16 + c - 87
            elif c >= 65 and c <= 70:
                v = v * 16 + c - 55
            else:
                raise Error("json: bad hex id")
        out.append(UInt8(v))
        i += 2
    return norm_id(out)  # all-zero id == absent (as in the Collector)


def _b64(s: String) raises -> List[UInt8]:
    var out = List[UInt8]()
    var acc = 0
    var bits = 0
    for c in s.as_bytes():
        var v = -1
        if c >= 65 and c <= 90:
            v = Int(c) - 65
        elif c >= 97 and c <= 122:
            v = Int(c) - 71
        elif c >= 48 and c <= 57:
            v = Int(c) + 4
        elif c == 43 or c == 45:
            v = 62
        elif c == 47 or c == 95:
            v = 63
        elif c == 61:
            break
        else:
            raise Error("json: bad base64")
        acc = (acc << 6) | v
        bits += 6
        if bits >= 8:
            bits -= 8
            out.append(UInt8((acc >> bits) & 0xFF))
    return out^


def any_value(n: Node) raises -> AnyValue:
    if not n.is_map() or len(n.keys) == 0:
        return AnyValue.empty()
    var k = n.keys[0]
    var v = n.at(0)
    if k == "stringValue":
        return AnyValue(v.text)
    if k == "boolValue":
        return AnyValue(v.text == "true")
    if k == "intValue":
        return AnyValue(_i(v))
    if k == "doubleValue":
        return AnyValue(_f(v))
    if k == "bytesValue":
        return AnyValue(_b64(v.text))
    if k == "arrayValue":
        var a = AnyValue.array()
        var vals = v.get("values")
        for i in range(vals.size()):
            a.append(any_value(vals.at(i)))
        return a^
    if k == "kvlistValue":
        var m = AnyValue.map()
        var vals = v.get("values")
        for i in range(vals.size()):
            m.put(vals.at(i).str_("key"), any_value(vals.at(i).get("value")))
        return m^
    raise Error("json: unknown AnyValue field '" + k + "'")


def attrs(n: Node) raises -> List[KeyValue]:
    var out = List[KeyValue]()
    for i in range(n.size()):
        out.append(KeyValue(n.at(i).str_("key"), any_value(n.at(i).get("value"))))
    return out^


def _resource(n: Node) raises -> Resource:
    var r = Resource()
    var rn = n.get("resource")
    r.attributes = attrs(rn.get("attributes"))
    r.dropped_attributes_count = _i(rn.get("droppedAttributesCount"))
    r.schema_url = n.str_("schemaUrl")
    return r^


def _scope(n: Node) raises -> Scope:
    var sn = n.get("scope")
    var s = Scope(sn.str_("name"), sn.str_("version"))
    s.attributes = attrs(sn.get("attributes"))
    s.dropped_attributes_count = _i(sn.get("droppedAttributesCount"))
    s.schema_url = n.str_("schemaUrl")
    return s^


def _enum(n: Node, prefix: String) raises -> Int:
    """An enum given as a number or as its (prefixed) name."""
    if n.is_null():
        return 0
    if n.quoted and not (
        n.text.byte_length() > 0
        and n.text.as_bytes()[0] >= 48
        and n.text.as_bytes()[0] <= 57
    ):
        var name = n.text
        if starts_with(name, prefix):
            name = sub(name, prefix.byte_length(), name.byte_length())
        return _severity_const(name) if prefix == "SEVERITY_NUMBER_" else _named(name)
    return _i(n)


def _named(name: String) -> Int:
    if name == "UNSET" or name == "UNSPECIFIED":
        return 0
    if name == "OK" or name == "INTERNAL" or name == "DELTA":
        return 1
    if name == "ERROR" or name == "SERVER" or name == "CUMULATIVE":
        return 2
    if name == "CLIENT":
        return 3
    if name == "PRODUCER":
        return 4
    if name == "CONSUMER":
        return 5
    return 0


def decode_logs_json(text: String) raises -> List[LogGroup]:
    var root = parse_json(text)
    var out = List[LogGroup]()
    var rls = root.get("resourceLogs")
    for i in range(rls.size()):
        var rl = rls.at(i)
        var res = _resource(rl)
        var sls = rl.get("scopeLogs")
        for j in range(sls.size()):
            var sl = sls.at(j)
            var g = LogGroup(res, _scope(sl))
            var lrs = sl.get("logRecords")
            for k in range(lrs.size()):
                var ln = lrs.at(k)
                var body = any_value(ln.get("body"))
                var r = LogRecord("")
                if body.kind == AnyValue.STR:
                    r.body = body.s
                elif body.kind != AnyValue.EMPTY or ln.has("body"):
                    r.set_body(body)
                r.time_unix_nano = _u64(ln.get("timeUnixNano"))
                r.observed_time_unix_nano = _u64(ln.get("observedTimeUnixNano"))
                r.severity_number = _enum(ln.get("severityNumber"), "SEVERITY_NUMBER_")
                r.severity_text = ln.str_("severityText")
                r.event_name = ln.str_("eventName")
                r.attributes = attrs(ln.get("attributes"))
                r.trace_id = _hex(ln.get("traceId"))
                r.span_id = _hex(ln.get("spanId"))
                r.flags = UInt32(_i(ln.get("flags")))
                r.dropped_attributes_count = _i(ln.get("droppedAttributesCount"))
                g.records.append(r^)
            out.append(g^)
    return out^


def decode_traces_json(text: String) raises -> List[SpanGroup]:
    var root = parse_json(text)
    var out = List[SpanGroup]()
    var rss = root.get("resourceSpans")
    for i in range(rss.size()):
        var rs = rss.at(i)
        var res = _resource(rs)
        var sss = rs.get("scopeSpans")
        for j in range(sss.size()):
            var ss = sss.at(j)
            var g = SpanGroup(res, _scope(ss))
            var sps = ss.get("spans")
            for k in range(sps.size()):
                var sn = sps.at(k)
                var s = Span(
                    sn.str_("name"),
                    _hex(sn.get("traceId")),
                    _hex(sn.get("spanId")),
                    _enum(sn.get("kind"), "SPAN_KIND_"),
                )
                s.parent_span_id = _hex(sn.get("parentSpanId"))
                s.trace_state = sn.str_("traceState")
                s.start_time_unix_nano = _u64(sn.get("startTimeUnixNano"))
                s.end_time_unix_nano = _u64(sn.get("endTimeUnixNano"))
                s.attributes = attrs(sn.get("attributes"))
                var evs = sn.get("events")
                for e in range(evs.size()):
                    var ev = SpanEvent(
                        evs.at(e).str_("name"), _u64(evs.at(e).get("timeUnixNano"))
                    )
                    ev.attributes = attrs(evs.at(e).get("attributes"))
                    ev.dropped_attributes_count = _i(
                        evs.at(e).get("droppedAttributesCount")
                    )
                    s.events.append(ev^)
                var lks = sn.get("links")
                for e in range(lks.size()):
                    var lk = SpanLink(
                        _hex(lks.at(e).get("traceId")), _hex(lks.at(e).get("spanId"))
                    )
                    lk.trace_state = lks.at(e).str_("traceState")
                    lk.attributes = attrs(lks.at(e).get("attributes"))
                    lk.dropped_attributes_count = _i(
                        lks.at(e).get("droppedAttributesCount")
                    )
                    lk.flags = UInt32(_i(lks.at(e).get("flags")))
                    s.links.append(lk^)
                var st = sn.get("status")
                s.status.code = _enum(st.get("code"), "STATUS_CODE_")
                s.status.message = st.str_("message")
                s.dropped_attributes_count = _i(sn.get("droppedAttributesCount"))
                s.dropped_events_count = _i(sn.get("droppedEventsCount"))
                s.dropped_links_count = _i(sn.get("droppedLinksCount"))
                s.flags = UInt32(_i(sn.get("flags")))
                g.spans.append(s^)
            out.append(g^)
    return out^


def _exemplars(n: Node) raises -> List[Exemplar]:
    var out = List[Exemplar]()
    for i in range(n.size()):
        var d = n.at(i)
        var e = Exemplar(time_unix_nano=_u64(d.get("timeUnixNano")))
        if d.has("asDouble"):
            e.has_value = True
            e.is_int = False
            e.double_value = _f(d.get("asDouble"))
        elif d.has("asInt"):
            e.has_value = True
            e.is_int = True
            e.int_value = _i(d.get("asInt"))
        e.trace_id = _hex(d.get("traceId"))
        e.span_id = _hex(d.get("spanId"))
        e.filtered_attributes = attrs(d.get("filteredAttributes"))
        out.append(e^)
    return out^


def _u64_list(n: Node) raises -> List[UInt64]:
    var out = List[UInt64]()
    for x in range(n.size()):
        out.append(_u64(n.at(x)))
    return out^


def _number_points(dps: Node, mut m: Metric) raises:
    for i in range(dps.size()):
        var d = dps.at(i)
        var p = NumberDataPoint(0, _u64(d.get("timeUnixNano")))
        if d.has("asDouble"):
            p.is_int = False
            p.double_value = _f(d.get("asDouble"))
        else:
            p.int_value = _i(d.get("asInt"))
        p.start_time_unix_nano = _u64(d.get("startTimeUnixNano"))
        p.attributes = attrs(d.get("attributes"))
        p.flags = UInt32(_i(d.get("flags")))
        p.exemplars = _exemplars(d.get("exemplars"))
        m.number_points.append(p^)


def _buckets(n: Node) raises -> ExpHistogramBuckets:
    var b = ExpHistogramBuckets()
    b.offset = _i(n.get("offset"))
    b.bucket_counts = _u64_list(n.get("bucketCounts"))
    return b^


def decode_metrics_json(text: String) raises -> List[MetricGroup]:
    var root = parse_json(text)
    var out = List[MetricGroup]()
    var rms = root.get("resourceMetrics")
    for i in range(rms.size()):
        var rm = rms.at(i)
        var res = _resource(rm)
        var sms = rm.get("scopeMetrics")
        for j in range(sms.size()):
            var sm = sms.at(j)
            var g = MetricGroup(res, _scope(sm))
            var ms = sm.get("metrics")
            for k in range(ms.size()):
                var mn = ms.at(k)
                var m = Metric(mn.str_("name"))
                m.description = mn.str_("description")
                m.unit = mn.str_("unit")
                m.metadata = attrs(mn.get("metadata"))
                if mn.has("gauge"):
                    m.kind = MetricKind.GAUGE
                    _number_points(mn.get("gauge").get("dataPoints"), m)
                elif mn.has("sum"):
                    var sn = mn.get("sum")
                    m.kind = MetricKind.SUM
                    m.temporality = _enum(
                        sn.get("aggregationTemporality"), "AGGREGATION_TEMPORALITY_"
                    )
                    m.is_monotonic = sn.get("isMonotonic").text == "true"
                    _number_points(sn.get("dataPoints"), m)
                elif mn.has("histogram"):
                    var hn = mn.get("histogram")
                    m.kind = MetricKind.HISTOGRAM
                    m.temporality = _enum(
                        hn.get("aggregationTemporality"), "AGGREGATION_TEMPORALITY_"
                    )
                    var dps = hn.get("dataPoints")
                    for e in range(dps.size()):
                        var d = dps.at(e)
                        var p = HistogramDataPoint(_u64(d.get("timeUnixNano")))
                        p.start_time_unix_nano = _u64(d.get("startTimeUnixNano"))
                        p.count = _u64(d.get("count"))
                        p.has_sum = d.has("sum")
                        if p.has_sum:
                            p.sum = _f(d.get("sum"))
                        p.bucket_counts = _u64_list(d.get("bucketCounts"))
                        var eb = d.get("explicitBounds")
                        for x in range(eb.size()):
                            p.explicit_bounds.append(_f(eb.at(x)))
                        if d.has("min"):
                            p.has_min = True
                            p.min = _f(d.get("min"))
                        if d.has("max"):
                            p.has_max = True
                            p.max = _f(d.get("max"))
                        p.attributes = attrs(d.get("attributes"))
                        p.flags = UInt32(_i(d.get("flags")))
                        p.exemplars = _exemplars(d.get("exemplars"))
                        m.histogram_points.append(p^)
                elif mn.has("exponentialHistogram"):
                    var hn = mn.get("exponentialHistogram")
                    m.kind = MetricKind.EXP_HISTOGRAM
                    m.temporality = _enum(
                        hn.get("aggregationTemporality"), "AGGREGATION_TEMPORALITY_"
                    )
                    var dps = hn.get("dataPoints")
                    for e in range(dps.size()):
                        var d = dps.at(e)
                        var p = ExpHistogramDataPoint(_u64(d.get("timeUnixNano")))
                        p.start_time_unix_nano = _u64(d.get("startTimeUnixNano"))
                        p.count = _u64(d.get("count"))
                        p.has_sum = d.has("sum")
                        if p.has_sum:
                            p.sum = _f(d.get("sum"))
                        p.scale = _i(d.get("scale"))
                        p.zero_count = _u64(d.get("zeroCount"))
                        if d.has("zeroThreshold"):
                            p.zero_threshold = _f(d.get("zeroThreshold"))
                        p.positive = _buckets(d.get("positive"))
                        p.negative = _buckets(d.get("negative"))
                        if d.has("min"):
                            p.has_min = True
                            p.min = _f(d.get("min"))
                        if d.has("max"):
                            p.has_max = True
                            p.max = _f(d.get("max"))
                        p.attributes = attrs(d.get("attributes"))
                        p.flags = UInt32(_i(d.get("flags")))
                        p.exemplars = _exemplars(d.get("exemplars"))
                        m.exp_histogram_points.append(p^)
                elif mn.has("summary"):
                    m.kind = MetricKind.SUMMARY
                    var dps = mn.get("summary").get("dataPoints")
                    for e in range(dps.size()):
                        var d = dps.at(e)
                        var p = SummaryDataPoint(_u64(d.get("timeUnixNano")))
                        p.start_time_unix_nano = _u64(d.get("startTimeUnixNano"))
                        p.count = _u64(d.get("count"))
                        if d.has("sum"):
                            p.sum = _f(d.get("sum"))
                        var qv = d.get("quantileValues")
                        for x in range(qv.size()):
                            p.quantiles.append(
                                ValueAtQuantile(
                                    _f(qv.at(x).get("quantile")),
                                    _f(qv.at(x).get("value")),
                                )
                            )
                        p.attributes = attrs(d.get("attributes"))
                        p.flags = UInt32(_i(d.get("flags")))
                        m.summary_points.append(p^)
                else:
                    raise Error(
                        "json: metric '"
                        + m.name
                        + "' has no gauge, sum, histogram, exponentialHistogram or"
                        " summary"
                    )
                g.metrics.append(m^)
            out.append(g^)
    return out^
