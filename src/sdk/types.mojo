"""OpenTelemetry data types shared by the SDK and the exporters (SDK-*)."""


struct AnyValue(Copyable, Movable):
    """Subset of the OTLP AnyValue: string, bool, int, double."""

    comptime STR = 0
    comptime BOOL = 1
    comptime INT = 2
    comptime DOUBLE = 3
    comptime BYTES = 4
    var kind: Int
    var s: String
    var i: Int
    var d: Float64
    var b: List[UInt8]

    def __init__(out self, s: String):
        self.kind = Self.STR
        self.s = s
        self.i = 0
        self.d = 0.0
        self.b = List[UInt8]()

    def __init__(out self, b: Bool):
        self.kind = Self.BOOL
        self.s = ""
        self.i = 1 if b else 0
        self.d = 0.0
        self.b = List[UInt8]()

    def __init__(out self, i: Int):
        self.kind = Self.INT
        self.s = ""
        self.i = i
        self.d = 0.0
        self.b = List[UInt8]()

    def __init__(out self, d: Float64):
        self.kind = Self.DOUBLE
        self.s = ""
        self.i = 0
        self.d = d
        self.b = List[UInt8]()

    def __init__(out self, var b: List[UInt8]):
        self.kind = Self.BYTES
        self.s = ""
        self.i = 0
        self.d = 0.0
        self.b = b^


struct KeyValue(Copyable, Movable):
    var key: String
    var value: AnyValue

    def __init__(out self, key: String, value: AnyValue):
        self.key = key
        self.value = value.copy()


struct Severity:
    comptime TRACE = 1
    comptime DEBUG = 5
    comptime INFO = 9
    comptime WARN = 13
    comptime ERROR = 17
    comptime FATAL = 21


struct LogRecord(Copyable, Movable):
    var time_unix_nano: UInt64
    var observed_time_unix_nano: UInt64
    var severity_number: Int
    var severity_text: String
    var body: String
    var attributes: List[KeyValue]
    var trace_id: List[UInt8]  # empty or 16 bytes
    var span_id: List[UInt8]  # empty or 8 bytes

    def __init__(out self, body: String, severity_number: Int = 9):
        self.time_unix_nano = 0
        self.observed_time_unix_nano = 0
        self.severity_number = severity_number
        self.severity_text = ""
        self.body = body
        self.attributes = List[KeyValue]()
        self.trace_id = List[UInt8]()
        self.span_id = List[UInt8]()


struct Resource(Copyable, Movable):
    var attributes: List[KeyValue]

    def __init__(out self):
        self.attributes = List[KeyValue]()


struct Scope(Copyable, Movable):
    var name: String
    var version: String

    def __init__(out self, name: String = "mojo-otel", version: String = "0.1.0"):
        self.name = name
        self.version = version
