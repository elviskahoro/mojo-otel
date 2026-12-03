"""OTAP log exporter over gRPC (OTAP-EXP-*): ArrowLogsService.ArrowLogs.

A thin wrapper over `OtapStream` (src/otap/stream.mojo): batching here,
connect/send/ack/retry/reconnect/schema-reset there. `max_inflight` > 1
pipelines that many batches before reading acks.
"""

from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.stream import OtapSource, OtapStream, _retryable
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.logger import LogExporter
from mojo_otel.sdk.types import LogRecord, Resource, Scope

comptime LOGS_PATH = "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs"


struct _LogSource(Movable, OtapSource):
    var resource: Resource
    var scope: Scope
    var encoder: OtapLogsEncoder
    var batches: List[List[LogRecord]]

    def __init__(out self, resource: Resource):
        self.resource = resource.copy()
        self.scope = Scope()
        self.encoder = OtapLogsEncoder()
        self.batches = List[List[LogRecord]]()

    def reset(mut self):
        self.encoder = OtapLogsEncoder()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.encoder.encode(self.resource, self.scope, self.batches[idx])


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
    var buffer: List[LogRecord]
    var stream: OtapStream
    var src: _LogSource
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
        self.resource = resource.copy()
        self.scope = Scope()
        self.batch_size = batch_size
        self.max_retries = max_retries
        self.buffer = List[LogRecord]()
        self.stream = OtapStream(
            host, port, LOGS_PATH, use_tls, ca_file, verify, max_retries,
            max_inflight, backoff_base_us, backoff_max_us, compression,
        )
        self.src = _LogSource(resource)
        self.sizes = List[Int]()
        self.exported = 0
        self.dropped = 0
        self.reconnects = 0

    def _seal(mut self):
        if len(self.buffer) == 0:
            return
        self.sizes.append(len(self.buffer))
        self.src.batches.append(self.buffer^)
        self.buffer = List[LogRecord]()

    def emit(mut self, var record: LogRecord) raises:
        self.buffer.append(record^)
        if len(self.buffer) >= self.batch_size:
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

    def flush(mut self) raises:
        self._seal()
        self._send()

    def shutdown(mut self) raises:
        self.flush()
        self.stream.shutdown()
