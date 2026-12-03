"""OTel Arrow service messages (arrow_service.proto, package
opentelemetry.proto.experimental.arrow.v1): BatchArrowRecords, ArrowPayload,
BatchStatus, plus the ArrowPayloadType and StatusCode enum values.
"""

from mojo_otel.proto.wire import (
    Reader,
    WT_LEN,
    WT_VARINT,
    bytes_to_string,
    put_bytes_field,
    put_int64_field,
    put_message_field,
    put_string_field,
)

# ArrowPayloadType
comptime PAYLOAD_UNKNOWN = 0
comptime PAYLOAD_RESOURCE_ATTRS = 1
comptime PAYLOAD_SCOPE_ATTRS = 2
comptime PAYLOAD_UNIVARIATE_METRICS = 10
comptime PAYLOAD_NUMBER_DATA_POINTS = 11
comptime PAYLOAD_SUMMARY_DATA_POINTS = 12
comptime PAYLOAD_HISTOGRAM_DATA_POINTS = 13
comptime PAYLOAD_EXP_HISTOGRAM_DATA_POINTS = 14
comptime PAYLOAD_NUMBER_DP_ATTRS = 15
comptime PAYLOAD_SUMMARY_DP_ATTRS = 16
comptime PAYLOAD_HISTOGRAM_DP_ATTRS = 17
comptime PAYLOAD_EXP_HISTOGRAM_DP_ATTRS = 18
comptime PAYLOAD_NUMBER_DP_EXEMPLARS = 19
comptime PAYLOAD_HISTOGRAM_DP_EXEMPLARS = 20
comptime PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLARS = 21
comptime PAYLOAD_NUMBER_DP_EXEMPLAR_ATTRS = 22
comptime PAYLOAD_HISTOGRAM_DP_EXEMPLAR_ATTRS = 23
comptime PAYLOAD_EXP_HISTOGRAM_DP_EXEMPLAR_ATTRS = 24
comptime PAYLOAD_MULTIVARIATE_METRICS = 25
comptime PAYLOAD_METRIC_ATTRS = 26
comptime PAYLOAD_LOGS = 30
comptime PAYLOAD_LOG_ATTRS = 31
comptime PAYLOAD_SPANS = 40
comptime PAYLOAD_SPAN_ATTRS = 41
comptime PAYLOAD_SPAN_EVENTS = 42
comptime PAYLOAD_SPAN_LINKS = 43
comptime PAYLOAD_SPAN_EVENT_ATTRS = 44
comptime PAYLOAD_SPAN_LINK_ATTRS = 45

# StatusCode (BatchStatus.status_code)
comptime STATUS_OK = 0
comptime STATUS_CANCELED = 1
comptime STATUS_INVALID_ARGUMENT = 3
comptime STATUS_DEADLINE_EXCEEDED = 4
comptime STATUS_PERMISSION_DENIED = 7
comptime STATUS_RESOURCE_EXHAUSTED = 8
comptime STATUS_ABORTED = 10
comptime STATUS_INTERNAL = 13
comptime STATUS_UNAVAILABLE = 14
comptime STATUS_UNAUTHENTICATED = 16


struct ArrowPayload(Copyable, Movable):
    var schema_id: String
    var type: Int
    var record: List[UInt8]

    def __init__(out self):
        self.schema_id = String("")
        self.type = 0
        self.record = List[UInt8]()

    def __init__(
        out self, schema_id: String, type: Int, var record: List[UInt8]
    ):
        self.schema_id = schema_id
        self.type = type
        self.record = record^

    def encode(self) -> List[UInt8]:
        var out = List[UInt8]()
        put_string_field(out, 1, self.schema_id)
        put_int64_field(out, 2, Int64(self.type))
        put_bytes_field(out, 3, Span(self.record))
        return out^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> ArrowPayload:
        var r = Reader(data)
        var m = ArrowPayload()
        while not r.at_end():
            var f = 0
            var wt = 0
            r.read_tag(f, wt)
            if f == 1 and wt == WT_LEN:
                m.schema_id = bytes_to_string(r.read_len_bytes())
            elif f == 2 and wt == WT_VARINT:
                m.type = Int(r.read_varint().cast[DType.int32]())
            elif f == 3 and wt == WT_LEN:
                m.record = r.read_len_bytes()
            else:
                r.skip(wt)
        return m^


struct BatchArrowRecords(Copyable, Movable):
    var batch_id: Int64
    var arrow_payloads: List[ArrowPayload]
    var headers: List[UInt8]

    def __init__(out self):
        self.batch_id = 0
        self.arrow_payloads = List[ArrowPayload]()
        self.headers = List[UInt8]()

    def encode(self) -> List[UInt8]:
        var out = List[UInt8]()
        put_int64_field(out, 1, self.batch_id)
        for i in range(len(self.arrow_payloads)):
            var enc = self.arrow_payloads[i].encode()
            put_message_field(out, 2, Span(enc))
        put_bytes_field(out, 3, Span(self.headers))
        return out^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> BatchArrowRecords:
        var r = Reader(data)
        var m = BatchArrowRecords()
        while not r.at_end():
            var f = 0
            var wt = 0
            r.read_tag(f, wt)
            if f == 1 and wt == WT_VARINT:
                m.batch_id = Int64(r.read_varint().cast[DType.int64]())
            elif f == 2 and wt == WT_LEN:
                var b = r.read_len_bytes()
                m.arrow_payloads.append(ArrowPayload.decode(Span(b)))
            elif f == 3 and wt == WT_LEN:
                m.headers = r.read_len_bytes()
            else:
                r.skip(wt)
        return m^


struct BatchStatus(Copyable, Movable):
    var batch_id: Int64
    var status_code: Int
    var status_message: String

    def __init__(out self):
        self.batch_id = 0
        self.status_code = 0
        self.status_message = String("")

    def encode(self) -> List[UInt8]:
        var out = List[UInt8]()
        put_int64_field(out, 1, self.batch_id)
        put_int64_field(out, 2, Int64(self.status_code))
        put_string_field(out, 3, self.status_message)
        return out^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> BatchStatus:
        var r = Reader(data)
        var m = BatchStatus()
        while not r.at_end():
            var f = 0
            var wt = 0
            r.read_tag(f, wt)
            if f == 1 and wt == WT_VARINT:
                m.batch_id = Int64(r.read_varint().cast[DType.int64]())
            elif f == 2 and wt == WT_VARINT:
                m.status_code = Int(r.read_varint().cast[DType.int32]())
            elif f == 3 and wt == WT_LEN:
                m.status_message = bytes_to_string(r.read_len_bytes())
            else:
                r.skip(wt)
        return m^
