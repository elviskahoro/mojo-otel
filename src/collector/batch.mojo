"""`Batch`: the unit of data flowing through a pipeline (COL-001).

Holds the three SDK group lists. A receiver fills one signal; processors and
exporters work on whatever is present."""

from mojo_otel.sdk.metrics import MetricGroup
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import KeyValue, LogGroup, Resource, any_equal


def attrs_same(a: List[KeyValue], b: List[KeyValue]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i].key != b[i].key or not any_equal(a[i].value, b[i].value):
            return False
    return True


def resource_same(a: Resource, b: Resource) -> Bool:
    return (
        a.schema_url == b.schema_url
        and a.dropped_attributes_count == b.dropped_attributes_count
        and attrs_same(a.attributes, b.attributes)
    )


struct Batch(Copyable, Movable):
    var logs: List[LogGroup]
    var spans: List[SpanGroup]
    var metrics: List[MetricGroup]

    def __init__(out self):
        self.logs = List[LogGroup]()
        self.spans = List[SpanGroup]()
        self.metrics = List[MetricGroup]()

    def log_count(self) -> Int:
        var n = 0
        for g in range(len(self.logs)):
            n += len(self.logs[g].records)
        return n

    def span_count(self) -> Int:
        var n = 0
        for g in range(len(self.spans)):
            n += len(self.spans[g].spans)
        return n

    def point_count(self) -> Int:
        """Metric data points (the unit the collector counts for metrics)."""
        var n = 0
        for g in range(len(self.metrics)):
            for m in range(len(self.metrics[g].metrics)):
                ref mm = self.metrics[g].metrics[m]
                n += (
                    len(mm.number_points)
                    + len(mm.histogram_points)
                    + len(mm.exp_histogram_points)
                    + len(mm.summary_points)
                )
        return n

    def item_count(self) -> Int:
        return self.log_count() + self.span_count() + self.point_count()

    def is_empty(self) -> Bool:
        return self.item_count() == 0 and len(self.metrics) == 0

    def clear(mut self):
        self.logs = List[LogGroup]()
        self.spans = List[SpanGroup]()
        self.metrics = List[MetricGroup]()

    def prune(mut self):
        """Drop empty groups."""
        var l = List[LogGroup]()
        for g in range(len(self.logs)):
            if len(self.logs[g].records) > 0:
                l.append(self.logs[g].copy())
        self.logs = l^
        var s = List[SpanGroup]()
        for g in range(len(self.spans)):
            if len(self.spans[g].spans) > 0:
                s.append(self.spans[g].copy())
        self.spans = s^
        var m = List[MetricGroup]()
        for g in range(len(self.metrics)):
            if len(self.metrics[g].metrics) > 0:
                m.append(self.metrics[g].copy())
        self.metrics = m^

    def absorb(mut self, other: Batch):
        """Append `other`'s data, merging into the last group when the resource
        and scope are equal."""
        for g in range(len(other.logs)):
            var n = len(self.logs)
            if (
                n > 0
                and resource_same(self.logs[n - 1].resource, other.logs[g].resource)
                and self.logs[n - 1].scope.same_as(other.logs[g].scope)
            ):
                for r in range(len(other.logs[g].records)):
                    self.logs[n - 1].records.append(other.logs[g].records[r].copy())
            else:
                self.logs.append(other.logs[g].copy())
        for g in range(len(other.spans)):
            var n = len(self.spans)
            if (
                n > 0
                and resource_same(self.spans[n - 1].resource, other.spans[g].resource)
                and self.spans[n - 1].scope.same_as(other.spans[g].scope)
            ):
                for r in range(len(other.spans[g].spans)):
                    self.spans[n - 1].spans.append(other.spans[g].spans[r].copy())
            else:
                self.spans.append(other.spans[g].copy())
        for g in range(len(other.metrics)):
            var n = len(self.metrics)
            if (
                n > 0
                and resource_same(self.metrics[n - 1].resource, other.metrics[g].resource)
                and self.metrics[n - 1].scope.same_as(other.metrics[g].scope)
            ):
                for r in range(len(other.metrics[g].metrics)):
                    self.metrics[n - 1].metrics.append(other.metrics[g].metrics[r].copy())
            else:
                self.metrics.append(other.metrics[g].copy())
