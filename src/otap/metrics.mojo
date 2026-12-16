"""OTAP metrics encoder (OTAP-METRIC-*): SDK metrics to Arrow IPC payloads.

Produces UNIVARIATE_METRICS, NUMBER_DATA_POINTS, HISTOGRAM_DATA_POINTS,
NUMBER_DP_ATTRS, HISTOGRAM_DP_ATTRS and RESOURCE_ATTRS (OTAP spec 5.3, 5.4).
Id columns use the default transport encodings (spec 6.4): `id` delta,
data point `parent_id` delta (rows are ordered by parent), attribute
`parent_id` quasi-delta (U16 for RESOURCE_ATTRS, U32 for *_DP_ATTRS).
No `encoding` metadata. Each payload type has its own schema_id and its own
persistent IPC stream (schema sent once).

Also SUMMARY_DATA_POINTS (+_DP_ATTRS), EXP_HISTOGRAM_DATA_POINTS (+_DP_ATTRS),
the three *_DP_EXEMPLARS tables with their *_EXEMPLAR_ATTRS, the `flags`
column on every data point table, and (opt-in) METRIC_ATTRS.

Gauge and Sum share NUMBER_DATA_POINTS. Exemplar `parent_id` is quasi-delta
encoded exactly as the receivers decode it (equality on int_value /
double_value, spec 6.4.3). Rows are kept in data point order, so exemplars of
one data point keep their input order (the spec's value sort is an
optimisation only). METRIC_ATTRS is on by default (`emit_metric_attrs`):
the Rust otap-dataflow receiver is the target; the Go otelarrow receiver
rejects that payload type, so set `emit_metric_attrs = False` for it.
"""

from mojo_otel.arrow import *
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    PAYLOAD_UNIVARIATE_METRICS,
    PAYLOAD_NUMBER_DATA_POINTS,
    PAYLOAD_HISTOGRAM_DATA_POINTS,
    PAYLOAD_NUMBER_DP_ATTRS,
    PAYLOAD_HISTOGRAM_DP_ATTRS,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_SCOPE_ATTRS,
    PAYLOAD_SUMMARY_DATA_POINTS,
    PAYLOAD_EXP_HISTOGRAM_DATA_POINTS,
    PAYLOAD_SUMMARY_DP_ATTRS,
    PAYLOAD_EXP_HISTOGRAM_DP_ATTRS,
    PAYLOAD_NUMBER_DP_EXEMPLARS,
    PAYLOAD_HISTOGRAM_DP_EXEMPLARS,
    PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLARS,
    PAYLOAD_NUMBER_DP_EXEMPLAR_ATTRS,
    PAYLOAD_HISTOGRAM_DP_EXEMPLAR_ATTRS,
    PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLAR_ATTRS,
    PAYLOAD_METRIC_ATTRS,
)
from mojo_otel.otap.common import (
    attrs_schema,
    attrs_specs,
    dspec,
    DictSpec,
    AttrRows,
    RootCols,
    RootBuilders,
    base_id,
    Table,
    id_delta,
    T_EMPTY,
    T_STR,
    T_INT,
    T_DOUBLE,
    T_BOOL,
    T_BYTES,
)
from mojo_otel.sdk.metrics import Exemplar, Metric, MetricGroup, MetricKind
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope


# metric_type enum (otel-arrow MetricType).
comptime MT_GAUGE = 1
comptime MT_SUM = 2
comptime MT_HISTOGRAM = 3
comptime MT_EXP_HISTOGRAM = 4
comptime MT_SUMMARY = 5


def metrics_schema(root: RootCols = RootCols()) -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 16, False))
    var res = List[Field]()
    res.append(int_field("id", 16, False))
    root.add_resource_fields(res)
    s.add_field(struct_field("resource", res^))
    var sc = List[Field]()
    sc.append(int_field("id", 16, False))
    sc.append(utf8_field("name"))
    sc.append(utf8_field("version"))
    root.add_scope_fields(sc)
    s.add_field(struct_field("scope", sc^))
    root.add_top_field(s)
    s.add_field(int_field("metric_type", 8, False, nullable=False))
    s.add_field(utf8_field("name", nullable=False))
    s.add_field(utf8_field("description"))
    s.add_field(utf8_field("unit"))
    s.add_field(int_field("aggregation_temporality", 32, True))
    s.add_field(bool_field("is_monotonic"))
    return s^


def number_dp_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(timestamp_field("start_time_unix_nano"))
    s.add_field(timestamp_field("time_unix_nano", nullable=False))
    s.add_field(int_field("int_value", 64, True))
    s.add_field(float64_field("double_value"))
    s.add_field(int_field("flags", 32, False))
    return s^


def histogram_dp_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(timestamp_field("start_time_unix_nano"))
    s.add_field(timestamp_field("time_unix_nano", nullable=False))
    s.add_field(int_field("count", 64, False))
    s.add_field(float64_field("sum"))
    s.add_field(list_field("bucket_counts", int_field("item", 64, False)))
    s.add_field(list_field("explicit_bounds", float64_field("item")))
    s.add_field(int_field("flags", 32, False))
    s.add_field(float64_field("min"))
    s.add_field(float64_field("max"))
    return s^


def _dp_head(mut s: Schema):
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 16, False, nullable=False))
    s.add_field(timestamp_field("start_time_unix_nano"))
    s.add_field(timestamp_field("time_unix_nano", nullable=False))


def summary_dp_schema() -> Schema:
    var s = Schema()
    _dp_head(s)
    s.add_field(int_field("count", 64, False))
    s.add_field(float64_field("sum"))
    var q = List[Field]()
    q.append(float64_field("quantile"))
    q.append(float64_field("value"))
    s.add_field(list_field("quantile", struct_field("item", q^)))
    s.add_field(int_field("flags", 32, False))
    return s^


def _buckets_field(name: String) -> Field:
    var c = List[Field]()
    c.append(int_field("offset", 32, True))
    c.append(list_field("bucket_counts", int_field("item", 64, False)))
    return struct_field(name, c^)


def exp_histogram_dp_schema() -> Schema:
    var s = Schema()
    _dp_head(s)
    s.add_field(int_field("count", 64, False))
    s.add_field(float64_field("sum"))
    s.add_field(int_field("scale", 32, True))
    s.add_field(int_field("zero_count", 64, False))
    s.add_field(_buckets_field("positive"))
    s.add_field(_buckets_field("negative"))
    s.add_field(int_field("flags", 32, False))
    s.add_field(float64_field("min"))
    s.add_field(float64_field("max"))
    s.add_field(float64_field("zero_threshold"))
    return s^


def metrics_specs() -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("scope.name"))
    l.append(dspec("scope.version"))
    l.append(dspec("name"))
    l.append(dspec("description"))
    l.append(dspec("unit"))
    return l^


def exemplar_specs() -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("int_value"))
    l.append(dspec("span_id"))
    l.append(dspec("trace_id"))
    return l^


def exemplar_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 32, False))
    s.add_field(int_field("parent_id", 32, False, nullable=False))
    s.add_field(timestamp_field("time_unix_nano", nullable=False))
    s.add_field(int_field("int_value", 64, True))
    s.add_field(float64_field("double_value"))
    s.add_field(fixed_binary_field("span_id", 8))
    s.add_field(fixed_binary_field("trace_id", 16))
    return s^


struct ExemplarTable(Movable):
    """Builds one *_DP_EXEMPLARS table plus its *_EXEMPLAR_ATTRS. `add` must be
    called in non-decreasing data point id order; `batch()` sorts the rows by
    exemplar value so the quasi-delta `parent_id` compresses."""

    var id: ArrayBuilder
    var par: ArrayBuilder
    var time: ArrayBuilder
    var ival: ArrayBuilder
    var dval: ArrayBuilder
    var span: ArrayBuilder
    var trace: ArrayBuilder
    var attrs: AttrRows
    var n: Int
    var pend: List[Exemplar]
    var pend_dp: List[Int]
    # mirror of the receiver's parent id decoder state
    var prev_parent: Int
    var prev_type: Int  # 0 none, 1 int, 2 double
    var prev_i: Int
    var prev_d: Float64

    def __init__(out self):
        self.id = ArrayBuilder.fixed(4)
        self.par = ArrayBuilder.fixed(4)
        self.time = ArrayBuilder.fixed(8)
        self.ival = ArrayBuilder.fixed(8)
        self.dval = ArrayBuilder.fixed(8)
        self.span = ArrayBuilder.fixed(8)
        self.trace = ArrayBuilder.fixed(16)
        self.attrs = AttrRows(4)
        self.n = 0
        self.pend = List[Exemplar]()
        self.pend_dp = List[Int]()
        self.prev_parent = 0
        self.prev_type = 0
        self.prev_i = 0
        self.prev_d = 0.0

    def add(mut self, dp_id: Int, e: Exemplar) raises:
        """Queue an exemplar; rows are sorted and encoded by `batch()`."""
        self.pend.append(e.copy())
        self.pend_dp.append(dp_id)
        self.n += 1

    def _ex_less(self, a: Int, b: Int) -> Bool:
        """Sort order of spec 6.4.3: no value, then int values, then double
        values (ascending), then data point id (so deltas are >= 0)."""
        ref x = self.pend[a]
        ref y = self.pend[b]
        var kx = 0 if not x.has_value else (1 if x.is_int else 2)
        var ky = 0 if not y.has_value else (1 if y.is_int else 2)
        if kx != ky:
            return kx < ky
        if kx == 1 and x.int_value != y.int_value:
            return x.int_value < y.int_value
        if kx == 2 and x.double_value != y.double_value:
            return x.double_value < y.double_value
        if self.pend_dp[a] != self.pend_dp[b]:
            return self.pend_dp[a] < self.pend_dp[b]
        return a < b  # stable

    def _emit(mut self, dp_id: Int, e: Exemplar, row: Int) raises:
        self.id.append_int(0 if row == 0 else 1)
        var enc = dp_id
        if e.has_value and e.is_int:
            if self.prev_type == 1 and self.prev_i == e.int_value:
                enc = dp_id - self.prev_parent
            self.prev_type = 1
            self.prev_i = e.int_value
            self.prev_parent = dp_id
            self.ival.append_int(e.int_value)
            self.dval.append_null()
        elif e.has_value:
            if self.prev_type == 2 and self.prev_d == e.double_value:
                enc = dp_id - self.prev_parent
            self.prev_type = 2
            self.prev_d = e.double_value
            self.prev_parent = dp_id
            self.ival.append_null()
            self.dval.append_f64(e.double_value)
        else:
            enc = dp_id - self.prev_parent
            self.prev_parent = dp_id
            self.ival.append_null()
            self.dval.append_null()
        self.par.append_int(enc)
        self.time.append_int(Int(e.time_unix_nano))
        if len(e.span_id) == 8:
            self.span.append_fixed(e.span_id)
        else:
            self.span.append_null()
        if len(e.trace_id) == 16:
            self.trace.append_fixed(e.trace_id)
        else:
            self.trace.append_null()
        for k in range(len(e.filtered_attributes)):
            self.attrs.add(row, e.filtered_attributes[k])

    def batch(mut self) raises -> RecordBatchBuilder:
        """Sort the queued exemplars (spec 6.4.3: equality columns int_value /
        double_value), assign ids in sorted order and encode. Exemplar attrs
        are added here, so call before `attrs.finish()`."""
        var order = List[Int]()
        for i in range(len(self.pend)):
            var lo = 0
            var hi = i
            while lo < hi:
                var mid = (lo + hi) // 2
                if self._ex_less(i, order[mid]):
                    hi = mid
                else:
                    lo = mid + 1
            order.insert(lo, i)
        for r in range(len(order)):
            var i = order[r]
            self._emit(self.pend_dp[i], self.pend[i].copy(), r)
        self.pend = List[Exemplar]()
        self.pend_dp = List[Int]()
        var b = RecordBatchBuilder()
        b.add_column(self.id.finish())
        b.add_column(self.par.finish())
        b.add_column(self.time.finish())
        b.add_column(self.ival.finish())
        b.add_column(self.dval.finish())
        b.add_column(self.span.finish())
        b.add_column(self.trace.finish())
        return b^


struct DpTable(Movable):
    """The columns every data point table shares (id, parent_id, times, flags)
    plus its attributes and exemplars."""

    var id: ArrayBuilder
    var par: ArrayBuilder
    var start: ArrayBuilder
    var time: ArrayBuilder
    var flags: ArrayBuilder
    var attrs: AttrRows
    var ex: ExemplarTable
    var n: Int
    var prev: Int

    def __init__(out self):
        self.id = ArrayBuilder.fixed(4)
        self.par = ArrayBuilder.fixed(2)
        self.start = ArrayBuilder.fixed(8)
        self.time = ArrayBuilder.fixed(8)
        self.flags = ArrayBuilder.fixed(4)
        self.attrs = AttrRows(4)
        self.ex = ExemplarTable()
        self.n = 0
        self.prev = 0

    def add(
        mut self,
        metric_idx: Int,
        start: UInt64,
        time: UInt64,
        flags: UInt32,
        attrs: List[KeyValue],
        exemplars: List[Exemplar],
    ) raises:
        self.id.append_int(0 if self.n == 0 else 1)
        self.par.append_int(metric_idx - self.prev)  # delta; sorted by parent
        self.prev = metric_idx
        self.start.append_int(Int(start))
        self.time.append_int(Int(time))
        if flags == 0:
            self.flags.append_null()
        else:
            self.flags.append_int(Int(flags))
        for k in range(len(attrs)):
            self.attrs.add(self.n, attrs[k])
        for k in range(len(exemplars)):
            self.ex.add(self.n, exemplars[k])
        self.n += 1

    def head(self, mut b: RecordBatchBuilder):
        b.add_column(self.id.finish())
        b.add_column(self.par.finish())
        b.add_column(self.start.finish())
        b.add_column(self.time.finish())


def _side_tables(
    mut bar: BatchArrowRecords,
    mut dt: DpTable,
    mut attrs_t: Table,
    mut ex_t: Table,
    mut exa_t: Table,
    name: String,
    attrs_type: Int,
    ex_type: Int,
    exa_type: Int,
) raises:
    """Append the data point attributes, exemplars and exemplar attributes
    payloads for `dt` (each only when non-empty)."""
    if dt.attrs.n > 0:
        bar.arrow_payloads.append(
            attrs_t.payload(
                name + "-dp-attrs-v1",
                attrs_type,
                attrs_schema(32),
                dt.attrs.finish(),
                attrs_specs(),
            )
        )
    if dt.ex.n > 0:
        bar.arrow_payloads.append(
            ex_t.payload(
                name + "-dp-exemplars-v1",
                ex_type,
                exemplar_schema(),
                dt.ex.batch(),
                exemplar_specs(),
            )
        )
        if dt.ex.attrs.n > 0:
            bar.arrow_payloads.append(
                exa_t.payload(
                    name + "-dp-exemplar-attrs-v1",
                    exa_type,
                    attrs_schema(32),
                    dt.ex.attrs.finish(),
                    attrs_specs(),
                )
            )


struct OtapMetricsEncoder(Movable):
    var metrics: Table
    var number_dps: Table
    var hist_dps: Table
    var exp_dps: Table
    var summary_dps: Table
    var number_attrs: Table
    var hist_attrs: Table
    var exp_attrs: Table
    var summary_attrs: Table
    var number_ex: Table
    var hist_ex: Table
    var exp_ex: Table
    var number_ex_attrs: Table
    var hist_ex_attrs: Table
    var exp_ex_attrs: Table
    var metric_attrs: Table
    var res_attrs: Table
    var scope_attrs: Table
    var root: RootCols
    var next_batch_id: Int64
    # Send Metric.metadata as METRIC_ATTRS (26). On by default (Rust
    # otap-dataflow is the target). The Go otelarrow receiver fails the whole
    # batch on that payload type: set False when sending to it.
    var emit_metric_attrs: Bool

    def __init__(out self):
        self.metrics = Table()
        self.number_dps = Table()
        self.hist_dps = Table()
        self.exp_dps = Table()
        self.summary_dps = Table()
        self.number_attrs = Table()
        self.hist_attrs = Table()
        self.exp_attrs = Table()
        self.summary_attrs = Table()
        self.number_ex = Table()
        self.hist_ex = Table()
        self.exp_ex = Table()
        self.number_ex_attrs = Table()
        self.hist_ex_attrs = Table()
        self.exp_ex_attrs = Table()
        self.metric_attrs = Table()
        self.res_attrs = Table()
        self.scope_attrs = Table()
        self.root = RootCols()
        self.next_batch_id = 0
        self.emit_metric_attrs = True

    def set_dictionaries(mut self, on: Bool):
        """Disable dictionary encoding (plain columns), e.g. as a size baseline."""
        self.metrics.dictionaries = on
        self.number_dps.dictionaries = on
        self.hist_dps.dictionaries = on
        self.exp_dps.dictionaries = on
        self.summary_dps.dictionaries = on
        self.number_attrs.dictionaries = on
        self.hist_attrs.dictionaries = on
        self.exp_attrs.dictionaries = on
        self.summary_attrs.dictionaries = on
        self.number_ex.dictionaries = on
        self.hist_ex.dictionaries = on
        self.exp_ex.dictionaries = on
        self.number_ex_attrs.dictionaries = on
        self.hist_ex_attrs.dictionaries = on
        self.exp_ex_attrs.dictionaries = on
        self.metric_attrs.dictionaries = on
        self.res_attrs.dictionaries = on
        self.scope_attrs.dictionaries = on

    def encode(
        mut self,
        resource: Resource,
        scope: Scope,
        metrics: List[Metric],
    ) raises -> BatchArrowRecords:
        """Encode metrics into one BatchArrowRecords (resource id 0, scope id 0)."""
        var g = MetricGroup(resource, scope)
        g.metrics = metrics.copy()
        var gs = List[MetricGroup]()
        gs.append(g^)
        return self.encode_groups(gs)

    def encode_groups(mut self, groups: List[MetricGroup]) raises -> BatchArrowRecords:
        """Encode the metrics of `groups` into one BatchArrowRecords. Each
        non-empty group gets its own resource id and scope id (delta encoded),
        RESOURCE_ATTRS / SCOPE_ATTRS rows keyed by them.

        Metric ids are the positions across all groups (in group order); data
        point ids restart at 0 per batch and are assigned in metric order."""
        var flat_g = List[Int]()
        var flat_k = List[Int]()
        for g in range(len(groups)):
            for k in range(len(groups[g].metrics)):
                flat_g.append(g)
                flat_k.append(k)
        var n = len(flat_g)
        for g in range(len(groups)):
            if len(groups[g].metrics) > 0:
                self.root.absorb(groups[g].resource, groups[g].scope)
        var rootb = RootBuilders()
        var bar = BatchArrowRecords()
        bar.batch_id = self.next_batch_id
        self.next_batch_id += 1
        var ra = AttrRows(2)
        var sca = AttrRows(2)
        var gn = -1

        var id = ArrayBuilder.fixed(2)
        var res_id = ArrayBuilder.fixed(2)
        var sc_id = ArrayBuilder.fixed(2)
        var sc_name = ArrayBuilder.varlen()
        var sc_ver = ArrayBuilder.varlen()
        var mtype = ArrayBuilder.fixed(1)
        var mname = ArrayBuilder.varlen()
        var mdesc = ArrayBuilder.varlen()
        var munit = ArrayBuilder.varlen()
        var mtemp = ArrayBuilder.fixed(4)
        var mmono = ArrayBuilder.boolean()
        var ma = AttrRows(2)

        var nd = DpTable()
        var nint = ArrayBuilder.fixed(8)
        var ndbl = ArrayBuilder.fixed(8)

        var hd = DpTable()
        var hcount = ArrayBuilder.fixed(8)
        var hsum = ArrayBuilder.fixed(8)
        var bc_items = ArrayBuilder.fixed(8)
        var bc_offs = List[Int]()
        bc_offs.append(0)
        var eb_items = ArrayBuilder.fixed(8)
        var eb_offs = List[Int]()
        eb_offs.append(0)
        var hmin = ArrayBuilder.fixed(8)
        var hmax = ArrayBuilder.fixed(8)

        var ed = DpTable()
        var ecount = ArrayBuilder.fixed(8)
        var esum = ArrayBuilder.fixed(8)
        var escale = ArrayBuilder.fixed(4)
        var ezero = ArrayBuilder.fixed(8)
        var epoff = ArrayBuilder.fixed(4)
        var epitems = ArrayBuilder.fixed(8)
        var epoffs = List[Int]()
        epoffs.append(0)
        var enoff = ArrayBuilder.fixed(4)
        var enitems = ArrayBuilder.fixed(8)
        var enoffs = List[Int]()
        enoffs.append(0)
        var emin = ArrayBuilder.fixed(8)
        var emax = ArrayBuilder.fixed(8)
        var ezt = ArrayBuilder.fixed(8)

        var sd = DpTable()
        var scount = ArrayBuilder.fixed(8)
        var ssum = ArrayBuilder.fixed(8)
        var sq = ArrayBuilder.fixed(8)
        var sv = ArrayBuilder.fixed(8)
        var soffs = List[Int]()
        soffs.append(0)

        for i in range(n):
            ref grp = groups[flat_g[i]]
            ref m = grp.metrics[flat_k[i]]
            var first = flat_k[i] == 0
            if first:
                gn += 1
                for j in range(len(grp.resource.attributes)):
                    ra.add(gn, grp.resource.attributes[j])
                for j in range(len(grp.scope.attributes)):
                    sca.add(gn, grp.scope.attributes[j])
            id.append_int(0 if i == 0 else 1)  # delta of ids 0..n-1
            res_id.append_int(id_delta(i, first))
            sc_id.append_int(id_delta(i, first))
            sc_name.append_str(grp.scope.name)
            sc_ver.append_str(grp.scope.version)
            rootb.add(grp.resource, grp.scope)
            mname.append_str(m.name)
            if m.description.byte_length() > 0:
                mdesc.append_str(m.description)
            else:
                mdesc.append_null()
            if m.unit.byte_length() > 0:
                munit.append_str(m.unit)
            else:
                munit.append_null()
            for k in range(len(m.metadata)):
                ma.add(i, m.metadata[k])
            if m.kind == MetricKind.GAUGE:
                mtype.append_int(MT_GAUGE)
                mtemp.append_null()
                mmono.append_null()
            elif m.kind == MetricKind.SUM:
                mtype.append_int(MT_SUM)
                mtemp.append_int(m.temporality)
                mmono.append_bool(m.is_monotonic)
            elif m.kind == MetricKind.HISTOGRAM:
                mtype.append_int(MT_HISTOGRAM)
                mtemp.append_int(m.temporality)
                mmono.append_null()
            elif m.kind == MetricKind.EXP_HISTOGRAM:
                mtype.append_int(MT_EXP_HISTOGRAM)
                mtemp.append_int(m.temporality)
                mmono.append_null()
            else:
                mtype.append_int(MT_SUMMARY)
                mtemp.append_null()
                mmono.append_null()

            if m.kind == MetricKind.HISTOGRAM:
                for j in range(len(m.histogram_points)):
                    ref p = m.histogram_points[j]
                    hd.add(
                        i,
                        p.start_time_unix_nano,
                        p.time_unix_nano,
                        p.flags,
                        p.attributes,
                        p.exemplars,
                    )
                    hcount.append_int(Int(p.count))
                    if p.has_sum:
                        hsum.append_f64(p.sum)
                    else:
                        hsum.append_null()
                    for k in range(len(p.bucket_counts)):
                        bc_items.append_int(Int(p.bucket_counts[k]))
                    bc_offs.append(bc_items.__len__())
                    for k in range(len(p.explicit_bounds)):
                        eb_items.append_f64(p.explicit_bounds[k])
                    eb_offs.append(eb_items.__len__())
                    if p.has_min:
                        hmin.append_f64(p.min)
                    else:
                        hmin.append_null()
                    if p.has_max:
                        hmax.append_f64(p.max)
                    else:
                        hmax.append_null()
            elif m.kind == MetricKind.EXP_HISTOGRAM:
                for j in range(len(m.exp_histogram_points)):
                    ref p = m.exp_histogram_points[j]
                    ed.add(
                        i,
                        p.start_time_unix_nano,
                        p.time_unix_nano,
                        p.flags,
                        p.attributes,
                        p.exemplars,
                    )
                    ecount.append_int(Int(p.count))
                    if p.has_sum:
                        esum.append_f64(p.sum)
                    else:
                        esum.append_null()
                    escale.append_int(p.scale)
                    ezero.append_int(Int(p.zero_count))
                    epoff.append_int(p.positive.offset)
                    for k in range(len(p.positive.bucket_counts)):
                        epitems.append_int(Int(p.positive.bucket_counts[k]))
                    epoffs.append(epitems.__len__())
                    enoff.append_int(p.negative.offset)
                    for k in range(len(p.negative.bucket_counts)):
                        enitems.append_int(Int(p.negative.bucket_counts[k]))
                    enoffs.append(enitems.__len__())
                    if p.has_min:
                        emin.append_f64(p.min)
                    else:
                        emin.append_null()
                    if p.has_max:
                        emax.append_f64(p.max)
                    else:
                        emax.append_null()
                    ezt.append_f64(p.zero_threshold)
            elif m.kind == MetricKind.SUMMARY:
                for j in range(len(m.summary_points)):
                    ref p = m.summary_points[j]
                    sd.add(
                        i,
                        p.start_time_unix_nano,
                        p.time_unix_nano,
                        p.flags,
                        p.attributes,
                        List[Exemplar](),
                    )
                    scount.append_int(Int(p.count))
                    ssum.append_f64(p.sum)
                    for k in range(len(p.quantiles)):
                        sq.append_f64(p.quantiles[k].quantile)
                        sv.append_f64(p.quantiles[k].value)
                    soffs.append(sq.__len__())
            else:
                for j in range(len(m.number_points)):
                    ref p = m.number_points[j]
                    nd.add(
                        i,
                        p.start_time_unix_nano,
                        p.time_unix_nano,
                        p.flags,
                        p.attributes,
                        p.exemplars,
                    )
                    if p.is_int:
                        nint.append_int(p.int_value)
                        ndbl.append_null()
                    else:
                        nint.append_null()
                        ndbl.append_f64(p.double_value)

        var rb = RecordBatchBuilder()
        rb.add_column(id.finish())
        var rc = List[Column]()
        rc.append(res_id.finish())
        rootb.resource_cols(self.root, rc)
        rb.add_column(struct_column(n, rc^))
        var scc = List[Column]()
        scc.append(sc_id.finish())
        scc.append(sc_name.finish())
        scc.append(sc_ver.finish())
        rootb.scope_cols(self.root, scc)
        rb.add_column(struct_column(n, scc^))
        rootb.top_col(self.root, rb)
        rb.add_column(mtype.finish())
        rb.add_column(mname.finish())
        rb.add_column(mdesc.finish())
        rb.add_column(munit.finish())
        rb.add_column(mtemp.finish())
        rb.add_column(mmono.finish())
        bar.arrow_payloads.append(
            self.metrics.payload(
                base_id("metrics-v1", self.root.suffix()),
                PAYLOAD_UNIVARIATE_METRICS,
                metrics_schema(self.root),
                rb,
                metrics_specs(),
            )
        )
        if self.emit_metric_attrs and ma.n > 0:
            bar.arrow_payloads.append(
                self.metric_attrs.payload(
                    "metric-attrs-v1",
                    PAYLOAD_METRIC_ATTRS,
                    attrs_schema(16),
                    ma.finish(),
                    attrs_specs(),
                )
            )

        if nd.n > 0:
            var b = RecordBatchBuilder()
            nd.head(b)
            b.add_column(nint.finish())
            b.add_column(ndbl.finish())
            b.add_column(nd.flags.finish())
            bar.arrow_payloads.append(
                self.number_dps.payload(
                    "number-dps-v1",
                    PAYLOAD_NUMBER_DATA_POINTS,
                    number_dp_schema(),
                    b,
                    List[DictSpec](),
                )
            )
        if nd.n > 0:
            _side_tables(
                bar,
                nd,
                self.number_attrs,
                self.number_ex,
                self.number_ex_attrs,
                "number",
                PAYLOAD_NUMBER_DP_ATTRS,
                PAYLOAD_NUMBER_DP_EXEMPLARS,
                PAYLOAD_NUMBER_DP_EXEMPLAR_ATTRS,
            )
        if hd.n > 0:
            var b = RecordBatchBuilder()
            hd.head(b)
            b.add_column(hcount.finish())
            b.add_column(hsum.finish())
            b.add_column(list_column(bc_offs, bc_items.finish()))
            b.add_column(list_column(eb_offs, eb_items.finish()))
            b.add_column(hd.flags.finish())
            b.add_column(hmin.finish())
            b.add_column(hmax.finish())
            bar.arrow_payloads.append(
                self.hist_dps.payload(
                    "histogram-dps-v1",
                    PAYLOAD_HISTOGRAM_DATA_POINTS,
                    histogram_dp_schema(),
                    b,
                    List[DictSpec](),
                )
            )
            _side_tables(
                bar,
                hd,
                self.hist_attrs,
                self.hist_ex,
                self.hist_ex_attrs,
                "histogram",
                PAYLOAD_HISTOGRAM_DP_ATTRS,
                PAYLOAD_HISTOGRAM_DP_EXEMPLARS,
                PAYLOAD_HISTOGRAM_DP_EXEMPLAR_ATTRS,
            )
        if ed.n > 0:
            var b = RecordBatchBuilder()
            ed.head(b)
            b.add_column(ecount.finish())
            b.add_column(esum.finish())
            b.add_column(escale.finish())
            b.add_column(ezero.finish())
            var pc = List[Column]()
            pc.append(epoff.finish())
            pc.append(list_column(epoffs, epitems.finish()))
            b.add_column(struct_column(ed.n, pc^))
            var nc = List[Column]()
            nc.append(enoff.finish())
            nc.append(list_column(enoffs, enitems.finish()))
            b.add_column(struct_column(ed.n, nc^))
            b.add_column(ed.flags.finish())
            b.add_column(emin.finish())
            b.add_column(emax.finish())
            b.add_column(ezt.finish())
            bar.arrow_payloads.append(
                self.exp_dps.payload(
                    "exp-histogram-dps-v1",
                    PAYLOAD_EXP_HISTOGRAM_DATA_POINTS,
                    exp_histogram_dp_schema(),
                    b,
                    List[DictSpec](),
                )
            )
            _side_tables(
                bar,
                ed,
                self.exp_attrs,
                self.exp_ex,
                self.exp_ex_attrs,
                "exp-histogram",
                PAYLOAD_EXP_HISTOGRAM_DP_ATTRS,
                PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLARS,
                PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLAR_ATTRS,
            )
        if sd.n > 0:
            var b = RecordBatchBuilder()
            sd.head(b)
            b.add_column(scount.finish())
            b.add_column(ssum.finish())
            var qc = List[Column]()
            qc.append(sq.finish())
            qc.append(sv.finish())
            b.add_column(list_column(soffs, struct_column(sq.__len__(), qc^)))
            b.add_column(sd.flags.finish())
            bar.arrow_payloads.append(
                self.summary_dps.payload(
                    "summary-dps-v1",
                    PAYLOAD_SUMMARY_DATA_POINTS,
                    summary_dp_schema(),
                    b,
                    List[DictSpec](),
                )
            )
            if sd.attrs.n > 0:
                bar.arrow_payloads.append(
                    self.summary_attrs.payload(
                        "summary-dp-attrs-v1",
                        PAYLOAD_SUMMARY_DP_ATTRS,
                        attrs_schema(32),
                        sd.attrs.finish(),
                        attrs_specs(),
                    )
                )
        if ra.n > 0:
            bar.arrow_payloads.append(
                self.res_attrs.payload(
                    "resource-attrs-v1",
                    PAYLOAD_RESOURCE_ATTRS,
                    attrs_schema(16),
                    ra.finish(),
                    attrs_specs(),
                )
            )
        if sca.n > 0:
            bar.arrow_payloads.append(
                self.scope_attrs.payload(
                    "scope-attrs-v1",
                    PAYLOAD_SCOPE_ATTRS,
                    attrs_schema(16),
                    sca.finish(),
                    attrs_specs(),
                )
            )
        return bar^
