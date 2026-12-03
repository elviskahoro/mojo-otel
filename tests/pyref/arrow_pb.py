"""Descriptor-built protobuf classes for arrow_service.proto messages.

Field numbers/types copied from open-telemetry/otel-arrow
proto/opentelemetry/proto/experimental/arrow/v1/arrow_service.proto.
"""
from google.protobuf import descriptor_pb2, descriptor_pool, message_factory

F = descriptor_pb2.FieldDescriptorProto
_fd = descriptor_pb2.FileDescriptorProto()
_fd.name = "arrow_service_test.proto"
_fd.package = "opentelemetry.proto.experimental.arrow.v1"
_fd.syntax = "proto3"

_PT = _fd.enum_type.add()
_PT.name = "ArrowPayloadType"
for n, v in [("UNKNOWN", 0), ("RESOURCE_ATTRS", 1), ("SCOPE_ATTRS", 2),
             ("UNIVARIATE_METRICS", 10), ("NUMBER_DATA_POINTS", 11),
             ("SUMMARY_DATA_POINTS", 12), ("HISTOGRAM_DATA_POINTS", 13),
             ("EXP_HISTOGRAM_DATA_POINTS", 14), ("NUMBER_DP_ATTRS", 15),
             ("SUMMARY_DP_ATTRS", 16), ("HISTOGRAM_DP_ATTRS", 17),
             ("EXP_HISTOGRAM_DP_ATTRS", 18), ("NUMBER_DP_EXEMPLARS", 19),
             ("HISTOGRAM_DP_EXEMPLARS", 20), ("EXP_HISTOGRAM_DP_EXEMPLARS", 21),
             ("NUMBER_DP_EXEMPLAR_ATTRS", 22), ("HISTOGRAM_DP_EXEMPLAR_ATTRS", 23),
             ("EXP_HISTOGRAM_DP_EXEMPLAR_ATTRS", 24), ("MULTIVARIATE_METRICS", 25),
             ("METRIC_ATTRS", 26), ("LOGS", 30), ("LOG_ATTRS", 31), ("SPANS", 40),
             ("SPAN_ATTRS", 41), ("SPAN_EVENTS", 42), ("SPAN_LINKS", 43),
             ("SPAN_EVENT_ATTRS", 44), ("SPAN_LINK_ATTRS", 45)]:
    e = _PT.value.add(); e.name = n; e.number = v

_SC = _fd.enum_type.add()
_SC.name = "StatusCode"
for n, v in [("OK", 0), ("CANCELED", 1), ("INVALID_ARGUMENT", 3),
             ("DEADLINE_EXCEEDED", 4), ("PERMISSION_DENIED", 7),
             ("RESOURCE_EXHAUSTED", 8), ("ABORTED", 10), ("INTERNAL", 13),
             ("UNAVAILABLE", 14), ("UNAUTHENTICATED", 16)]:
    e = _SC.value.add(); e.name = n; e.number = v


def _field(msg, name, num, typ, label=F.LABEL_OPTIONAL, type_name=None):
    f = msg.field.add()
    f.name = name; f.number = num; f.type = typ; f.label = label
    if type_name:
        f.type_name = type_name


_P = ".opentelemetry.proto.experimental.arrow.v1."
_m = _fd.message_type.add(); _m.name = "ArrowPayload"
_field(_m, "schema_id", 1, F.TYPE_STRING)
_field(_m, "type", 2, F.TYPE_ENUM, type_name=_P + "ArrowPayloadType")
_field(_m, "record", 3, F.TYPE_BYTES)
_m = _fd.message_type.add(); _m.name = "BatchArrowRecords"
_field(_m, "batch_id", 1, F.TYPE_INT64)
_field(_m, "arrow_payloads", 2, F.TYPE_MESSAGE, F.LABEL_REPEATED, _P + "ArrowPayload")
_field(_m, "headers", 3, F.TYPE_BYTES)
_m = _fd.message_type.add(); _m.name = "BatchStatus"
_field(_m, "batch_id", 1, F.TYPE_INT64)
_field(_m, "status_code", 2, F.TYPE_ENUM, type_name=_P + "StatusCode")
_field(_m, "status_message", 3, F.TYPE_STRING)

_pool = descriptor_pool.DescriptorPool()
_pool.Add(_fd)
_pfx = "opentelemetry.proto.experimental.arrow.v1."
ArrowPayload = message_factory.GetMessageClass(_pool.FindMessageTypeByName(_pfx + "ArrowPayload"))
BatchArrowRecords = message_factory.GetMessageClass(_pool.FindMessageTypeByName(_pfx + "BatchArrowRecords"))
BatchStatus = message_factory.GetMessageClass(_pool.FindMessageTypeByName(_pfx + "BatchStatus"))
