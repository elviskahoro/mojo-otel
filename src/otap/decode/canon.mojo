"""Canonical text form of SDK telemetry for comparing decoded OTAP data with
its source (OTAP-DEC-*).

OTAP does not keep the order of attributes, kvlist entries (the Collector's map
does not either), span events, span links or
exemplars, and the encoders drop some information (gauge / summary temporality
and monotonicity are not sent). An all-zero trace / span id is the same as an
absent one. The canonical form sorts those sets and normalises the rest, and every
record, span or metric becomes one line that includes its resource and scope,
so two telemetry sets are equal when `canon_*` returns equal sorted lists
(regrouping into different groups does not matter).
"""

from std.memory import bitcast

from mojo_otel.sdk.metrics import (
    Exemplar,
    ExpHistogramBuckets,
    Metric,
    MetricGroup,
    MetricKind,
)
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    Resource,
    Scope,
)


def sort_strings(mut l: List[String]):
    """Ascending merge sort."""
    var n = len(l)
    if n < 2:
        return
    var width = 1
    var src = l.copy()
    while width < n:
        var dst = List[String](capacity=n)
        var i = 0
        while i < n:
            var mid = min(i + width, n)
            var hi = min(i + 2 * width, n)
            var a = i
            var b = mid
            while a < mid and b < hi:
                if src[b] < src[a]:
                    dst.append(src[b])
                    b += 1
                else:
                    dst.append(src[a])
                    a += 1
            while a < mid:
                dst.append(src[a])
                a += 1
            while b < hi:
                dst.append(src[b])
                b += 1
            i += 2 * width
        src = dst^
        width *= 2
    l = src^


def hex(b: List[UInt8]) -> String:
    var out = String()
    for i in range(len(b)):
        var hi = Int(b[i]) >> 4
        var lo = Int(b[i]) & 15
        out += chr(48 + hi if hi < 10 else 87 + hi)
        out += chr(48 + lo if lo < 10 else 87 + lo)
    return out^


def idhex(b: List[UInt8]) -> String:
    """Hex of a trace / span id; an all-zero id is the same as an absent one
    (OTLP ids are fixed-size, and the Go encoder sends zeros for no id)."""
    for i in range(len(b)):
        if b[i] != 0:
            return hex(b)
    return String("")


def dbl(d: Float64) -> String:
    return "d" + String(Int(bitcast[DType.uint64](d)))


def dump_any(v: AnyValue) -> String:
    var k = v.kind
    if k == AnyValue.STR:
        return "s(" + String(v.s.byte_length()) + ":" + v.s + ")"
    if k == AnyValue.BOOL:
        return "b" + String(v.i)
    if k == AnyValue.INT:
        return "i" + String(v.i)
    if k == AnyValue.DOUBLE:
        return dbl(v.d)
    if k == AnyValue.BYTES:
        return "y(" + hex(v.b) + ")"
    if k == AnyValue.EMPTY:
        return "e"
    if k == AnyValue.ARRAY:
        var out = String("[")
        for i in range(len(v.items)):
            out += dump_any(v.items[i][]) + ","
        return out + "]"
    # kvlist: a set of entries (the Collector's map does not keep their order)
    var entries = List[String]()
    for i in range(len(v.items)):
        entries.append(
            "("
            + String(v.keys[i].byte_length())
            + ":"
            + v.keys[i]
            + ")="
            + dump_any(v.items[i][])
            + ","
        )
    sort_strings(entries)
    var out = String("{")
    for i in range(len(entries)):
        out += entries[i]
    return out + "}"


def dump_attrs(kvs: List[KeyValue]) -> String:
    """Attributes as a set: sorted by their text form."""
    var l = List[String]()
    for i in range(len(kvs)):
        l.append(
            "("
            + String(kvs[i].key.byte_length())
            + ":"
            + kvs[i].key
            + ")="
            + dump_any(kvs[i].value)
        )
    sort_strings(l)
    var out = String("<")
    for i in range(len(l)):
        out += l[i] + ";"
    out += ">"
    return out^


def _head(r: Resource, s: Scope) -> String:
    return (
        "R"
        + dump_attrs(r.attributes)
        + "|"
        + r.schema_url
        + "|"
        + String(r.dropped_attributes_count)
        + " S("
        + s.name
        + ")("
        + s.version
        + ")"
        + dump_attrs(s.attributes)
        + "|"
        + s.schema_url
        + "|"
        + String(s.dropped_attributes_count)
        + " "
    )


def canon_logs(groups: List[LogGroup]) -> List[String]:
    var out = List[String]()
    for g in range(len(groups)):
        ref grp = groups[g]
        var head = _head(grp.resource, grp.scope)
        for i in range(len(grp.records)):
            ref r = grp.records[i]
            out.append(
                head
                + "L t"
                + String(r.time_unix_nano)
                + " o"
                + String(r.observed_time_unix_nano)
                + " sev"
                + String(r.severity_number)
                + " "
                + r.severity_text
                + " body"
                + dump_any(r.body_any())
                + " "
                + dump_attrs(r.attributes)
                + " tid"
                + idhex(r.trace_id)
                + " sid"
                + idhex(r.span_id)
                + " f"
                + String(r.flags)
                + " dr"
                + String(r.dropped_attributes_count)
                + " ev("
                + r.event_name
                + ")"
            )
    sort_strings(out)
    return out^


def canon_spans(groups: List[SpanGroup]) -> List[String]:
    var out = List[String]()
    for g in range(len(groups)):
        ref grp = groups[g]
        var head = _head(grp.resource, grp.scope)
        for i in range(len(grp.spans)):
            ref s = grp.spans[i]
            var end = s.end_time_unix_nano
            var evs = List[String]()
            for e in range(len(s.events)):
                evs.append(
                    "E"
                    + String(s.events[e].time_unix_nano)
                    + " "
                    + s.events[e].name
                    + dump_attrs(s.events[e].attributes)
                    + "d"
                    + String(s.events[e].dropped_attributes_count)
                )
            sort_strings(evs)
            var lks = List[String]()
            for e in range(len(s.links)):
                lks.append(
                    "K"
                    + idhex(s.links[e].trace_id)
                    + "/"
                    + idhex(s.links[e].span_id)
                    + " "
                    + s.links[e].trace_state
                    + dump_attrs(s.links[e].attributes)
                    + "d"
                    + String(s.links[e].dropped_attributes_count)
                    + "f"
                    + String(s.links[e].flags)
                )
            sort_strings(lks)
            var line = (
                head
                + "T tid"
                + idhex(s.trace_id)
                + " sid"
                + idhex(s.span_id)
                + " p"
                + idhex(s.parent_span_id)
                + " ts("
                + s.trace_state
                + ") "
                + s.name
                + " k"
                + String(s.kind)
                + " "
                + String(s.start_time_unix_nano)
                + "-"
                + String(end)
                + " "
                + dump_attrs(s.attributes)
                + " st"
                + String(s.status.code)
                + "("
                + s.status.message
                + ") da"
                + String(s.dropped_attributes_count)
                + " de"
                + String(s.dropped_events_count)
                + " dl"
                + String(s.dropped_links_count)
                + " f"
                + String(s.flags)
            )
            for e in range(len(evs)):
                line += " " + evs[e]
            for e in range(len(lks)):
                line += " " + lks[e]
            out.append(line^)
    sort_strings(out)
    return out^


def _exemplars(l: List[Exemplar]) -> String:
    var xs = List[String]()
    for i in range(len(l)):
        ref e = l[i]
        var v = String("none")
        if e.has_value and e.is_int:
            v = "i" + String(e.int_value)
        elif e.has_value:
            v = dbl(e.double_value)
        xs.append(
            "X"
            + String(e.time_unix_nano)
            + " "
            + v
            + " "
            + idhex(e.trace_id)
            + "/"
            + idhex(e.span_id)
            + dump_attrs(e.filtered_attributes)
        )
    sort_strings(xs)
    var out = String("[")
    for i in range(len(xs)):
        out += xs[i] + ";"
    return out + "]"


def _sum(has: Bool, v: Float64) -> String:
    return dbl(v) if has else String("nosum")


def _buckets(b: ExpHistogramBuckets) -> String:
    var out = "o" + String(b.offset) + "["
    for i in range(len(b.bucket_counts)):
        out += String(b.bucket_counts[i]) + ","
    return out + "]"


def _points(m: Metric) -> List[String]:
    var l = List[String]()
    for i in range(len(m.number_points)):
        ref p = m.number_points[i]
        var v = "i" + String(p.int_value) if p.is_int else dbl(p.double_value)
        l.append(
            "N"
            + String(p.start_time_unix_nano)
            + " "
            + String(p.time_unix_nano)
            + " "
            + v
            + " f"
            + String(p.flags)
            + dump_attrs(p.attributes)
            + _exemplars(p.exemplars)
        )
    for i in range(len(m.histogram_points)):
        ref p = m.histogram_points[i]
        var s = (
            "H"
            + String(p.start_time_unix_nano)
            + " "
            + String(p.time_unix_nano)
            + " c"
            + String(p.count)
            + " "
            + _sum(p.has_sum, p.sum)
            + " b["
        )
        for k in range(len(p.bucket_counts)):
            s += String(p.bucket_counts[k]) + ","
        s += "] e["
        for k in range(len(p.explicit_bounds)):
            s += dbl(p.explicit_bounds[k]) + ","
        s += "]"
        s += " min" + (dbl(p.min) if p.has_min else String("-"))
        s += " max" + (dbl(p.max) if p.has_max else String("-"))
        s += " f" + String(p.flags) + dump_attrs(p.attributes) + _exemplars(p.exemplars)
        l.append(s^)
    for i in range(len(m.exp_histogram_points)):
        ref p = m.exp_histogram_points[i]
        var s = (
            "P"
            + String(p.start_time_unix_nano)
            + " "
            + String(p.time_unix_nano)
            + " c"
            + String(p.count)
            + " "
            + _sum(p.has_sum, p.sum)
            + " sc"
            + String(p.scale)
            + " z"
            + String(p.zero_count)
            + " zt"
            + dbl(p.zero_threshold)
            + " +"
            + _buckets(p.positive)
            + " -"
            + _buckets(p.negative)
        )
        s += " min" + (dbl(p.min) if p.has_min else String("-"))
        s += " max" + (dbl(p.max) if p.has_max else String("-"))
        s += " f" + String(p.flags) + dump_attrs(p.attributes) + _exemplars(p.exemplars)
        l.append(s^)
    for i in range(len(m.summary_points)):
        ref p = m.summary_points[i]
        var s = (
            "Q"
            + String(p.start_time_unix_nano)
            + " "
            + String(p.time_unix_nano)
            + " c"
            + String(p.count)
            + " "
            + dbl(p.sum)
            + " ["
        )
        for k in range(len(p.quantiles)):
            s += dbl(p.quantiles[k].quantile) + ":" + dbl(p.quantiles[k].value) + ","
        s += "] f" + String(p.flags) + dump_attrs(p.attributes)
        l.append(s^)
    sort_strings(l)
    return l^


def canon_metrics(groups: List[MetricGroup]) -> List[String]:
    var out = List[String]()
    for g in range(len(groups)):
        ref grp = groups[g]
        var head = _head(grp.resource, grp.scope)
        for i in range(len(grp.metrics)):
            ref m = grp.metrics[i]
            var line = (
                head
                + "M "
                + m.name
                + " ("
                + m.description
                + ") ("
                + m.unit
                + ") k"
                + String(m.kind)
            )
            if (
                m.kind == MetricKind.SUM
                or m.kind == MetricKind.HISTOGRAM
                or m.kind == MetricKind.EXP_HISTOGRAM
            ):
                line += " t" + String(m.temporality)
            if m.kind == MetricKind.SUM:
                line += " mono" + String(Int(m.is_monotonic))
            line += " meta" + dump_attrs(m.metadata)
            var pts = _points(m)
            for k in range(len(pts)):
                line += " " + pts[k]
            out.append(line^)
    sort_strings(out)
    return out^


def first_diff(a: List[String], b: List[String]) -> String:
    """ "" when equal, else a description of the first difference."""
    if len(a) != len(b):
        return "count " + String(len(a)) + " != " + String(len(b))
    for i in range(len(a)):
        if a[i] != b[i]:
            return "item " + String(i) + ":\n  " + a[i] + "\n  " + b[i]
    return String("")
