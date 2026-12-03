"""OTAP metrics encoder (OTAP-METRIC-*): SDK metrics to Arrow IPC payloads.

Produces UNIVARIATE_METRICS, NUMBER_DATA_POINTS, HISTOGRAM_DATA_POINTS,
NUMBER_DP_ATTRS, HISTOGRAM_DP_ATTRS and RESOURCE_ATTRS (OTAP spec 5.3, 5.4).
Id columns use the default transport encodings (spec 6.4): `id` delta,
data point `parent_id` delta (rows are ordered by parent), attribute
`parent_id` quasi-delta (U16 for RESOURCE_ATTRS, U32 for *_DP_ATTRS).
No `encoding` metadata. Each payload type has its own schema_id and its own
persistent IPC stream (schema sent once).

Gauge and Sum share NUMBER_DATA_POINTS. Not implemented: Summary,
ExponentialHistogram, exemplars, METRIC_ATTRS, flags.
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
)
from mojo_otel.otap.common import (
    attrs_schema,
    AttrRows,
    Table,
    T_EMPTY,
    T_STR,
    T_INT,
    T_DOUBLE,
    T_BOOL,
    T_BYTES,
)
from mojo_otel.sdk.metrics import Metric, MetricKind
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope


# metric_type enum (otel-arrow MetricType).
comptime MT_GAUGE = 1
comptime MT_SUM = 2
comptime MT_HISTOGRAM = 3


def metrics_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("id", 16, False))
    var res = List[Field]()
    res.append(int_field("id", 16, False))
    s.add_field(struct_field("resource", res^))
    var sc = List[Field]()
    sc.append(int_field("id", 16, False))
    sc.append(utf8_field("name"))
    sc.append(utf8_field("version"))
    s.add_field(struct_field("scope", sc^))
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
    s.add_field(float64_field("min"))
    s.add_field(float64_field("max"))
    return s^


struct OtapMetricsEncoder(Movable):
    var metrics: Table
    var number_dps: Table
    var hist_dps: Table
    var number_attrs: Table
    var hist_attrs: Table
    var res_attrs: Table
    var next_batch_id: Int64

    def __init__(out self):
        self.metrics = Table()
        self.number_dps = Table()
        self.hist_dps = Table()
        self.number_attrs = Table()
        self.hist_attrs = Table()
        self.res_attrs = Table()
        self.next_batch_id = 0

    def encode(
        mut self,
        resource: Resource,
        scope: Scope,
        metrics: List[Metric],
    ) raises -> BatchArrowRecords:
        """Encode metrics into one BatchArrowRecords (resource id 0, scope id 0).

        Metric ids are the positions in `metrics`; data point ids restart at 0
        per batch and are assigned in metric order."""
        var n = len(metrics)
        var bar = BatchArrowRecords()
        bar.batch_id = self.next_batch_id
        self.next_batch_id += 1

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

        var nid = ArrayBuilder.fixed(4)
        var npar = ArrayBuilder.fixed(2)
        var nstart = ArrayBuilder.fixed(8)
        var ntime = ArrayBuilder.fixed(8)
        var nint = ArrayBuilder.fixed(8)
        var ndbl = ArrayBuilder.fixed(8)
        var na = AttrRows(4)
        var nn = 0
        var nprev = 0

        var hid = ArrayBuilder.fixed(4)
        var hpar = ArrayBuilder.fixed(2)
        var hstart = ArrayBuilder.fixed(8)
        var htime = ArrayBuilder.fixed(8)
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
        var ha = AttrRows(4)
        var hn = 0
        var hprev = 0

        for i in range(n):
            var m = metrics[i].copy()
            id.append_int(0 if i == 0 else 1)  # delta of ids 0..n-1
            res_id.append_int(0)
            sc_id.append_int(0)
            sc_name.append_str(scope.name)
            sc_ver.append_str(scope.version)
            mname.append_str(m.name)
            if m.description.byte_length() > 0:
                mdesc.append_str(m.description)
            else:
                mdesc.append_null()
            if m.unit.byte_length() > 0:
                munit.append_str(m.unit)
            else:
                munit.append_null()
            if m.kind == MetricKind.GAUGE:
                mtype.append_int(MT_GAUGE)
                mtemp.append_null()
                mmono.append_null()
            elif m.kind == MetricKind.SUM:
                mtype.append_int(MT_SUM)
                mtemp.append_int(m.temporality)
                mmono.append_bool(m.is_monotonic)
            else:
                mtype.append_int(MT_HISTOGRAM)
                mtemp.append_int(m.temporality)
                mmono.append_null()

            if m.kind == MetricKind.HISTOGRAM:
                for j in range(len(m.histogram_points)):
                    var p = m.histogram_points[j].copy()
                    hid.append_int(0 if hn == 0 else 1)
                    hpar.append_int(i - hprev)  # delta; rows sorted by parent
                    hprev = i
                    hstart.append_int(Int(p.start_time_unix_nano))
                    htime.append_int(Int(p.time_unix_nano))
                    hcount.append_int(Int(p.count))
                    hsum.append_f64(p.sum)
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
                    for k in range(len(p.attributes)):
                        ha.add(hn, p.attributes[k])
                    hn += 1
            else:
                for j in range(len(m.number_points)):
                    var p = m.number_points[j].copy()
                    nid.append_int(0 if nn == 0 else 1)
                    npar.append_int(i - nprev)
                    nprev = i
                    nstart.append_int(Int(p.start_time_unix_nano))
                    ntime.append_int(Int(p.time_unix_nano))
                    if p.is_int:
                        nint.append_int(p.int_value)
                        ndbl.append_null()
                    else:
                        nint.append_null()
                        ndbl.append_f64(p.double_value)
                    for k in range(len(p.attributes)):
                        na.add(nn, p.attributes[k])
                    nn += 1

        var rb = RecordBatchBuilder()
        rb.add_column(id.finish())
        var rc = List[Column]()
        rc.append(res_id.finish())
        rb.add_column(struct_column(n, rc^))
        var scc = List[Column]()
        scc.append(sc_id.finish())
        scc.append(sc_name.finish())
        scc.append(sc_ver.finish())
        rb.add_column(struct_column(n, scc^))
        rb.add_column(mtype.finish())
        rb.add_column(mname.finish())
        rb.add_column(mdesc.finish())
        rb.add_column(munit.finish())
        rb.add_column(mtemp.finish())
        rb.add_column(mmono.finish())
        bar.arrow_payloads.append(
            ArrowPayload(
                "metrics-v1",
                PAYLOAD_UNIVARIATE_METRICS,
                self.metrics.encode(metrics_schema(), rb),
            )
        )

        if nn > 0:
            var nb = RecordBatchBuilder()
            nb.add_column(nid.finish())
            nb.add_column(npar.finish())
            nb.add_column(nstart.finish())
            nb.add_column(ntime.finish())
            nb.add_column(nint.finish())
            nb.add_column(ndbl.finish())
            bar.arrow_payloads.append(
                ArrowPayload(
                    "number-dps-v1",
                    PAYLOAD_NUMBER_DATA_POINTS,
                    self.number_dps.encode(number_dp_schema(), nb),
                )
            )
        if na.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "number-dp-attrs-v1",
                    PAYLOAD_NUMBER_DP_ATTRS,
                    self.number_attrs.encode(attrs_schema(32), na.finish()),
                )
            )
        if hn > 0:
            var hb = RecordBatchBuilder()
            hb.add_column(hid.finish())
            hb.add_column(hpar.finish())
            hb.add_column(hstart.finish())
            hb.add_column(htime.finish())
            hb.add_column(hcount.finish())
            hb.add_column(hsum.finish())
            hb.add_column(list_column(bc_offs, bc_items.finish()))
            hb.add_column(list_column(eb_offs, eb_items.finish()))
            hb.add_column(hmin.finish())
            hb.add_column(hmax.finish())
            bar.arrow_payloads.append(
                ArrowPayload(
                    "histogram-dps-v1",
                    PAYLOAD_HISTOGRAM_DATA_POINTS,
                    self.hist_dps.encode(histogram_dp_schema(), hb),
                )
            )
        if ha.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "histogram-dp-attrs-v1",
                    PAYLOAD_HISTOGRAM_DP_ATTRS,
                    self.hist_attrs.encode(attrs_schema(32), ha.finish()),
                )
            )
        var ra = AttrRows(2)
        for j in range(len(resource.attributes)):
            ra.add(0, resource.attributes[j])
        if ra.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "resource-attrs-v1",
                    PAYLOAD_RESOURCE_ATTRS,
                    self.res_attrs.encode(attrs_schema(16), ra.finish()),
                )
            )
        return bar^
