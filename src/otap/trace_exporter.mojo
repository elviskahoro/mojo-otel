"""OTAP trace exporter over gRPC (OTAP-TRACE-EXP-*): ArrowTracesService.ArrowTraces.

A thin wrapper over `OtapStream` (src/otap/stream.mojo); same behaviour and
options as `OtapLogExporter`.

Spans go to a resource/scope group: `emit` uses group 0 (the constructor's
resource and the default scope); `add_group` registers more and `emit_to`
targets one.
"""

from mojo_otel.otap.stream import OtapSource, OtapStream, _retryable
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.trace import Span as TraceSpan, SpanGroup
from mojo_otel.sdk.tracer import SpanExporter
from mojo_otel.sdk.types import Resource, Scope

comptime TRACES_PATH = "/opentelemetry.proto.experimental.arrow.v1.ArrowTracesService/ArrowTraces"


struct _TraceSource(Movable, OtapSource):
    var encoder: OtapTracesEncoder
    var batches: List[List[SpanGroup]]

    def __init__(out self):
        self.encoder = OtapTracesEncoder()
        self.batches = List[List[SpanGroup]]()

    def reset(mut self):
        self.encoder = OtapTracesEncoder()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.encoder.encode(self.batches[idx])


struct OtapTraceExporter(Movable, SpanExporter):
    var host: String
    var port: Int
    var use_tls: Bool
    var ca_file: String
    var verify: Bool
    var batch_size: Int
    var max_retries: Int
    var groups: List[SpanGroup]
    var pending: Int
    var stream: OtapStream
    var src: _TraceSource
    var sizes: List[Int]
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
        max_inflight: Int = 1,
        backoff_base_us: Int = 1000,
        backoff_max_us: Int = 50000,
        compression: String = "",
    ):
        self.host = host
        self.port = port
        self.use_tls = use_tls
        self.ca_file = ca_file
        self.verify = verify
        self.batch_size = batch_size
        self.max_retries = max_retries
        self.groups = List[SpanGroup]()
        self.groups.append(SpanGroup(resource, Scope()))
        self.pending = 0
        self.stream = OtapStream(
            host, port, TRACES_PATH, use_tls, ca_file, verify, max_retries,
            max_inflight, backoff_base_us, backoff_max_us, compression,
        )
        self.src = _TraceSource()
        self.sizes = List[Int]()
        self.exported = 0
        self.dropped = 0
        self.reconnects = 0

    def add_group(mut self, resource: Resource, scope: Scope) -> Int:
        """Register another resource/scope; returns the group index."""
        self.groups.append(SpanGroup(resource, scope))
        return len(self.groups) - 1

    def emit(mut self, var span: TraceSpan) raises:
        self.emit_to(0, span^)

    def emit_to(mut self, group: Int, var span: TraceSpan) raises:
        self.groups[group].spans.append(span^)
        self.pending += 1
        if self.pending >= self.batch_size:
            self._seal()
            if len(self.sizes) >= self.stream.max_inflight:
                self._send()

    def _seal(mut self):
        if self.pending == 0:
            return
        var fresh = List[SpanGroup]()
        for g in range(len(self.groups)):
            fresh.append(SpanGroup(self.groups[g].resource, self.groups[g].scope))
        self.sizes.append(self.pending)
        self.src.batches.append(self.groups^)
        self.groups = fresh^
        self.pending = 0

    def _send(mut self) raises:
        if len(self.sizes) == 0:
            return
        try:
            self.stream.send_all(self.src, self.sizes)
        finally:
            self.src.batches.clear()
            self.sizes.clear()
            self.exported = self.stream.exported
            self.dropped = self.stream.dropped
            self.reconnects = self.stream.reconnects

    def flush(mut self) raises:
        self._seal()
        self._send()

    def shutdown(mut self) raises:
        self.flush()
        self.stream.shutdown()
