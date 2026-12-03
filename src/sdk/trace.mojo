"""Trace data types shared by the OTAP and OTLP trace encoders (SDK-TRACE-*).

Reuses KeyValue/AnyValue/Resource/Scope from `sdk.types`.
"""

from mojo_otel.sdk.types import KeyValue, Resource, Scope


struct SpanKind:
    comptime UNSPECIFIED = 0
    comptime INTERNAL = 1
    comptime SERVER = 2
    comptime CLIENT = 3
    comptime PRODUCER = 4
    comptime CONSUMER = 5


struct StatusCode:
    comptime UNSET = 0
    comptime OK = 1
    comptime ERROR = 2


struct Status(Copyable, Movable):
    var code: Int
    var message: String

    def __init__(out self, code: Int = 0, message: String = ""):
        self.code = code
        self.message = message


struct SpanEvent(Copyable, Movable):
    var time_unix_nano: UInt64
    var name: String
    var attributes: List[KeyValue]
    var dropped_attributes_count: Int

    def __init__(out self, name: String, time_unix_nano: UInt64 = 0):
        self.time_unix_nano = time_unix_nano
        self.name = name
        self.attributes = List[KeyValue]()
        self.dropped_attributes_count = 0


struct SpanLink(Copyable, Movable):
    var trace_id: List[UInt8]  # 16 bytes
    var span_id: List[UInt8]  # 8 bytes
    var trace_state: String
    var attributes: List[KeyValue]
    var dropped_attributes_count: Int
    var flags: UInt32

    def __init__(out self, var trace_id: List[UInt8], var span_id: List[UInt8]):
        self.trace_id = trace_id^
        self.span_id = span_id^
        self.trace_state = ""
        self.attributes = List[KeyValue]()
        self.dropped_attributes_count = 0
        self.flags = 0


struct Span(Copyable, Movable):
    var trace_id: List[UInt8]  # 16 bytes
    var span_id: List[UInt8]  # 8 bytes
    var parent_span_id: List[UInt8]  # empty or 8 bytes
    var trace_state: String
    var name: String
    var kind: Int
    var start_time_unix_nano: UInt64
    var end_time_unix_nano: UInt64
    var attributes: List[KeyValue]
    var events: List[SpanEvent]
    var links: List[SpanLink]
    var status: Status
    var dropped_attributes_count: Int
    var dropped_events_count: Int
    var dropped_links_count: Int
    var flags: UInt32
    # Instrumentation scope of the tracer that made the span; exporters group
    # spans by (resource, scope) when `has_scope` is set (else group 0).
    var scope: Scope
    var has_scope: Bool

    def __init__(
        out self,
        name: String,
        var trace_id: List[UInt8],
        var span_id: List[UInt8],
        kind: Int = 1,
    ):
        self.trace_id = trace_id^
        self.span_id = span_id^
        self.parent_span_id = List[UInt8]()
        self.trace_state = ""
        self.name = name
        self.kind = kind
        self.start_time_unix_nano = 0
        self.end_time_unix_nano = 0
        self.attributes = List[KeyValue]()
        self.events = List[SpanEvent]()
        self.links = List[SpanLink]()
        self.status = Status()
        self.dropped_attributes_count = 0
        self.dropped_events_count = 0
        self.dropped_links_count = 0
        self.flags = 0
        self.scope = Scope()
        self.has_scope = False


struct SpanGroup(Copyable, Movable):
    """Spans sharing one resource and instrumentation scope."""

    var resource: Resource
    var scope: Scope
    var spans: List[Span]

    def __init__(out self, resource: Resource, scope: Scope):
        self.resource = resource.copy()
        self.scope = scope.copy()
        self.spans = List[Span]()
