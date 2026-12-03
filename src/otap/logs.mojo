"""OTAP logs encoder (OTAP-LOGS-*): SDK log records to Arrow IPC payloads.

Produces the LOGS, LOG_ATTRS, RESOURCE_ATTRS and SCOPE_ATTRS tables of the
OTel Arrow protocol (otel-arrow docs/otap-spec.md, section 5.1 and 5.4).
Id columns use the default transport encodings (spec 6.4: delta for `id`,
quasi-delta for `parent_id`, no metadata), AnyValue type codes
follow the reference implementation (docs/decisions.md).

One `OtapLogsEncoder` owns one persistent Arrow IPC stream per payload type:
the schema message is sent with the first batch only.
"""

from mojo_otel.arrow import *
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    PAYLOAD_LOGS,
    PAYLOAD_LOG_ATTRS,
    PAYLOAD_RESOURCE_ATTRS,
    PAYLOAD_SCOPE_ATTRS,
)
from mojo_otel.otap.common import (
    attrs_schema,
    attrs_specs,
    dspec,
    DictSpec,
    AttrRows,
    Table,
    id_delta,
    T_EMPTY,
    T_STR,
    T_INT,
    T_DOUBLE,
    T_BOOL,
    T_BYTES,
    T_MAP,
    T_SLICE,
)
from mojo_otel.otap.cbor import encode_cbor
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope


def logs_schema() -> Schema:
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
    s.add_field(timestamp_field("time_unix_nano"))
    s.add_field(timestamp_field("observed_time_unix_nano"))
    s.add_field(fixed_binary_field("trace_id", 16))
    s.add_field(fixed_binary_field("span_id", 8))
    s.add_field(int_field("severity_number", 32, True))
    s.add_field(utf8_field("severity_text"))
    var body = List[Field]()
    body.append(int_field("type", 8, False, nullable=False))
    body.append(utf8_field("str"))
    body.append(int_field("int", 64, True))
    body.append(float64_field("double"))
    body.append(bool_field("bool"))
    body.append(binary_field("bytes"))
    body.append(binary_field("ser"))  # CBOR for map (5) / slice (6) bodies
    s.add_field(struct_field("body", body^))
    return s^


def logs_specs() -> List[DictSpec]:
    var l = List[DictSpec]()
    l.append(dspec("scope.name"))
    l.append(dspec("scope.version"))
    l.append(dspec("trace_id"))
    l.append(dspec("span_id"))
    l.append(dspec("severity_number"))
    l.append(dspec("severity_text"))
    l.append(dspec("body.str", 16))
    l.append(dspec("body.int", 16))
    l.append(dspec("body.bytes", 16))
    l.append(dspec("body.ser", 16))
    return l^


struct OtapLogsEncoder(Movable):
    var logs: Table
    var log_attrs: Table
    var res_attrs: Table
    var scope_attrs: Table
    var next_batch_id: Int64

    def __init__(out self):
        self.logs = Table()
        self.log_attrs = Table()
        self.res_attrs = Table()
        self.scope_attrs = Table()
        self.next_batch_id = 0

    def set_dictionaries(mut self, on: Bool):
        """Disable dictionary encoding (plain columns), e.g. as a size baseline."""
        self.logs.dictionaries = on
        self.log_attrs.dictionaries = on
        self.res_attrs.dictionaries = on
        self.scope_attrs.dictionaries = on

    def encode(
        mut self,
        resource: Resource,
        scope: Scope,
        records: List[LogRecord],
    ) raises -> BatchArrowRecords:
        """Encode records into one BatchArrowRecords (resource id 0, scope id 0)."""
        var g = LogGroup(resource, scope)
        g.records = records.copy()
        var gs = List[LogGroup]()
        gs.append(g^)
        return self.encode_groups(gs)

    def encode_groups(mut self, groups: List[LogGroup]) raises -> BatchArrowRecords:
        """Encode the records of `groups` into one BatchArrowRecords. Each
        non-empty group gets its own resource id and scope id (delta encoded),
        RESOURCE_ATTRS / SCOPE_ATTRS rows keyed by them."""
        var n = 0
        for g in range(len(groups)):
            n += len(groups[g].records)
        var bar = BatchArrowRecords()
        bar.batch_id = self.next_batch_id
        self.next_batch_id += 1

        var id = ArrayBuilder.fixed(2)
        var res_id = ArrayBuilder.fixed(2)
        var sc_id = ArrayBuilder.fixed(2)
        var sc_name = ArrayBuilder.varlen()
        var sc_ver = ArrayBuilder.varlen()
        var ts = ArrayBuilder.fixed(8)
        var ots = ArrayBuilder.fixed(8)
        var tid = ArrayBuilder.fixed(16)
        var sid = ArrayBuilder.fixed(8)
        var sev = ArrayBuilder.fixed(4)
        var sevt = ArrayBuilder.varlen()
        var btype = ArrayBuilder.fixed(1)
        var bstr = ArrayBuilder.varlen()
        var bint = ArrayBuilder.fixed(8)
        var bdbl = ArrayBuilder.fixed(8)
        var bbool = ArrayBuilder.boolean()
        var bbytes = ArrayBuilder.varlen()
        var bser = ArrayBuilder.varlen()
        var la = AttrRows(2)
        var ra = AttrRows(2)
        var sca = AttrRows(2)
        var i = 0
        var gn = 0
        for gi in range(len(groups)):
          ref grp = groups[gi]
          if len(grp.records) == 0:
              continue
          for j in range(len(grp.resource.attributes)):
              ra.add(gn, grp.resource.attributes[j])
          for j in range(len(grp.scope.attributes)):
              sca.add(gn, grp.scope.attributes[j])
          for k in range(len(grp.records)):
            ref r = grp.records[k]
            id.append_int(0 if i == 0 else 1)  # delta of ids 0..n-1
            res_id.append_int(id_delta(i, k == 0))
            sc_id.append_int(id_delta(i, k == 0))
            sc_name.append_str(grp.scope.name)
            sc_ver.append_str(grp.scope.version)
            ts.append_int(Int(r.time_unix_nano))
            ots.append_int(Int(r.observed_time_unix_nano))
            if len(r.trace_id) == 16:
                tid.append_fixed(r.trace_id)
            else:
                tid.append_null()
            if len(r.span_id) == 8:
                sid.append_fixed(r.span_id)
            else:
                sid.append_null()
            sev.append_int(r.severity_number)
            if r.severity_text.byte_length() > 0:
                sevt.append_str(r.severity_text)
            else:
                sevt.append_null()
            var bk = AnyValue.STR if not r.has_body_value else r.body_value.kind
            var bt = T_STR
            if bk == AnyValue.INT:
                bt = T_INT
            elif bk == AnyValue.DOUBLE:
                bt = T_DOUBLE
            elif bk == AnyValue.BOOL:
                bt = T_BOOL
            elif bk == AnyValue.BYTES:
                bt = T_BYTES
            elif bk == AnyValue.MAP:
                bt = T_MAP
            elif bk == AnyValue.ARRAY:
                bt = T_SLICE
            elif bk == AnyValue.EMPTY:
                bt = T_EMPTY
            btype.append_int(bt)
            if bt == T_STR:
                bstr.append_str(r.body_value.s if r.has_body_value else r.body)
            else:
                bstr.append_null()
            if bt == T_INT:
                bint.append_int(r.body_value.i)
            else:
                bint.append_null()
            if bt == T_DOUBLE:
                bdbl.append_f64(r.body_value.d)
            else:
                bdbl.append_null()
            if bt == T_BOOL:
                bbool.append_bool(r.body_value.i != 0)
            else:
                bbool.append_null()
            if bt == T_BYTES:
                bbytes.append_bytes(r.body_value.b)
            else:
                bbytes.append_null()
            if bt == T_MAP or bt == T_SLICE:
                bser.append_bytes(encode_cbor(r.body_value))
            else:
                bser.append_null()
            for j in range(len(r.attributes)):
                la.add(i, r.attributes[j])
            i += 1
          gn += 1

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
        rb.add_column(ts.finish())
        rb.add_column(ots.finish())
        rb.add_column(tid.finish())
        rb.add_column(sid.finish())
        rb.add_column(sev.finish())
        rb.add_column(sevt.finish())
        var bc = List[Column]()
        bc.append(btype.finish())
        bc.append(bstr.finish())
        bc.append(bint.finish())
        bc.append(bdbl.finish())
        bc.append(bbool.finish())
        bc.append(bbytes.finish())
        bc.append(bser.finish())
        rb.add_column(struct_column(n, bc^))
        bar.arrow_payloads.append(
            self.logs.payload("logs-v1", PAYLOAD_LOGS, logs_schema(), rb, logs_specs())
        )

        if la.n > 0:
            bar.arrow_payloads.append(
                self.log_attrs.payload(
                    "log-attrs-v1",
                    PAYLOAD_LOG_ATTRS,
                    attrs_schema(16),
                    la.finish(),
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
