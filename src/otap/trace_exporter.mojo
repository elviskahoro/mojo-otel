"""OTAP trace exporter over gRPC (OTAP-TRACE-EXP-*): ArrowTracesService.ArrowTraces.

A thin wrapper over `OtapStream` (src/otap/stream.mojo); same behaviour and
options as `OtapLogExporter`.

Spans go to a resource/scope group: `emit` uses group 0 (the constructor's
resource and the default scope); `add_group` registers more and `emit_to`
targets one. A span carrying its tracer's scope (`Span.has_scope`, set by the
SDK `Tracer`) is routed by `emit` to the group of its (resource, scope),
created on first use. More than 65535 buffered spans (the u16 span id limit)
are split into several BatchArrowRecords.
"""

from mojo_otel.otap.stream import OtapSource, OtapStream, _retryable
from mojo_otel.otap.traces import OtapTracesEncoder, split_span_groups
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.trace import Span as TraceSpan, SpanGroup
from mojo_otel.sdk.tracer import SpanExporter
from mojo_otel.sdk.types import Resource, Scope

comptime TRACES_PATH = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowTracesService/ArrowTraces"
)


struct _TraceSource(Movable, OtapSource):
    var encoder: OtapTracesEncoder
    var batches: List[List[SpanGroup]]
    var dict_parent_span_id: Bool

    def __init__(out self):
        self.encoder = OtapTracesEncoder()
        self.batches = List[List[SpanGroup]]()
        self.dict_parent_span_id = True

    def reset(mut self):
        self.encoder = OtapTracesEncoder()
        self.encoder.dict_parent_span_id = self.dict_parent_span_id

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
    var scoped: List[Int]  # indices of groups created for span scopes
    var pending: Int
    var stream: OtapStream
    var src: _TraceSource
    var sizes: List[Int]
    var exported: Int
    var dropped: Int
    var reconnects: Int
    var resent: Int
    var resend_unacked: Int
    var duplicates_possible: Int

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
        at_most_once: Bool = False,
        dict_parent_span_id: Bool = True,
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
        self.scoped = List[Int]()
        self.pending = 0
        self.stream = OtapStream(
            host,
            port,
            TRACES_PATH,
            use_tls,
            ca_file,
            verify,
            max_retries,
            max_inflight,
            backoff_base_us,
            backoff_max_us,
            compression,
            at_most_once,
        )
        self.src = _TraceSource()
        self.src.dict_parent_span_id = dict_parent_span_id
        self.src.encoder.dict_parent_span_id = dict_parent_span_id
        self.sizes = List[Int]()
        self.exported = 0
        self.dropped = 0
        self.reconnects = 0
        self.resent = 0
        self.resend_unacked = 0
        self.duplicates_possible = 0

    def add_group(mut self, resource: Resource, scope: Scope) -> Int:
        """Register another resource/scope; returns the group index."""
        self.groups.append(SpanGroup(resource, scope))
        return len(self.groups) - 1

    def emit(mut self, var span: TraceSpan) raises:
        if span.has_scope:
            var g = self._scope_group(span.scope)
            self.emit_to(g, span^)
        else:
            self.emit_to(0, span^)

    def _scope_group(mut self, scope: Scope) -> Int:
        """Group of (constructor resource, scope); created on first use."""
        for k in range(len(self.scoped)):
            if self.groups[self.scoped[k]].scope.same_as(scope):
                return self.scoped[k]
        var r = self.groups[0].resource.copy()
        var g = self.add_group(r, scope)
        self.scoped.append(g)
        return g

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
        var old = self.groups^
        self.groups = fresh^
        var n = self.pending
        self.pending = 0
        if n <= 65535:
            self.sizes.append(n)
            self.src.batches.append(old^)
            return
        var parts = split_span_groups(old^)
        while len(parts) > 0:
            var p = parts.pop(0)
            var cnt = 0
            for g in range(len(p)):
                cnt += len(p[g].spans)
            self.sizes.append(cnt)
            self.src.batches.append(p^)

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
            self.resent = self.stream.resent
            self.resend_unacked = self.stream.resend_unacked
            self.duplicates_possible = self.stream.duplicates_possible

    def flush(mut self) raises:
        self._seal()
        self._send()

    def shutdown(mut self) raises:
        self.flush()
        self.stream.shutdown()
