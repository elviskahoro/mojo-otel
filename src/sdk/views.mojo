"""Metric Views (SDK-VIEW-*): select instruments by name pattern (`*`
wildcard, case-insensitive) and kind, then rename, re-describe, filter
attributes or change the aggregation of the resulting stream(s). Registered on
a `MeterProvider` and applied when an instrument is created; every matching
view yields its own stream, and a matching `DROP` view removes the stream.
"""


struct Aggregation:
    comptime DEFAULT = 0
    comptime DROP = 1
    comptime SUM = 2
    comptime LAST_VALUE = 3
    comptime EXPLICIT_HISTOGRAM = 4
    comptime EXPONENTIAL_HISTOGRAM = 5


def _lower(b: UInt8) -> UInt8:
    if b >= 65 and b <= 90:
        return b + 32
    return b


def glob_match(pattern: String, s: String) -> Bool:
    """`*` matches any run of bytes (including none); ASCII case-insensitive."""
    var p = pattern.as_bytes()
    var t = s.as_bytes()
    var pi = 0
    var ti = 0
    var star = -1
    var mark = 0
    while ti < len(t):
        if pi < len(p) and p[pi] == 42:
            star = pi
            mark = ti
            pi += 1
        elif pi < len(p) and _lower(p[pi]) == _lower(t[ti]):
            pi += 1
            ti += 1
        elif star >= 0:
            pi = star + 1
            mark += 1
            ti = mark
        else:
            return False
    while pi < len(p) and p[pi] == 42:
        pi += 1
    return pi == len(p)


struct View(Copyable, Movable):
    var instrument_name: String  # pattern, `*` wildcard
    var instrument_kind: Int  # InstrumentKind, -1 matches any
    var name: String  # "" keeps the instrument name (ignored with a wildcard)
    var description: String  # "" keeps
    var unit: String  # "" keeps
    var has_attribute_keys: Bool
    var attribute_keys: List[String]
    var aggregation: Int
    var bounds: List[Float64]
    var max_size: Int
    var max_scale: Int
    var zero_threshold: Float64

    def __init__(
        out self,
        instrument_name: String = "*",
        instrument_kind: Int = -1,
        name: String = "",
        description: String = "",
        unit: String = "",
    ):
        self.instrument_name = instrument_name
        self.instrument_kind = instrument_kind
        self.name = name
        self.description = description
        self.unit = unit
        self.has_attribute_keys = False
        self.attribute_keys = List[String]()
        self.aggregation = Aggregation.DEFAULT
        self.bounds = List[Float64]()
        self.max_size = 160
        self.max_scale = 20
        self.zero_threshold = 0.0

    def keep_attributes(mut self, var keys: List[String]):
        """Allow-list: all other attributes are dropped (and become exemplar
        filtered attributes)."""
        self.has_attribute_keys = True
        self.attribute_keys = keys^

    def drop(mut self):
        self.aggregation = Aggregation.DROP

    def sum(mut self):
        self.aggregation = Aggregation.SUM

    def last_value(mut self):
        self.aggregation = Aggregation.LAST_VALUE

    def explicit_histogram(mut self, var bounds: List[Float64]):
        self.aggregation = Aggregation.EXPLICIT_HISTOGRAM
        self.bounds = bounds^

    def exponential_histogram(
        mut self,
        max_size: Int = 160,
        max_scale: Int = 20,
        zero_threshold: Float64 = 0.0,
    ):
        self.aggregation = Aggregation.EXPONENTIAL_HISTOGRAM
        self.max_size = max_size
        self.max_scale = max_scale
        self.zero_threshold = zero_threshold

    def is_wildcard(self) -> Bool:
        return self.instrument_name.find("*") != None

    def matches(self, name: String, kind: Int) -> Bool:
        if self.instrument_kind >= 0 and self.instrument_kind != kind:
            return False
        return glob_match(self.instrument_name, name)
