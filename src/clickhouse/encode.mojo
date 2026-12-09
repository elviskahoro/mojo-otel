"""JSONEachRow row encoders for the ClickStack / contrib `clickhouse` exporter
layout (CH-ENC-*).

Value conventions follow the contrib exporter: attributes are flattened to
Map(String, String) using pdata's `AsString`; ids are lowercase hex; times are
DateTime64(9) strings `"<sec>.<nanos>"` (logs, spans) or whole seconds
(DateTime metrics columns).
"""

from mojo_otel.otlp.json import _b64, _hex, json_string
from mojo_otel.sdk.metrics import (
    ExpHistogramDataPoint,
    Exemplar,
    HistogramDataPoint,
    NumberDataPoint,
    SummaryDataPoint,
)
from mojo_otel.sdk.trace import Span as SpanData, SpanKind, StatusCode
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord


def _digits_exp(x: Float64) -> Tuple[String, Int]:
    """Shortest round-trip decimal digits of |x| (finite, non-zero) and the
    position of the decimal point relative to the first digit (value =
    0.DIGITS * 10^point)."""
    var s = String(abs(x))
    var exp10 = 0
    var e = s.find("e")
    if e:
        var ex_text = String(s[byte = e.value() + 1 :])
        var mant = String(s[byte = : e.value()])
        try:
            exp10 = Int(atol(ex_text))
        except:
            exp10 = 0
        s = mant^
    var dot = s.find(".")
    var int_part = s if not dot else String(s[byte = : dot.value()])
    var frac = String("") if not dot else String(s[byte = dot.value() + 1 :])
    var all_digits = int_part + frac
    var point = int_part.byte_length() + exp10
    var bytes = all_digits.as_bytes()
    var lead = 0
    while lead < len(bytes) and bytes[lead] == 48:
        lead += 1
    point -= lead
    var end = len(bytes)
    while end > lead and bytes[end - 1] == 48:
        end -= 1
    return (String(all_digits[byte=lead:end]), point)


def _is_nan(x: Float64) -> Bool:
    return x != x


def _is_inf(x: Float64) -> Bool:
    return x - x != 0.0 and x == x


def format_float_f(x: Float64) -> String:
    """Go `strconv.FormatFloat(x, 'f', -1, 64)` (pdata AsString for doubles)."""
    if _is_nan(x):
        return "NaN"
    if _is_inf(x):
        return "+Inf" if x > 0 else "-Inf"
    if x == 0.0:
        return "0"
    var de = _digits_exp(x)
    var d = de[0]
    var p = de[1]
    var out = String("-") if x < 0 else String("")
    if p <= 0:
        out += "0." + String("0") * (-p) + d
    elif p >= d.byte_length():
        out += d + String("0") * (p - d.byte_length())
    else:
        out += String(d[byte=:p]) + "." + String(d[byte=p:])
    return out^


def format_float_go_json(x: Float64) -> String:
    """Go `encoding/json` float64 formatting ('f', or 'e' for exp < -6 or >= 21)."""
    if x == 0.0:
        return "0"
    var de = _digits_exp(x)
    var d = de[0]
    var x10 = de[1] - 1
    if x10 < -6 or x10 >= 21:
        var out = String("-") if x < 0 else String("")
        out += String(d[byte=0:1])
        if d.byte_length() > 1:
            out += "." + String(d[byte=1:])
        out += "e"
        if x10 < 0:
            out += "-"
            x10 = -x10
        else:
            out += "+"
        if x10 < 10:
            out += "0"
        out += String(x10)
        # Go trims e-07 -> e-7 (only for negative exponents).
        if out.find("e-0"):
            var i = out.find("e-0").value()
            out = String(out[byte=:i]) + "e-" + String(out[byte = i + 3 :])
        return out^
    return format_float_f(x)


def json_float(x: Float64) -> String:
    """A ClickHouse-readable JSON number for a Float64 column."""
    if _is_nan(x):
        return '"nan"'
    if _is_inf(x):
        return '"inf"' if x > 0 else '"-inf"'
    return String(x)


def go_json_string(s: String) -> String:
    """`encoding/json` string quoting without HTML escaping (as pdata/contrib do);
    U+2028/9 are escaped."""
    var digits = "0123456789abcdef"
    var b = s.as_bytes()
    var n = len(b)
    var out = List[UInt8](capacity=n + 2)
    out.append(34)
    var plain = True
    for q in b:
        if q < 32 or q == 34 or q == 92 or q == 0xE2:
            plain = False
            break
    if plain:  # BENCH-056: nothing to escape: one bulk copy
        out.extend(b)
        out.append(34)
        return String(unsafe_from_utf8=Span(out))
    var i = 0
    while i < n:
        var c = b[i]
        if c == 34 or c == 92:
            out.append(92)
            out.append(c)
        elif c == 10:
            out.append(92)
            out.append(110)
        elif c == 13:
            out.append(92)
            out.append(114)
        elif c == 9:
            out.append(92)
            out.append(116)
        elif c < 32:
            for q in "\\u00".as_bytes():
                out.append(q)
            out.append(digits.as_bytes()[Int(c >> 4)])
            out.append(digits.as_bytes()[Int(c & 15)])
        elif (
            c == 0xE2
            and i + 2 < n
            and b[i + 1] == 0x80
            and (b[i + 2] == 0xA8 or b[i + 2] == 0xA9)
        ):
            for q in ("\\u2028" if b[i + 2] == 0xA8 else "\\u2029").as_bytes():
                out.append(q)
            i += 2
        else:
            out.append(c)
        i += 1
    out.append(34)
    return String(
        unsafe_from_utf8=Span(out)
    )  # input was valid UTF-8; escapes are ASCII


def _go_json(v: AnyValue, mut out: String):
    """pdata `AsRaw` marshalled with Go's encoding/json (map keys sorted)."""
    var k = v.kind
    if k == AnyValue.EMPTY:
        out += "null"
    elif k == AnyValue.STR:
        out += go_json_string(v.s)
    elif k == AnyValue.BOOL:
        out += "true" if v.i != 0 else "false"
    elif k == AnyValue.INT:
        out += String(v.i)
    elif k == AnyValue.DOUBLE:
        if _is_nan(v.d) or _is_inf(v.d):
            out += "null"
        else:
            out += format_float_go_json(v.d)
    elif k == AnyValue.BYTES:
        out += '"' + _b64(v.b) + '"'
    elif k == AnyValue.ARRAY:
        out += "["
        for i in range(len(v.items)):
            if i > 0:
                out += ","
            _go_json(v.items[i][], out)
        out += "]"
    else:
        # MAP: sorted keys, later duplicates win.
        var keys = List[String]()
        var idx = List[Int]()
        for i in range(len(v.keys)):
            var found = -1
            for j in range(len(keys)):
                if keys[j] == v.keys[i]:
                    found = j
            if found >= 0:
                idx[found] = i
            else:
                keys.append(v.keys[i])
                idx.append(i)
        var order = List[Int]()
        for i in range(len(keys)):
            order.append(i)
        # insertion sort by key bytes
        for i in range(1, len(order)):
            var cur = order[i]
            var j = i - 1
            while j >= 0 and keys[order[j]] > keys[cur]:
                order[j + 1] = order[j]
                j -= 1
            order[j + 1] = cur
        out += "{"
        for n in range(len(order)):
            if n > 0:
                out += ","
            out += go_json_string(keys[order[n]]) + ":"
            _go_json(v.items[idx[order[n]]][], out)
        out += "}"


def any_to_string(v: AnyValue) -> String:
    """pdata `Value.AsString()`."""
    var k = v.kind
    if k == AnyValue.STR:
        return v.s
    if k == AnyValue.BOOL:
        return "true" if v.i != 0 else "false"
    if k == AnyValue.INT:
        return String(v.i)
    if k == AnyValue.DOUBLE:
        return format_float_go_json(v.d) if not (
            _is_nan(v.d) or _is_inf(v.d)
        ) else format_float_f(v.d)
    if k == AnyValue.BYTES:
        return _b64(v.b)
    if k == AnyValue.EMPTY:
        return ""
    var out = String()
    _go_json(v, out)
    return out^


def attrs_json(kvs: List[KeyValue]) -> String:
    """A Map(String, String) JSON object; later duplicate keys replace earlier."""
    var keys = List[String]()
    var vals = List[String]()
    for i in range(len(kvs)):
        var found = -1
        for j in range(len(keys)):
            if keys[j] == kvs[i].key:
                found = j
                break
        var sv = any_to_string(kvs[i].value)
        if found >= 0:
            vals[found] = sv^
        else:
            keys.append(kvs[i].key)
            vals.append(sv^)
    # contrib's orderedmap iterates in key order; match it byte for byte.
    var order = List[Int]()
    for i in range(len(keys)):
        order.append(i)
    for i in range(1, len(order)):
        var cur = order[i]
        var j = i - 1
        while j >= 0 and keys[order[j]] > keys[cur]:
            order[j + 1] = order[j]
            j -= 1
        order[j + 1] = cur
    var out = String("{")
    for n in range(len(order)):
        if n > 0:
            out += ","
        out += json_string(keys[order[n]]) + ":" + json_string(vals[order[n]])
    out += "}"
    return out^


def service_name(res_attrs: List[KeyValue]) -> String:
    """`service.name` as a string (last duplicate wins), else empty."""
    var out = String()
    for i in range(len(res_attrs)):
        if res_attrs[i].key == "service.name":
            out = any_to_string(res_attrs[i].value)
    return out^


def _all_zero(b: List[UInt8]) -> Bool:
    for x in b:
        if x != 0:
            return False
    return True


def hex_or_empty(b: List[UInt8]) -> String:
    """Lowercase hex of an id, empty when unset or all zero (traceutil)."""
    if len(b) == 0 or _all_zero(b):
        return ""
    return _hex(b)


def hex_fixed(b: List[UInt8], n: Int) -> String:
    """Hex of an id padded/truncated to n bytes (exemplars: zeros if unset)."""
    var padded = List[UInt8]()
    for i in range(n):
        padded.append(b[i] if i < len(b) else UInt8(0))
    return _hex(padded)


def dt64(ns: UInt64) -> String:
    """Quoted DateTime64(9) text: seconds.nanoseconds (timezone independent)."""
    var sec = ns // UInt64(1_000_000_000)
    var frac = String(ns % UInt64(1_000_000_000))
    return '"' + String(sec) + "." + String("0") * (9 - frac.byte_length()) + frac + '"'


def dt_secs(ns: UInt64) -> String:
    """DateTime column value: whole Unix seconds."""
    return String(ns // UInt64(1_000_000_000))


def span_kind_name(k: Int) -> String:
    if k == SpanKind.INTERNAL:
        return "Internal"
    if k == SpanKind.SERVER:
        return "Server"
    if k == SpanKind.CLIENT:
        return "Client"
    if k == SpanKind.PRODUCER:
        return "Producer"
    if k == SpanKind.CONSUMER:
        return "Consumer"
    return "Unspecified"


def status_code_name(c: Int) -> String:
    if c == StatusCode.OK:
        return "Ok"
    if c == StatusCode.ERROR:
        return "Error"
    return "Unset"


struct GroupCtx(Copyable, Movable):
    """Pre-rendered per-(resource, scope) JSON fragments."""

    var service: String  # quoted
    var res_attrs: String
    var res_url: String  # quoted
    var scope_name: String  # quoted
    var scope_version: String  # quoted
    var scope_attrs: String
    var scope_url: String  # quoted
    var scope_dropped: Int

    def __init__(
        out self,
        res_attrs: List[KeyValue],
        res_schema_url: String,
        scope_name: String,
        scope_version: String,
        scope_attributes: List[KeyValue],
        scope_schema_url: String,
        scope_dropped: Int,
    ):
        self.service = json_string(service_name(res_attrs))
        self.res_attrs = attrs_json(res_attrs)
        self.res_url = json_string(res_schema_url)
        self.scope_name = json_string(scope_name)
        self.scope_version = json_string(scope_version)
        self.scope_attrs = attrs_json(scope_attributes)
        self.scope_url = json_string(scope_schema_url)
        self.scope_dropped = scope_dropped


def log_row(c: GroupCtx, r: LogRecord) -> String:
    var ts = r.time_unix_nano
    if ts == 0:
        ts = r.observed_time_unix_nano
    var o = String('{"Timestamp":') + dt64(ts)
    o += ',"TraceId":"' + hex_or_empty(r.trace_id) + '"'
    o += ',"SpanId":"' + hex_or_empty(r.span_id) + '"'
    o += ',"TraceFlags":' + String(Int(r.flags) & 255)
    o += ',"SeverityText":' + json_string(r.severity_text)
    o += ',"SeverityNumber":' + String(r.severity_number & 255)
    o += ',"ServiceName":' + c.service
    o += ',"Body":' + json_string(any_to_string(r.body_any()))
    o += ',"ResourceSchemaUrl":' + c.res_url
    o += ',"ResourceAttributes":' + c.res_attrs
    o += ',"ScopeSchemaUrl":' + c.scope_url
    o += ',"ScopeName":' + c.scope_name
    o += ',"ScopeVersion":' + c.scope_version
    o += ',"ScopeAttributes":' + c.scope_attrs
    o += ',"LogAttributes":' + attrs_json(r.attributes)
    o += ',"EventName":' + json_string(r.event_name)
    o += "}\n"
    return o^


def span_row(c: GroupCtx, s: SpanData) -> String:
    var dur = s.end_time_unix_nano - s.start_time_unix_nano  # wraps like Go
    var o = String('{"Timestamp":') + dt64(s.start_time_unix_nano)
    o += ',"TraceId":"' + hex_or_empty(s.trace_id) + '"'
    o += ',"SpanId":"' + hex_or_empty(s.span_id) + '"'
    o += ',"ParentSpanId":"' + hex_or_empty(s.parent_span_id) + '"'
    o += ',"TraceState":' + json_string(s.trace_state)
    o += ',"SpanName":' + json_string(s.name)
    o += ',"SpanKind":"' + span_kind_name(s.kind) + '"'
    o += ',"ServiceName":' + c.service
    o += ',"ResourceAttributes":' + c.res_attrs
    o += ',"ScopeName":' + c.scope_name
    o += ',"ScopeVersion":' + c.scope_version
    o += ',"ScopeAttributes":' + c.scope_attrs
    o += ',"SpanAttributes":' + attrs_json(s.attributes)
    o += ',"Duration":' + String(dur)
    o += ',"StatusCode":"' + status_code_name(s.status.code) + '"'
    o += ',"StatusMessage":' + json_string(s.status.message)
    var ets = String("[")
    var enm = String("[")
    var eat = String("[")
    for i in range(len(s.events)):
        if i > 0:
            ets += ","
            enm += ","
            eat += ","
        ets += dt64(s.events[i].time_unix_nano)
        enm += json_string(s.events[i].name)
        eat += attrs_json(s.events[i].attributes)
    o += ',"Events.Timestamp":' + ets + "]"
    o += ',"Events.Name":' + enm + "]"
    o += ',"Events.Attributes":' + eat + "]"
    var lt = String("[")
    var ls = String("[")
    var lst = String("[")
    var la = String("[")
    for i in range(len(s.links)):
        if i > 0:
            lt += ","
            ls += ","
            lst += ","
            la += ","
        lt += '"' + hex_or_empty(s.links[i].trace_id) + '"'
        ls += '"' + hex_or_empty(s.links[i].span_id) + '"'
        lst += json_string(s.links[i].trace_state)
        la += attrs_json(s.links[i].attributes)
    o += ',"Links.TraceId":' + lt + "]"
    o += ',"Links.SpanId":' + ls + "]"
    o += ',"Links.TraceState":' + lst + "]"
    o += ',"Links.Attributes":' + la + "]"
    o += "}\n"
    return o^


def _u64_array(xs: List[UInt64]) -> String:
    var o = String("[")
    for i in range(len(xs)):
        if i > 0:
            o += ","
        o += String(xs[i])
    return o + "]"


def _f64_array(xs: List[Float64]) -> String:
    var o = String("[")
    for i in range(len(xs)):
        if i > 0:
            o += ","
        o += json_float(xs[i])
    return o + "]"


def _exemplar_value(e: Exemplar) -> Float64:
    if not e.has_value:
        return 0.0
    if e.is_int:
        return Float64(e.int_value)
    return e.double_value


def _exemplars(es: List[Exemplar]) -> String:
    """The five flat `Exemplars.*` columns as `"Exemplars.X":[..]` members."""
    var fa = String("[")
    var tu = String("[")
    var vl = String("[")
    var sp = String("[")
    var tr = String("[")
    for i in range(len(es)):
        if i > 0:
            fa += ","
            tu += ","
            vl += ","
            sp += ","
            tr += ","
        fa += attrs_json(es[i].filtered_attributes)
        tu += dt_secs(es[i].time_unix_nano)
        vl += json_float(_exemplar_value(es[i]))
        sp += '"' + hex_fixed(es[i].span_id, 8) + '"'
        tr += '"' + hex_fixed(es[i].trace_id, 16) + '"'
    var o = String(',"Exemplars.FilteredAttributes":') + fa + "]"
    o += ',"Exemplars.TimeUnix":' + tu + "]"
    o += ',"Exemplars.Value":' + vl + "]"
    o += ',"Exemplars.SpanId":' + sp + "]"
    o += ',"Exemplars.TraceId":' + tr + "]"
    return o^


def _metric_head(
    c: GroupCtx,
    name: String,
    description: String,
    unit: String,
    attrs: List[KeyValue],
    start_ns: UInt64,
    time_ns: UInt64,
) -> String:
    var o = String('{"ResourceAttributes":') + c.res_attrs
    o += ',"ResourceSchemaUrl":' + c.res_url
    o += ',"ScopeName":' + c.scope_name
    o += ',"ScopeVersion":' + c.scope_version
    o += ',"ScopeAttributes":' + c.scope_attrs
    o += ',"ScopeDroppedAttrCount":' + String(c.scope_dropped)
    o += ',"ScopeSchemaUrl":' + c.scope_url
    o += ',"ServiceName":' + c.service
    o += ',"MetricName":' + json_string(name)
    o += ',"MetricDescription":' + json_string(description)
    o += ',"MetricUnit":' + json_string(unit)
    o += ',"Attributes":' + attrs_json(attrs)
    o += ',"StartTimeUnix":' + dt_secs(start_ns)
    o += ',"TimeUnix":' + dt_secs(time_ns)
    return o^


def _number_value(p: NumberDataPoint) -> Float64:
    return Float64(p.int_value) if p.is_int else p.double_value


def number_row(
    c: GroupCtx,
    name: String,
    description: String,
    unit: String,
    p: NumberDataPoint,
    is_sum: Bool,
    temporality: Int,
    monotonic: Bool,
) -> String:
    var o = _metric_head(
        c,
        name,
        description,
        unit,
        p.attributes,
        p.start_time_unix_nano,
        p.time_unix_nano,
    )
    o += ',"Value":' + json_float(_number_value(p))
    o += ',"Flags":' + String(Int(p.flags))
    o += _exemplars(p.exemplars)
    if is_sum:
        o += ',"AggregationTemporality":' + String(temporality)
        o += ',"IsMonotonic":' + ("true" if monotonic else "false")
    o += "}\n"
    return o^


def histogram_row(
    c: GroupCtx,
    name: String,
    description: String,
    unit: String,
    p: HistogramDataPoint,
    temporality: Int,
) -> String:
    var o = _metric_head(
        c,
        name,
        description,
        unit,
        p.attributes,
        p.start_time_unix_nano,
        p.time_unix_nano,
    )
    o += ',"Count":' + String(p.count)
    o += ',"Sum":' + json_float(p.sum)
    o += ',"BucketCounts":' + _u64_array(p.bucket_counts)
    o += ',"ExplicitBounds":' + _f64_array(p.explicit_bounds)
    o += _exemplars(p.exemplars)
    o += ',"Flags":' + String(Int(p.flags))
    o += ',"Min":' + json_float(p.min if p.has_min else 0.0)
    o += ',"Max":' + json_float(p.max if p.has_max else 0.0)
    o += ',"AggregationTemporality":' + String(temporality)
    o += "}\n"
    return o^


def exp_histogram_row(
    c: GroupCtx,
    name: String,
    description: String,
    unit: String,
    p: ExpHistogramDataPoint,
    temporality: Int,
) -> String:
    var o = _metric_head(
        c,
        name,
        description,
        unit,
        p.attributes,
        p.start_time_unix_nano,
        p.time_unix_nano,
    )
    o += ',"Count":' + String(p.count)
    o += ',"Sum":' + json_float(p.sum)
    o += ',"Scale":' + String(p.scale)
    o += ',"ZeroCount":' + String(p.zero_count)
    o += ',"PositiveOffset":' + String(p.positive.offset)
    o += ',"PositiveBucketCounts":' + _u64_array(p.positive.bucket_counts)
    o += ',"NegativeOffset":' + String(p.negative.offset)
    o += ',"NegativeBucketCounts":' + _u64_array(p.negative.bucket_counts)
    o += _exemplars(p.exemplars)
    o += ',"Flags":' + String(Int(p.flags))
    o += ',"Min":' + json_float(p.min if p.has_min else 0.0)
    o += ',"Max":' + json_float(p.max if p.has_max else 0.0)
    o += ',"AggregationTemporality":' + String(temporality)
    o += "}\n"
    return o^


def summary_row(
    c: GroupCtx,
    name: String,
    description: String,
    unit: String,
    p: SummaryDataPoint,
) -> String:
    var o = _metric_head(
        c,
        name,
        description,
        unit,
        p.attributes,
        p.start_time_unix_nano,
        p.time_unix_nano,
    )
    o += ',"Count":' + String(p.count)
    o += ',"Sum":' + json_float(p.sum)
    var q = String("[")
    var v = String("[")
    for i in range(len(p.quantiles)):
        if i > 0:
            q += ","
            v += ","
        q += json_float(p.quantiles[i].quantile)
        v += json_float(p.quantiles[i].value)
    o += ',"ValueAtQuantiles.Quantile":' + q + "]"
    o += ',"ValueAtQuantiles.Value":' + v + "]"
    o += ',"Flags":' + String(Int(p.flags))
    o += "}\n"
    return o^
