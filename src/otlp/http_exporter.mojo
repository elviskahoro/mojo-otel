"""OTLP/HTTP (JSON) log exporter with a batching buffer (OTLP-EXP-*)."""

from mojo_otel.http.client import post
from mojo_otel.otlp.json import encode_logs
from mojo_otel.sdk.logger import LogExporter
from mojo_otel.sdk.types import LogRecord, Resource, Scope


struct HttpLogExporter(LogExporter):
    var endpoint: String  # e.g. http://localhost:4318
    var resource: Resource
    var scope: Scope
    var batch_size: Int
    var max_retries: Int
    var ca_file: String
    var verify: Bool
    var buffer: List[LogRecord]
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
    ):
        self.endpoint = endpoint
        self.resource = resource.copy()
        self.scope = Scope()
        self.batch_size = batch_size
        self.max_retries = max_retries
        self.ca_file = ca_file
        self.verify = verify
        self.buffer = List[LogRecord]()
        self.exported = 0
        self.dropped = 0

    def emit(mut self, var record: LogRecord) raises:
        self.buffer.append(record^)
        if len(self.buffer) >= self.batch_size:
            self.flush()

    def flush(mut self) raises:
        if len(self.buffer) == 0:
            return
        var payload = encode_logs(self.resource, self.scope, self.buffer)
        var n = len(self.buffer)
        var attempt = 0
        while True:
            var ok = False
            var retryable = True
            try:
                var r = post(
                    self.endpoint + "/v1/logs",
                    payload.as_bytes(),
                    "application/json",
                    verify=self.verify,
                    ca_file=self.ca_file,
                )
                if r.status >= 200 and r.status < 300:
                    ok = True
                elif r.status == 429 or r.status == 502 or r.status == 503 or r.status == 504:
                    retryable = True
                else:
                    retryable = False  # 4xx other: permanent per OTLP spec
            except:
                retryable = True
            if ok:
                self.exported += n
                break
            attempt += 1
            if not retryable or attempt > self.max_retries:
                self.dropped += n
                break
        self.buffer.clear()
