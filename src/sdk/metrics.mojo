"""OpenTelemetry metric data model for the SDK (SDK-METRICS-*).

Gauge, Sum and Histogram (explicit buckets). Resource, Scope and attributes
reuse `mojo_otel.sdk.types`.
"""

from mojo_otel.sdk.types import KeyValue


struct Temporality:
    comptime UNSPECIFIED = 0
    comptime DELTA = 1
    comptime CUMULATIVE = 2


struct MetricKind:
    comptime GAUGE = 1
    comptime SUM = 2
    comptime HISTOGRAM = 3


struct NumberDataPoint(Copyable, Movable):
    """Gauge/Sum data point holding an int or a double value."""

    var start_time_unix_nano: UInt64
    var time_unix_nano: UInt64
    var is_int: Bool
    var int_value: Int
    var double_value: Float64
    var attributes: List[KeyValue]

    def __init__(out self, value: Int, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.is_int = True
        self.int_value = value
        self.double_value = 0.0
        self.attributes = List[KeyValue]()

    def __init__(out self, value: Float64, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.is_int = False
        self.int_value = 0
        self.double_value = value
        self.attributes = List[KeyValue]()


struct HistogramDataPoint(Copyable, Movable):
    """Explicit-bucket histogram data point (len(bucket_counts) =
    len(explicit_bounds) + 1)."""

    var start_time_unix_nano: UInt64
    var time_unix_nano: UInt64
    var count: UInt64
    var sum: Float64
    var bucket_counts: List[UInt64]
    var explicit_bounds: List[Float64]
    var has_min: Bool
    var min: Float64
    var has_max: Bool
    var max: Float64
    var attributes: List[KeyValue]

    def __init__(out self, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.count = 0
        self.sum = 0.0
        self.bucket_counts = List[UInt64]()
        self.explicit_bounds = List[Float64]()
        self.has_min = False
        self.min = 0.0
        self.has_max = False
        self.max = 0.0
        self.attributes = List[KeyValue]()


struct Metric(Copyable, Movable):
    """One metric: `kind` selects number_points (gauge/sum) or
    histogram_points."""

    var name: String
    var description: String
    var unit: String
    var kind: Int
    var temporality: Int
    var is_monotonic: Bool
    var number_points: List[NumberDataPoint]
    var histogram_points: List[HistogramDataPoint]

    def __init__(
        out self,
        name: String,
        kind: Int = MetricKind.GAUGE,
        temporality: Int = Temporality.CUMULATIVE,
        is_monotonic: Bool = False,
    ):
        self.name = name
        self.description = ""
        self.unit = ""
        self.kind = kind
        self.temporality = temporality
        self.is_monotonic = is_monotonic
        self.number_points = List[NumberDataPoint]()
        self.histogram_points = List[HistogramDataPoint]()

    @staticmethod
    def gauge(name: String) -> Metric:
        return Metric(name, MetricKind.GAUGE)

    @staticmethod
    def sum(
        name: String,
        temporality: Int = Temporality.CUMULATIVE,
        is_monotonic: Bool = True,
    ) -> Metric:
        return Metric(name, MetricKind.SUM, temporality, is_monotonic)

    @staticmethod
    def histogram(
        name: String, temporality: Int = Temporality.CUMULATIVE
    ) -> Metric:
        return Metric(name, MetricKind.HISTOGRAM, temporality)

    def point_count(self) -> Int:
        if self.kind == MetricKind.HISTOGRAM:
            return len(self.histogram_points)
        return len(self.number_points)
