"""OTLP/HTTP (JSON) metric exporter with batching (OTLP-METRIC-*),
POST /v1/metrics. `batch_size` counts metrics."""

from mojo_otel.otlp.http_send import HttpSender
from mojo_otel.otlp.json_metrics import encode_metrics
from mojo_otel.sdk.meter import MetricExporter
from mojo_otel.sdk.metrics import Metric
from mojo_otel.sdk.types import Resource, Scope


struct HttpMetricExporter(Movable, MetricExporter):
    var sender: HttpSender
    var resource: Resource
    var scope: Scope
    var batch_size: Int
    var buffer: List[Metric]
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
            endpoint, max_retries, ca_file, verify, backoff_base_us,
            backoff_max_us, retry_after_cap_us, compression, keep_alive, proxy,
        )
        self.resource = resource.copy()
        self.scope = Scope()
        self.batch_size = batch_size
        self.buffer = List[Metric]()
        self.exported = 0
        self.dropped = 0

    def emit(mut self, var metric: Metric) raises:
        self.buffer.append(metric^)
        if len(self.buffer) >= self.batch_size:
            self.flush()

    def flush(mut self) raises:
        if len(self.buffer) == 0:
            return
        var n = len(self.buffer)
        var payload = encode_metrics(self.resource, self.scope, self.buffer)
        if self.sender.send("/v1/metrics", payload):
            self.exported += n
        else:
            self.dropped += n
        self.buffer.clear()

    def shutdown(mut self) raises:
        self.flush()
