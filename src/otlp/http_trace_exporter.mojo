"""OTLP/HTTP (JSON) span exporter with batching (OTLP-TRACE-*), POST /v1/traces.

`emit` uses group 0 (constructor resource, default scope) unless the span
carries a tracer scope (`Span.has_scope`): then it goes to that scope's group.
`add_group` and `emit_to` target other resource/scope pairs."""

from mojo_otel.otlp.http_send import HttpSender
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.tracer import SpanExporter
from mojo_otel.sdk.types import Resource, Scope


struct HttpTraceExporter(Movable, SpanExporter):
    var sender: HttpSender
    var batch_size: Int
    var groups: List[SpanGroup]
    var scoped: List[Int]  # indices of groups created for span scopes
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
        self.batch_size = batch_size
        self.groups = List[SpanGroup]()
        self.groups.append(SpanGroup(resource, Scope()))
        self.scoped = List[Int]()
        self.pending = 0
        self.exported = 0
        self.dropped = 0

    def add_group(mut self, resource: Resource, scope: Scope) -> Int:
        self.groups.append(SpanGroup(resource, scope))
        return len(self.groups) - 1

    def emit(mut self, var span: Span) raises:
        if span.has_scope:
            var g = self._scope_group(span.scope)
            self.emit_to(g, span^)
        else:
            self.emit_to(0, span^)

    def _scope_group(mut self, scope: Scope) -> Int:
        for k in range(len(self.scoped)):
            if self.groups[self.scoped[k]].scope.same_as(scope):
                return self.scoped[k]
        var r = self.groups[0].resource.copy()
        var g = self.add_group(r, scope)
        self.scoped.append(g)
        return g

    def emit_to(mut self, group: Int, var span: Span) raises:
        self.groups[group].spans.append(span^)
        self.pending += 1
        if self.pending >= self.batch_size:
            self.flush()

    def flush(mut self) raises:
        if self.pending == 0:
            return
        var payload = encode_trace_groups(self.groups)
        if self.sender.send("/v1/traces", payload):
            self.exported += self.pending
        else:
            self.dropped += self.pending
        for g in range(len(self.groups)):
            self.groups[g].spans.clear()
        self.pending = 0

    def shutdown(mut self) raises:
        self.flush()
