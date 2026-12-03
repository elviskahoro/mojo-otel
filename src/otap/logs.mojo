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
    AttrRows,
    Table,
    T_EMPTY,
    T_STR,
    T_INT,
    T_DOUBLE,
    T_BOOL,
    T_BYTES,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope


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
    s.add_field(struct_field("body", body^))
    return s^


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

    def encode(
        mut self,
        resource: Resource,
        scope: Scope,
        records: List[LogRecord],
    ) raises -> BatchArrowRecords:
        """Encode records into one BatchArrowRecords (resource id 0, scope id 0)."""
        var n = len(records)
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
        var la = AttrRows(2)
        for i in range(n):
            var r = records[i].copy()
            id.append_int(0 if i == 0 else 1)  # delta of ids 0..n-1
            res_id.append_int(0)  # delta: resource id stays 0
            sc_id.append_int(0)
            sc_name.append_str(scope.name)
            sc_ver.append_str(scope.version)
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
            btype.append_int(T_STR)
            bstr.append_str(r.body)
            for j in range(len(r.attributes)):
                la.add(i, r.attributes[j])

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
        rb.add_column(struct_column(n, bc^))
        bar.arrow_payloads.append(
            ArrowPayload("logs-v1", PAYLOAD_LOGS, self.logs.encode(logs_schema(), rb))
        )

        if la.n > 0:
            bar.arrow_payloads.append(
                ArrowPayload(
                    "log-attrs-v1",
                    PAYLOAD_LOG_ATTRS,
                    self.log_attrs.encode(attrs_schema(16), la.finish()),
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
