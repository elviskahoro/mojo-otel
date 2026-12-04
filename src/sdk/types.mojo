"""OpenTelemetry data types shared by the SDK and the exporters (SDK-*)."""

from std.memory import ArcPointer


struct AnyValue(Copyable, Movable):
    """Subset of the OTLP AnyValue: string, bool, int, double."""

    comptime STR = 0
    comptime BOOL = 1
    comptime INT = 2
    comptime DOUBLE = 3
    comptime BYTES = 4
    comptime ARRAY = 5
    comptime MAP = 6
    comptime EMPTY = 7  # unset AnyValue (OTLP `{}`, OTAP type 0, CBOR null)
    var kind: Int
    var s: String
    var i: Int
    var d: Float64
    var b: List[UInt8]
    # ARRAY: items; MAP: keys[i] -> items[i] (insertion order preserved).
    var items: List[ArcPointer[AnyValue]]
    var keys: List[String]

    def __init__(out self, s: String):
        self.kind = Self.STR
        self.s = s
        self.i = 0
        self.d = 0.0
        self.b = List[UInt8]()
        self.items = List[ArcPointer[AnyValue]]()
        self.keys = List[String]()

    def __init__(out self, b: Bool):
        self.kind = Self.BOOL
        self.s = ""
        self.i = 1 if b else 0
        self.d = 0.0
        self.b = List[UInt8]()
        self.items = List[ArcPointer[AnyValue]]()
        self.keys = List[String]()

    def __init__(out self, i: Int):
        self.kind = Self.INT
        self.s = ""
        self.i = i
        self.d = 0.0
        self.b = List[UInt8]()
        self.items = List[ArcPointer[AnyValue]]()
        self.keys = List[String]()

    def __init__(out self, d: Float64):
        self.kind = Self.DOUBLE
        self.s = ""
        self.i = 0
        self.d = d
        self.b = List[UInt8]()
        self.items = List[ArcPointer[AnyValue]]()
        self.keys = List[String]()

    def __init__(out self, var b: List[UInt8]):
        self.kind = Self.BYTES
        self.s = ""
        self.i = 0
        self.d = 0.0
        self.b = b^
        self.items = List[ArcPointer[AnyValue]]()
        self.keys = List[String]()

    @staticmethod
    def empty() -> AnyValue:
        """The empty (unset) value: OTLP `{}`, OTAP type 0, CBOR null."""
        var v = AnyValue(0)
        v.kind = Self.EMPTY
        return v^

    @staticmethod
    def from_u64(v: UInt64) -> AnyValue:
        """OTLP has no unsigned integer: values up to Int64.MAX are INT, larger
        ones become their decimal STRING (lossless; a double would round)."""
        if v <= UInt64(9223372036854775807):
            return AnyValue(Int(v))
        return AnyValue(String(v))

    @staticmethod
    def array() -> AnyValue:
        """Empty array value; fill with `append`."""
        var v = AnyValue(0)
        v.kind = Self.ARRAY
        return v^

    @staticmethod
    def map() -> AnyValue:
        """Empty map (kvlist) value; fill with `put`."""
        var v = AnyValue(0)
        v.kind = Self.MAP
        return v^

    def append(mut self, v: AnyValue):
        """Append an item to an ARRAY."""
        self.items.append(ArcPointer(v.copy()))

    def put(mut self, key: String, v: AnyValue):
        """Add a key/value entry to a MAP."""
        self.keys.append(key)
        self.items.append(ArcPointer(v.copy()))


struct KeyValue(Copyable, Movable):
    var key: String
    var value: AnyValue

    def __init__(out self, key: String, value: AnyValue):
        self.key = key
        self.value = value.copy()

    def __init__(out self, *, var key: String, var value: AnyValue):
        """Move constructor for decoders (BENCH-053: no AnyValue deep copy)."""
        self.key = key^
        self.value = value^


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
    var body_value: AnyValue  # used instead of `body` when has_body_value
    var has_body_value: Bool
    var attributes: List[KeyValue]
    var trace_id: List[UInt8]  # empty or 16 bytes
    var span_id: List[UInt8]  # empty or 8 bytes
    var flags: UInt32
    var dropped_attributes_count: Int
    var event_name: String  # OTLP LogRecord.event_name (field 12)

    def __init__(out self, body: String, severity_number: Int = 9):
        self.time_unix_nano = 0
        self.observed_time_unix_nano = 0
        self.severity_number = severity_number
        self.severity_text = ""
        self.body = body
        self.body_value = AnyValue(0)
        self.has_body_value = False
        self.attributes = List[KeyValue]()
        self.trace_id = List[UInt8]()
        self.span_id = List[UInt8]()
        self.flags = 0
        self.dropped_attributes_count = 0
        self.event_name = ""

    def set_body(mut self, v: AnyValue):
        """Use any AnyValue (scalar, bytes, array, map) as the body."""
        self.body_value = v.copy()
        self.has_body_value = True

    def body_any(self) -> AnyValue:
        if self.has_body_value:
            return self.body_value.copy()
        return AnyValue(self.body)


struct Resource(Copyable, Movable):
    var attributes: List[KeyValue]
    var schema_url: String
    var dropped_attributes_count: Int

    def __init__(out self):
        self.attributes = List[KeyValue]()
        self.schema_url = ""
        self.dropped_attributes_count = 0


struct Scope(Copyable, Movable):
    var name: String
    var version: String
    var attributes: List[KeyValue]
    var schema_url: String
    var dropped_attributes_count: Int

    def __init__(out self, name: String = "mojo-otel", version: String = "0.1.0"):
        self.name = name
        self.version = version
        self.attributes = List[KeyValue]()
        self.schema_url = ""
        self.dropped_attributes_count = 0

    def same_as(self, o: Scope) -> Bool:
        """Equal name, version, attributes, schema URL and dropped count."""
        if (
            self.name != o.name
            or self.version != o.version
            or self.schema_url != o.schema_url
            or self.dropped_attributes_count != o.dropped_attributes_count
            or len(self.attributes) != len(o.attributes)
        ):
            return False
        for i in range(len(self.attributes)):
            if self.attributes[i].key != o.attributes[i].key:
                return False
            if not any_equal(self.attributes[i].value, o.attributes[i].value):
                return False
        return True


def id_is_set(b: List[UInt8]) -> Bool:
    """A trace / span id is present when non-empty and not all zero bytes. The
    real Collector (pdata `TraceID.IsEmpty`) treats an all-zero id exactly as an
    absent one on every wire format, so the SDK model has one representation of
    "no id": the empty list."""
    for x in b:
        if x != 0:
            return True
    return False


def norm_id(b: List[UInt8]) -> List[UInt8]:
    """`b`, or the empty list when it is all zero (see `id_is_set`)."""
    if id_is_set(b):
        return b.copy()
    return List[UInt8]()


def any_equal(a: AnyValue, b: AnyValue) -> Bool:
    """Structural equality of two AnyValues."""
    if a.kind != b.kind:
        return False
    var k = a.kind
    if k == AnyValue.STR:
        return a.s == b.s
    if k == AnyValue.BOOL or k == AnyValue.INT:
        return a.i == b.i
    if k == AnyValue.DOUBLE:
        return a.d == b.d
    if k == AnyValue.BYTES:
        if len(a.b) != len(b.b):
            return False
        for i in range(len(a.b)):
            if a.b[i] != b.b[i]:
                return False
        return True
    if k == AnyValue.EMPTY:
        return True
    if len(a.items) != len(b.items):
        return False
    for i in range(len(a.items)):
        if k == AnyValue.MAP and a.keys[i] != b.keys[i]:
            return False
        if not any_equal(a.items[i][], b.items[i][]):
            return False
    return True


struct LogGroup(Copyable, Movable):
    """Log records sharing one resource and instrumentation scope."""

    var resource: Resource
    var scope: Scope
    var records: List[LogRecord]

    def __init__(out self, resource: Resource, scope: Scope):
        self.resource = resource.copy()
        self.scope = scope.copy()
        self.records = List[LogRecord]()
