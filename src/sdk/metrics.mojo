"""OpenTelemetry metric data model for the SDK (SDK-METRICS-*).

Gauge, Sum, Histogram (explicit buckets), ExponentialHistogram and Summary,
with exemplars on number/histogram/exponential-histogram points. Resource, Scope and attributes
reuse `mojo_otel.sdk.types`.
"""

from mojo_otel.sdk.types import KeyValue, Resource, Scope


struct Temporality:
    comptime UNSPECIFIED = 0
    comptime DELTA = 1
    comptime CUMULATIVE = 2


struct MetricKind:
    comptime GAUGE = 1
    comptime SUM = 2
    comptime HISTOGRAM = 3
    comptime EXP_HISTOGRAM = 4
    comptime SUMMARY = 5


struct Exemplar(Copyable, Movable):
    """Sample measurement attached to a data point. `trace_id` (16 bytes) and
    `span_id` (8 bytes) are absent when empty. `has_value` False means the
    OTLP value oneof is unset."""

    var time_unix_nano: UInt64
    var has_value: Bool
    var is_int: Bool
    var int_value: Int
    var double_value: Float64
    var trace_id: List[UInt8]
    var span_id: List[UInt8]
    var filtered_attributes: List[KeyValue]

    def __init__(out self, value: Int, time_unix_nano: UInt64 = 0):
        self.time_unix_nano = time_unix_nano
        self.has_value = True
        self.is_int = True
        self.int_value = value
        self.double_value = 0.0
        self.trace_id = List[UInt8]()
        self.span_id = List[UInt8]()
        self.filtered_attributes = List[KeyValue]()

    def __init__(out self, value: Float64, time_unix_nano: UInt64 = 0):
        self.time_unix_nano = time_unix_nano
        self.has_value = True
        self.is_int = False
        self.int_value = 0
        self.double_value = value
        self.trace_id = List[UInt8]()
        self.span_id = List[UInt8]()
        self.filtered_attributes = List[KeyValue]()

    def __init__(out self, *, time_unix_nano: UInt64):
        self.time_unix_nano = time_unix_nano
        self.has_value = False
        self.is_int = False
        self.int_value = 0
        self.double_value = 0.0
        self.trace_id = List[UInt8]()
        self.span_id = List[UInt8]()
        self.filtered_attributes = List[KeyValue]()


struct ValueAtQuantile(Copyable, Movable):
    var quantile: Float64
    var value: Float64

    def __init__(out self, quantile: Float64, value: Float64):
        self.quantile = quantile
        self.value = value


struct ExpHistogramBuckets(Copyable, Movable):
    """Positive or negative side of an exponential histogram: bucket i covers
    index `offset + i`. Empty `bucket_counts` means no buckets."""

    var offset: Int
    var bucket_counts: List[UInt64]

    def __init__(out self):
        self.offset = 0
        self.bucket_counts = List[UInt64]()


struct NumberDataPoint(Copyable, Movable):
    """Gauge/Sum data point holding an int or a double value."""

    var start_time_unix_nano: UInt64
    var time_unix_nano: UInt64
    var is_int: Bool
    var int_value: Int
    var double_value: Float64
    var attributes: List[KeyValue]
    var flags: UInt32
    var exemplars: List[Exemplar]

    def __init__(out self, value: Int, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.is_int = True
        self.int_value = value
        self.double_value = 0.0
        self.attributes = List[KeyValue]()
        self.flags = 0
        self.exemplars = List[Exemplar]()

    def __init__(out self, value: Float64, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.is_int = False
        self.int_value = 0
        self.double_value = value
        self.attributes = List[KeyValue]()
        self.flags = 0
        self.exemplars = List[Exemplar]()


struct HistogramDataPoint(Copyable, Movable):
    """Explicit-bucket histogram data point (len(bucket_counts) =
    len(explicit_bounds) + 1)."""

    var start_time_unix_nano: UInt64
    var time_unix_nano: UInt64
    var count: UInt64
    var has_sum: Bool  # OTLP `sum` is optional; True (default) = present
    var sum: Float64
    var bucket_counts: List[UInt64]
    var explicit_bounds: List[Float64]
    var has_min: Bool
    var min: Float64
    var has_max: Bool
    var max: Float64
    var attributes: List[KeyValue]
    var flags: UInt32
    var exemplars: List[Exemplar]

    def __init__(out self, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.count = 0
        self.has_sum = True
        self.sum = 0.0
        self.bucket_counts = List[UInt64]()
        self.explicit_bounds = List[Float64]()
        self.has_min = False
        self.min = 0.0
        self.has_max = False
        self.max = 0.0
        self.attributes = List[KeyValue]()
        self.flags = 0
        self.exemplars = List[Exemplar]()


struct ExpHistogramDataPoint(Copyable, Movable):
    """Exponential histogram data point (scale, zero bucket, positive and
    negative buckets)."""

    var start_time_unix_nano: UInt64
    var time_unix_nano: UInt64
    var count: UInt64
    var has_sum: Bool  # OTLP `sum` is optional; True (default) = present
    var sum: Float64
    var scale: Int
    var zero_count: UInt64
    var zero_threshold: Float64
    var positive: ExpHistogramBuckets
    var negative: ExpHistogramBuckets
    var has_min: Bool
    var min: Float64
    var has_max: Bool
    var max: Float64
    var attributes: List[KeyValue]
    var flags: UInt32
    var exemplars: List[Exemplar]

    def __init__(out self, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.count = 0
        self.has_sum = True
        self.sum = 0.0
        self.scale = 0
        self.zero_count = 0
        self.zero_threshold = 0.0
        self.positive = ExpHistogramBuckets()
        self.negative = ExpHistogramBuckets()
        self.has_min = False
        self.min = 0.0
        self.has_max = False
        self.max = 0.0
        self.attributes = List[KeyValue]()
        self.flags = 0
        self.exemplars = List[Exemplar]()


struct SummaryDataPoint(Copyable, Movable):
    var start_time_unix_nano: UInt64
    var time_unix_nano: UInt64
    var count: UInt64
    var sum: Float64
    var quantiles: List[ValueAtQuantile]
    var attributes: List[KeyValue]
    var flags: UInt32

    def __init__(out self, time_unix_nano: UInt64 = 0):
        self.start_time_unix_nano = 0
        self.time_unix_nano = time_unix_nano
        self.count = 0
        self.sum = 0.0
        self.quantiles = List[ValueAtQuantile]()
        self.attributes = List[KeyValue]()
        self.flags = 0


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
    var exp_histogram_points: List[ExpHistogramDataPoint]
    var summary_points: List[SummaryDataPoint]
    # Metric-level attributes (OTLP `metadata`); encoded as METRIC_ATTRS only
    # when OtapMetricsEncoder.emit_metric_attrs is set.
    var metadata: List[KeyValue]
    # Scope of the meter that made the metric; exporters group by
    # (resource, scope) when `has_scope` is set (else group 0).
    var scope: Scope
    var has_scope: Bool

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
        self.exp_histogram_points = List[ExpHistogramDataPoint]()
        self.summary_points = List[SummaryDataPoint]()
        self.metadata = List[KeyValue]()
        self.scope = Scope()
        self.has_scope = False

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

    @staticmethod
    def exp_histogram(
        name: String, temporality: Int = Temporality.CUMULATIVE
    ) -> Metric:
        return Metric(name, MetricKind.EXP_HISTOGRAM, temporality)

    @staticmethod
    def summary(name: String) -> Metric:
        return Metric(name, MetricKind.SUMMARY)

    def point_count(self) -> Int:
        if self.kind == MetricKind.HISTOGRAM:
            return len(self.histogram_points)
        if self.kind == MetricKind.EXP_HISTOGRAM:
            return len(self.exp_histogram_points)
        if self.kind == MetricKind.SUMMARY:
            return len(self.summary_points)
        return len(self.number_points)


struct MetricGroup(Copyable, Movable):
    """Metrics sharing one resource and instrumentation scope."""

    var resource: Resource
    var scope: Scope
    var metrics: List[Metric]

    def __init__(out self, resource: Resource, scope: Scope):
        self.resource = resource.copy()
        self.scope = scope.copy()
        self.metrics = List[Metric]()
