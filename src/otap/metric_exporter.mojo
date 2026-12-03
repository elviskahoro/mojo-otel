"""OTAP metric exporter over gRPC (OTAP-EXP-*): ArrowMetricsService.ArrowMetrics.

Lock-step: each batch is sent and its BatchStatus awaited. A retryable nack
(UNAVAILABLE, RESOURCE_EXHAUSTED, DEADLINE_EXCEEDED, ABORTED, CANCELED) or a
transport failure drops the stream, opens a new one with a fresh encoder
(schema reset) and resends the same metrics, up to `max_retries` times.
"""

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.proto.arrow import (
    BatchStatus,
    STATUS_ABORTED,
    STATUS_CANCELED,
    STATUS_DEADLINE_EXCEEDED,
    STATUS_OK,
    STATUS_RESOURCE_EXHAUSTED,
    STATUS_UNAVAILABLE,
)
from mojo_otel.sdk.metrics import Metric
from mojo_otel.sdk.types import Resource, Scope

comptime METRICS_PATH = "/opentelemetry.proto.experimental.arrow.v1.ArrowMetricsService/ArrowMetrics"


def _retryable(code: Int) -> Bool:
    return (
        code == STATUS_UNAVAILABLE
        or code == STATUS_RESOURCE_EXHAUSTED
        or code == STATUS_DEADLINE_EXCEEDED
        or code == STATUS_ABORTED
        or code == STATUS_CANCELED
    )


struct OtapMetricExporter(Movable):
    var host: String
    var port: Int
    var use_tls: Bool
    var ca_file: String
    var verify: Bool
    var resource: Resource
    var scope: Scope
    var batch_size: Int
    var max_retries: Int
    var buffer: List[Metric]
    var channel: Optional[GrpcChannel]
    var encoder: OtapMetricsEncoder
    var exported: Int
    var dropped: Int
    var reconnects: Int

    def __init__(
        out self,
        host: String,
        port: Int,
        resource: Resource,
        use_tls: Bool = False,
        ca_file: String = "",
        verify: Bool = True,
        batch_size: Int = 512,
        max_retries: Int = 3,
    ):
        self.host = host
        self.port = port
        self.use_tls = use_tls
        self.ca_file = ca_file
        self.verify = verify
        self.resource = resource.copy()
        self.scope = Scope()
        self.batch_size = batch_size
        self.max_retries = max_retries
        self.buffer = List[Metric]()
        self.channel = None
        self.encoder = OtapMetricsEncoder()
        self.exported = 0
        self.dropped = 0
        self.reconnects = 0

    def emit(mut self, var metric: Metric) raises:
        self.buffer.append(metric^)
        if len(self.buffer) >= self.batch_size:
            self.flush()

    def _drop_stream(mut self):
        if self.channel:
            self.channel.value().close()
        self.channel = None

    def _ensure_stream(mut self) raises:
        if self.channel:
            return
        var ch = GrpcChannel(
            self.host, self.port, self.use_tls, self.verify, self.ca_file
        )
        ch.start_call(METRICS_PATH)
        self.channel = Optional(ch^)
        self.encoder = OtapMetricsEncoder()  # new stream: schemas are re-sent

    def flush(mut self) raises:
        if len(self.buffer) == 0:
            return
        var n = len(self.buffer)
        var attempt = 0
        while True:
            var ok = False
            var retry = True
            try:
                self._ensure_stream()
                var bar = self.encoder.encode(self.resource, self.scope, self.buffer)
                var msg = bar.encode()
                self.channel.value().send_message(Span(msg))
                var reply = List[UInt8]()
                if not self.channel.value().recv_message(reply):
                    retry = True
                else:
                    var st = BatchStatus.decode(Span(reply))
                    if st.status_code == STATUS_OK:
                        ok = True
                    else:
                        retry = _retryable(st.status_code)
            except:
                retry = True
            if ok:
                self.exported += n
                break
            self._drop_stream()
            attempt += 1
            if not retry or attempt > self.max_retries:
                self.dropped += n
                break
            self.reconnects += 1
        self.buffer.clear()

    def shutdown(mut self) raises:
        self.flush()
        if self.channel:
            try:
                self.channel.value().close_send()
            except:
                pass
        self._drop_stream()
