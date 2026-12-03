"""OTAP trace exporter over gRPC (OTAP-TRACE-EXP-*): ArrowTracesService.ArrowTraces.

Same lock-step/retry/reconnect behaviour as `OtapLogExporter`: a retryable
nack or transport failure drops the stream, opens a new one with a fresh
encoder (schema reset) and resends the same spans, up to `max_retries` times.

Spans go to a resource/scope group: `emit` uses group 0 (the constructor's
resource and the default scope); `add_group` registers more and `emit_to`
targets one.
"""

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.otap.exporter import _retryable
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.proto.arrow import BatchStatus, STATUS_OK
from mojo_otel.sdk.trace import Span as TraceSpan, SpanGroup
from mojo_otel.sdk.types import Resource, Scope

comptime TRACES_PATH = "/opentelemetry.proto.experimental.arrow.v1.ArrowTracesService/ArrowTraces"


struct OtapTraceExporter(Movable):
    var host: String
    var port: Int
    var use_tls: Bool
    var ca_file: String
    var verify: Bool
    var batch_size: Int
    var max_retries: Int
    var groups: List[SpanGroup]
    var pending: Int
    var channel: Optional[GrpcChannel]
    var encoder: OtapTracesEncoder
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
        self.batch_size = batch_size
        self.max_retries = max_retries
        self.groups = List[SpanGroup]()
        self.groups.append(SpanGroup(resource, Scope()))
        self.pending = 0
        self.channel = None
        self.encoder = OtapTracesEncoder()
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
        ch.start_call(TRACES_PATH)
        self.channel = Optional(ch^)
        self.encoder = OtapTracesEncoder()  # new stream: schemas are re-sent

    def flush(mut self) raises:
        if self.pending == 0:
            return
        var n = self.pending
        var attempt = 0
        while True:
            var ok = False
            var retry = True
            try:
                self._ensure_stream()
                var bar = self.encoder.encode(self.groups)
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
        for g in range(len(self.groups)):
            self.groups[g].spans.clear()
        self.pending = 0

    def shutdown(mut self) raises:
        self.flush()
        if self.channel:
            try:
                self.channel.value().close_send()
            except:
                pass
        self._drop_stream()
