"""OTLP/HTTP (JSON) metric exporter with batching (OTLP-METRIC-*),
POST /v1/metrics. `batch_size` counts metrics."""

from mojo_otel.otlp.http_send import HttpSender
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.sdk.meter import MetricExporter
from mojo_otel.sdk.metrics import Metric, MetricGroup
from mojo_otel.sdk.types import Resource, Scope


struct HttpMetricExporter(MetricExporter, Movable):
    var sender: HttpSender
    var resource: Resource
    var scope: Scope
    var batch_size: Int
    var groups: List[MetricGroup]
    var scoped: List[Int]
    var pending: Int
    var exported: Int
    var dropped: Int

    def __init__(
        out self,
        endpoint: String,
        resource: Resource,
        batch_size: Int = 512,
        max_retries: Int = 3,
        ca_file: String = "",
        verify: Bool = True,
        backoff_base_us: Int = 1000,
        backoff_max_us: Int = 50000,
        retry_after_cap_us: Int = 5000000,
        compression: String = "",
        keep_alive: Bool = True,
        proxy: String = "",
    ):
        self.sender = HttpSender(
            endpoint,
            max_retries,
            ca_file,
            verify,
            backoff_base_us,
            backoff_max_us,
            retry_after_cap_us,
            compression,
            keep_alive,
            proxy,
        )
        self.resource = resource.copy()
        self.scope = Scope()
        self.batch_size = batch_size
        self.groups = List[MetricGroup]()
        self.groups.append(MetricGroup(resource, self.scope))
        self.scoped = List[Int]()
        self.pending = 0
        self.exported = 0
        self.dropped = 0

    def add_group(mut self, resource: Resource, scope: Scope) -> Int:
        """Register another resource/scope; returns the group index."""
        self.groups.append(MetricGroup(resource, scope))
        return len(self.groups) - 1

    def _scope_group(mut self, scope: Scope) -> Int:
        for k in range(len(self.scoped)):
            if self.groups[self.scoped[k]].scope.same_as(scope):
                return self.scoped[k]
        var r = self.groups[0].resource.copy()
        var g = self.add_group(r, scope)
        self.scoped.append(g)
        return g

    def emit(mut self, var metric: Metric) raises:
        if metric.has_scope:
            var g = self._scope_group(metric.scope)
            self.emit_to(g, metric^)
        else:
            self.emit_to(0, metric^)

    def emit_to(mut self, group: Int, var metric: Metric) raises:
        self.groups[group].metrics.append(metric^)
        self.pending += 1
        if self.pending >= self.batch_size:
            self.flush()

    def flush(mut self) raises:
        if self.pending == 0:
            return
        var n = self.pending
        var payload = encode_metric_groups(self.groups)
        if self.sender.send("/v1/metrics", payload):
            self.exported += n
        else:
            self.dropped += n
        for g in range(len(self.groups)):
            self.groups[g].metrics.clear()
        self.pending = 0

    def shutdown(mut self) raises:
        self.flush()
