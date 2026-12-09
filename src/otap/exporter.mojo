"""OTAP log exporter over gRPC (OTAP-EXP-*): ArrowLogsService.ArrowLogs.

A thin wrapper over `OtapStream` (src/otap/stream.mojo): batching here,
connect/send/ack/retry/reconnect/schema-reset there. `max_inflight` > 1
pipelines that many batches before reading acks.

Records go to a resource/scope group: `emit` uses group 0 (the constructor's
resource and the default scope); `add_group` registers more and `emit_to`
targets one. Each non-empty group gets its own resource and scope id.
"""

from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.stream import OtapSource, OtapStream, _retryable
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.logger import LogExporter
from mojo_otel.sdk.types import LogGroup, LogRecord, Resource, Scope

comptime LOGS_PATH = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs"
)


struct _LogSource(Movable, OtapSource):
    var encoder: OtapLogsEncoder
    var batches: List[List[LogGroup]]

    def __init__(out self):
        self.encoder = OtapLogsEncoder()
        self.batches = List[List[LogGroup]]()

    def reset(mut self):
        self.encoder = OtapLogsEncoder()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.encoder.encode_groups(self.batches[idx])


struct OtapLogExporter(LogExporter):
    var host: String
    var port: Int
    var use_tls: Bool
    var ca_file: String
    var verify: Bool
    var resource: Resource
    var scope: Scope
    var batch_size: Int
    var max_retries: Int
    var groups: List[LogGroup]
    var pending: Int
    var stream: OtapStream
    var src: _LogSource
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
        self.groups = List[LogGroup]()
        self.groups.append(LogGroup(resource, self.scope))
        self.pending = 0
        self.stream = OtapStream(
            host,
            port,
            LOGS_PATH,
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
        self.src = _LogSource()
        self.sizes = List[Int]()
        self.exported = 0
        self.dropped = 0
        self.reconnects = 0
        self.resent = 0
        self.resend_unacked = 0
        self.duplicates_possible = 0

    def add_group(mut self, resource: Resource, scope: Scope) -> Int:
        """Register another resource/scope; returns the group index."""
        self.groups.append(LogGroup(resource, scope))
        return len(self.groups) - 1

    def _seal(mut self):
        if self.pending == 0:
            return
        var fresh = List[LogGroup]()
        for g in range(len(self.groups)):
            fresh.append(LogGroup(self.groups[g].resource, self.groups[g].scope))
        self.sizes.append(self.pending)
        self.src.batches.append(self.groups^)
        self.groups = fresh^
        self.pending = 0

    def emit(mut self, var record: LogRecord) raises:
        self.emit_to(0, record^)

    def emit_to(mut self, group: Int, var record: LogRecord) raises:
        self.groups[group].records.append(record^)
        self.pending += 1
        if self.pending >= self.batch_size:
            self._seal()
            if len(self.sizes) >= self.stream.max_inflight:
                self._send()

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
