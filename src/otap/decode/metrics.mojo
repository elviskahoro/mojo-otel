"""OTAP metrics decoder (OTAP-DEC-*): UNIVARIATE_METRICS, the four data point
tables, their attributes, exemplars and exemplar attributes, METRIC_ATTRS,
RESOURCE_ATTRS and SCOPE_ATTRS to `MetricGroup`s (inverse of
`otap/metrics.mojo`).

Data point `parent_id` is delta encoded (the table is sorted by metric id);
data point and exemplar `id`s are delta encoded; exemplar `parent_id` is
quasi-delta encoded on (int_value, double_value) exactly like the Go receiver.
"""

from std.collections import Dict

from mojo_otel.arrow.reader import ArrowArray, RecordBatch
from mojo_otel.arrow.schema import K_FLOAT64, K_FLOAT32, K_INT
from mojo_otel.otap.decode.common import (
    AttrStore,
    Col,
    RootIds,
    W_BOOL,
    W_FIXED,
    W_FLOAT,
    W_INT,
    W_LIST,
    W_STR,
    W_STRUCT,
    W_TS,
    attrs_from,
    delta_dense,
    delta_ids,
    fixed_bytes,
    sub,
    take_attrs,
    top,
    u32,
)
from mojo_otel.otap.decode.state import OtapDecodeState, Payloads, read_payloads
from mojo_otel.proto.arrow import *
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


def _attrs_of(p: Payloads, ptype: Int) raises -> AttrStore:
    var i = p.find(ptype)
    if i < 0:
        return AttrStore()
    return attrs_from(p.batches[i])


struct _Head(Movable):
    """Columns shared by the data point tables."""

    var n: Int
    var parent: List[Int]  # absolute metric id per row
    var ids: List[Int]  # absolute data point id per row (-1: null)
    var start: Col
    var time: Col
    var flags: Col

    def __init__(out self, batch: RecordBatch) raises:
        self.n = batch.num_rows
        self.parent = delta_dense(top(batch, "parent_id", W_INT, True), self.n)
        self.ids = delta_ids(top(batch, "id", W_INT), self.n)
        self.start = top(batch, "start_time_unix_nano", W_TS)
        self.time = top(batch, "time_unix_nano", W_TS)
        self.flags = top(batch, "flags", W_INT)


def _u64_list(c: Col, r: Int) raises -> List[UInt64]:
    var out = List[UInt64]()
    if c.is_null(r):
        return out^
    var ch = c.a[].children[0]
    if ch[].kind != K_INT:
        raise Error("list column " + c.f.name + " must hold integers")
    for k in range(c.a[].offs[r], c.a[].offs[r + 1]):
        out.append(UInt64(ch[].int_at(k)))
    return out^


def _f64_list(c: Col, r: Int) raises -> List[Float64]:
    var out = List[Float64]()
    if c.is_null(r):
        return out^
    var ch = c.a[].children[0]
    if ch[].kind != K_FLOAT64 and ch[].kind != K_FLOAT32:
        raise Error("list column " + c.f.name + " must hold floats")
    for k in range(c.a[].offs[r], c.a[].offs[r + 1]):
        out.append(ch[].f64_at(k))
    return out^


def _bucket_side(side: Col, r: Int) raises -> ExpHistogramBuckets:
    var b = ExpHistogramBuckets()
    if side.is_null(r):
        return b^
    b.offset = sub(side, "offset", W_INT).int(r)
    b.bucket_counts = _u64_list(sub(side, "bucket_counts", W_LIST), r)
    return b^


def decode_exemplars(
    batch: RecordBatch, attrs: AttrStore
) raises -> Dict[Int, List[Exemplar]]:
    """Exemplars by data point id (the quasi-delta decoded `parent_id`)."""
    var out = Dict[Int, List[Exemplar]]()
    var n = batch.num_rows
    var ids = delta_ids(top(batch, "id", W_INT), n)
    var parent = top(batch, "parent_id", W_INT, True)
    var time = top(batch, "time_unix_nano", W_TS)
    var ival = top(batch, "int_value", W_INT)
    var dval = top(batch, "double_value", W_FLOAT)
    var span = top(batch, "span_id", W_FIXED)
    var trace = top(batch, "trace_id", W_FIXED)
    var plain = parent.is_plain()
    var m = parent.mask()
    var prev_type = 0  # 0 none, 1 int, 2 double
    var prev_i = 0
    var prev_d = 0.0
    var prev_pid = 0
    for r in range(n):
        var d = parent.int(r)
        var pid = d
        var has_i = not ival.is_null(r)
        var has_d = (not has_i) and (not dval.is_null(r))
        if plain:
            pid = d
        elif has_i:
            if prev_type == 1 and prev_i == ival.int(r):
                pid = (prev_pid + d) & m
            else:
                prev_type = 1
                prev_i = ival.int(r)
            prev_pid = pid
        elif has_d:
            if prev_type == 2 and prev_d == dval.f64(r):
                pid = (prev_pid + d) & m
            else:
                prev_type = 2
                prev_d = dval.f64(r)
            prev_pid = pid
        else:
            pid = (prev_pid + d) & m
            prev_pid = pid
        var e: Exemplar
        if has_i:
            e = Exemplar(ival.int(r), UInt64(time.ts(r)))
        elif has_d:
            e = Exemplar(dval.f64(r), UInt64(time.ts(r)))
        else:
            e = Exemplar(time_unix_nano=UInt64(time.ts(r)))
        e.span_id = fixed_bytes(span, r, 8, "exemplar span_id")
        e.trace_id = fixed_bytes(trace, r, 16, "exemplar trace_id")
        e.filtered_attributes = take_attrs(attrs, ids[r])
        if pid not in out:
            out[pid] = List[Exemplar]()
        out[pid].append(e^)
    return out^


def _ex_of(ex: Dict[Int, List[Exemplar]], id: Int) raises -> List[Exemplar]:
    if id >= 0 and id in ex:
        return ex[id].copy()
    return List[Exemplar]()


def decode_number_dps(
    batch: RecordBatch, attrs: AttrStore, ex: Dict[Int, List[Exemplar]]
) raises -> Dict[Int, List[NumberDataPoint]]:
    var out = Dict[Int, List[NumberDataPoint]]()
    var h = _Head(batch)
    var ival = top(batch, "int_value", W_INT)
    var dval = top(batch, "double_value", W_FLOAT)
    for r in range(h.n):
        var p: NumberDataPoint
        if not ival.is_null(r):
            p = NumberDataPoint(ival.int(r), UInt64(h.time.ts(r)))
        else:
            p = NumberDataPoint(dval.f64(r), UInt64(h.time.ts(r)))
        p.start_time_unix_nano = UInt64(h.start.ts(r))
        p.flags = u32(h.flags.int(r))
        p.attributes = take_attrs(attrs, h.ids[r])
        p.exemplars = _ex_of(ex, h.ids[r])
        if h.parent[r] not in out:
            out[h.parent[r]] = List[NumberDataPoint]()
        out[h.parent[r]].append(p^)
    return out^


def decode_histogram_dps(
    batch: RecordBatch, attrs: AttrStore, ex: Dict[Int, List[Exemplar]]
) raises -> Dict[Int, List[HistogramDataPoint]]:
    var out = Dict[Int, List[HistogramDataPoint]]()
    var h = _Head(batch)
    var count = top(batch, "count", W_INT)
    var sum = top(batch, "sum", W_FLOAT)
    var bc = top(batch, "bucket_counts", W_LIST)
    var eb = top(batch, "explicit_bounds", W_LIST)
    var mn = top(batch, "min", W_FLOAT)
    var mx = top(batch, "max", W_FLOAT)
    for r in range(h.n):
        var p = HistogramDataPoint(UInt64(h.time.ts(r)))
        p.start_time_unix_nano = UInt64(h.start.ts(r))
        p.count = UInt64(count.int(r))
        p.has_sum = not sum.is_null(r)
        p.sum = sum.f64(r)
        p.bucket_counts = _u64_list(bc, r)
        p.explicit_bounds = _f64_list(eb, r)
        if not mn.is_null(r):
            p.has_min = True
            p.min = mn.f64(r)
        if not mx.is_null(r):
            p.has_max = True
            p.max = mx.f64(r)
        p.flags = u32(h.flags.int(r))
        p.attributes = take_attrs(attrs, h.ids[r])
        p.exemplars = _ex_of(ex, h.ids[r])
        if h.parent[r] not in out:
            out[h.parent[r]] = List[HistogramDataPoint]()
        out[h.parent[r]].append(p^)
    return out^


def decode_exp_histogram_dps(
    batch: RecordBatch, attrs: AttrStore, ex: Dict[Int, List[Exemplar]]
) raises -> Dict[Int, List[ExpHistogramDataPoint]]:
    var out = Dict[Int, List[ExpHistogramDataPoint]]()
    var h = _Head(batch)
    var count = top(batch, "count", W_INT)
    var sum = top(batch, "sum", W_FLOAT)
    var scale = top(batch, "scale", W_INT)
    var zero = top(batch, "zero_count", W_INT)
    var pos = top(batch, "positive", W_STRUCT)
    var neg = top(batch, "negative", W_STRUCT)
    var mn = top(batch, "min", W_FLOAT)
    var mx = top(batch, "max", W_FLOAT)
    var zt = top(batch, "zero_threshold", W_FLOAT)
    for r in range(h.n):
        var p = ExpHistogramDataPoint(UInt64(h.time.ts(r)))
        p.start_time_unix_nano = UInt64(h.start.ts(r))
        p.count = UInt64(count.int(r))
        p.has_sum = not sum.is_null(r)
        p.sum = sum.f64(r)
        p.scale = scale.int(r)
        p.zero_count = UInt64(zero.int(r))
        p.zero_threshold = zt.f64(r)
        p.positive = _bucket_side(pos, r)
        p.negative = _bucket_side(neg, r)
        if not mn.is_null(r):
            p.has_min = True
            p.min = mn.f64(r)
        if not mx.is_null(r):
            p.has_max = True
            p.max = mx.f64(r)
        p.flags = u32(h.flags.int(r))
        p.attributes = take_attrs(attrs, h.ids[r])
        p.exemplars = _ex_of(ex, h.ids[r])
        if h.parent[r] not in out:
            out[h.parent[r]] = List[ExpHistogramDataPoint]()
        out[h.parent[r]].append(p^)
    return out^


def decode_summary_dps(
    batch: RecordBatch, attrs: AttrStore
) raises -> Dict[Int, List[SummaryDataPoint]]:
    var out = Dict[Int, List[SummaryDataPoint]]()
    var h = _Head(batch)
    var count = top(batch, "count", W_INT)
    var sum = top(batch, "sum", W_FLOAT)
    var q = top(batch, "quantile", W_LIST)
    for r in range(h.n):
        var p = SummaryDataPoint(UInt64(h.time.ts(r)))
        p.start_time_unix_nano = UInt64(h.start.ts(r))
        p.count = UInt64(count.int(r))
        p.sum = sum.f64(r)
        if q.ok and not q.is_null(r):
            var st = q.a[].children[0]
            var qi = st[].child("quantile")
            var vi = st[].child("value")
            if st[].kind != 9 or qi < 0 or vi < 0:
                raise Error("summary quantile must be a list of {quantile, value}")
            var qa = st[].children[qi]
            var va = st[].children[vi]
            for k in range(q.a[].offs[r], q.a[].offs[r + 1]):
                var qv = 0.0
                var vv = 0.0
                if qa[].valid_at(k):
                    qv = qa[].f64_at(k)
                if va[].valid_at(k):
                    vv = va[].f64_at(k)
                p.quantiles.append(ValueAtQuantile(qv, vv))
        p.flags = u32(h.flags.int(r))
        p.attributes = take_attrs(attrs, h.ids[r])
        if h.parent[r] not in out:
            out[h.parent[r]] = List[SummaryDataPoint]()
        out[h.parent[r]].append(p^)
    return out^


def _exemplars_for(
    p: Payloads, ex_type: Int, exa_type: Int
) raises -> Dict[Int, List[Exemplar]]:
    var i = p.find(ex_type)
    if i < 0:
        return Dict[Int, List[Exemplar]]()
    return decode_exemplars(p.batches[i], _attrs_of(p, exa_type))


def decode_metrics_batch(
    p: Payloads,
    mut groups: List[MetricGroup],
) raises:
    """Decode the UNIVARIATE_METRICS payload of `p` (and everything hanging off
    it) into `groups`."""
    var root = p.find(PAYLOAD_UNIVARIATE_METRICS)
    ref batch = p.batches[root]
    var n = batch.num_rows
    var ids = RootIds(
        batch, _attrs_of(p, PAYLOAD_RESOURCE_ATTRS), _attrs_of(p, PAYLOAD_SCOPE_ATTRS)
    )
    var mid = delta_dense(top(batch, "id", W_INT, True), n)
    var mtype = top(batch, "metric_type", W_INT, True)
    var name = top(batch, "name", W_STR, True)
    var desc = top(batch, "description", W_STR)
    var unit = top(batch, "unit", W_STR)
    var temp = top(batch, "aggregation_temporality", W_INT)
    var mono = top(batch, "is_monotonic", W_BOOL)

    var number = Dict[Int, List[NumberDataPoint]]()
    var hist = Dict[Int, List[HistogramDataPoint]]()
    var expo = Dict[Int, List[ExpHistogramDataPoint]]()
    var summ = Dict[Int, List[SummaryDataPoint]]()
    var i = p.find(PAYLOAD_NUMBER_DATA_POINTS)
    if i >= 0:
        number = decode_number_dps(
            p.batches[i],
            _attrs_of(p, PAYLOAD_NUMBER_DP_ATTRS),
            _exemplars_for(
                p, PAYLOAD_NUMBER_DP_EXEMPLARS, PAYLOAD_NUMBER_DP_EXEMPLAR_ATTRS
            ),
        )
    i = p.find(PAYLOAD_HISTOGRAM_DATA_POINTS)
    if i >= 0:
        hist = decode_histogram_dps(
            p.batches[i],
            _attrs_of(p, PAYLOAD_HISTOGRAM_DP_ATTRS),
            _exemplars_for(
                p,
                PAYLOAD_HISTOGRAM_DP_EXEMPLARS,
                PAYLOAD_HISTOGRAM_DP_EXEMPLAR_ATTRS,
            ),
        )
    i = p.find(PAYLOAD_EXP_HISTOGRAM_DATA_POINTS)
    if i >= 0:
        expo = decode_exp_histogram_dps(
            p.batches[i],
            _attrs_of(p, PAYLOAD_EXP_HISTOGRAM_DP_ATTRS),
            _exemplars_for(
                p,
                PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLARS,
                PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLAR_ATTRS,
            ),
        )
    i = p.find(PAYLOAD_SUMMARY_DATA_POINTS)
    if i >= 0:
        summ = decode_summary_dps(p.batches[i], _attrs_of(p, PAYLOAD_SUMMARY_DP_ATTRS))
    var meta = _attrs_of(p, PAYLOAD_METRIC_ATTRS)

    for r in range(n):
        if ids.new_group(r):
            groups.append(MetricGroup(ids.resource(r), ids.scope(r)))
        var t = mtype.int(r)
        var key = mid[r]
        var m = Metric(name.string(r), t)
        if t < MetricKind.GAUGE or t > MetricKind.SUMMARY:
            raise Error("unknown metric_type " + String(t))
        m.description = desc.string(r)
        m.unit = unit.string(r)
        if (
            t == MetricKind.SUM
            or t == MetricKind.HISTOGRAM
            or t == MetricKind.EXP_HISTOGRAM
        ):
            m.temporality = temp.int(r)
        if t == MetricKind.SUM:
            m.is_monotonic = mono.bool(r)
        m.metadata = take_attrs(meta, key)
        if t == MetricKind.GAUGE or t == MetricKind.SUM:
            if key in number:
                m.number_points = number[key].copy()
        elif t == MetricKind.HISTOGRAM:
            if key in hist:
                m.histogram_points = hist[key].copy()
        elif t == MetricKind.EXP_HISTOGRAM:
            if key in expo:
                m.exp_histogram_points = expo[key].copy()
        else:
            if key in summ:
                m.summary_points = summ[key].copy()
        groups[len(groups) - 1].metrics.append(m^)


def decode_metrics(
    bar: BatchArrowRecords, mut state: OtapDecodeState
) raises -> List[MetricGroup]:
    """Decode the payloads of one metrics BatchArrowRecords into groups of
    metrics (one group per resource / scope run). Raises on malformed data."""
    var allowed = List[Int]()
    allowed.append(PAYLOAD_UNIVARIATE_METRICS)
    allowed.append(PAYLOAD_NUMBER_DATA_POINTS)
    allowed.append(PAYLOAD_SUMMARY_DATA_POINTS)
    allowed.append(PAYLOAD_HISTOGRAM_DATA_POINTS)
    allowed.append(PAYLOAD_EXP_HISTOGRAM_DATA_POINTS)
    allowed.append(PAYLOAD_NUMBER_DP_ATTRS)
    allowed.append(PAYLOAD_SUMMARY_DP_ATTRS)
    allowed.append(PAYLOAD_HISTOGRAM_DP_ATTRS)
    allowed.append(PAYLOAD_EXP_HISTOGRAM_DP_ATTRS)
    allowed.append(PAYLOAD_NUMBER_DP_EXEMPLARS)
    allowed.append(PAYLOAD_HISTOGRAM_DP_EXEMPLARS)
    allowed.append(PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLARS)
    allowed.append(PAYLOAD_NUMBER_DP_EXEMPLAR_ATTRS)
    allowed.append(PAYLOAD_HISTOGRAM_DP_EXEMPLAR_ATTRS)
    allowed.append(PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLAR_ATTRS)
    allowed.append(PAYLOAD_METRIC_ATTRS)
    allowed.append(PAYLOAD_RESOURCE_ATTRS)
    allowed.append(PAYLOAD_SCOPE_ATTRS)
    var p = read_payloads(bar, state, allowed)
    var groups = List[MetricGroup]()
    if p.find(PAYLOAD_UNIVARIATE_METRICS) < 0:
        if len(p.types) > 0:
            raise Error("metrics batch without a UNIVARIATE_METRICS payload")
        return groups^
    decode_metrics_batch(p, groups)
    return groups^
