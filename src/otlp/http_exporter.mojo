"""OTLP/HTTP (JSON) log exporter with a batching buffer (OTLP-EXP-*)."""

from std.ffi import external_call

from mojo_otel.http.client import HttpClient
from mojo_otel.otlp.http_send import now_epoch_s, retry_after_seconds
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.sdk.logger import LogExporter
from mojo_otel.sdk.types import LogGroup, LogRecord, Resource, Scope


struct HttpLogExporter(LogExporter):
    var endpoint: String  # e.g. http://localhost:4318
    var resource: Resource
    var scope: Scope
    var batch_size: Int
    var max_retries: Int
    var ca_file: String
    var verify: Bool
    var groups: List[LogGroup]
    var pending: Int
    var exported: Int
    var dropped: Int
    var backoff_base_us: Int
    var backoff_max_us: Int
    var retry_after_cap_us: Int
    var rng: UInt64
    var client: HttpClient
    var compression: String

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
        self.client = HttpClient(verify, ca_file, keep_alive=keep_alive, proxy=proxy)
        self.compression = compression
        self.endpoint = endpoint
        self.resource = resource.copy()
        self.scope = Scope()
        self.batch_size = batch_size
        self.max_retries = max_retries
        self.ca_file = ca_file
        self.verify = verify
        self.groups = List[LogGroup]()
        self.groups.append(LogGroup(resource, self.scope))
        self.pending = 0
        self.exported = 0
        self.dropped = 0
        self.backoff_base_us = backoff_base_us
        self.backoff_max_us = backoff_max_us
        self.retry_after_cap_us = retry_after_cap_us
        self.rng = UInt64(0x9E3779B97F4A7C15)

    def _sleep_before_retry(mut self, attempt: Int, retry_after_s: Int):
        """Honour Retry-After (seconds, capped) if given, else exponential
        backoff base*2^(attempt-1) capped, with jitter in [d/2, d]."""
        var d = 0
        if retry_after_s >= 0:
            d = retry_after_s * 1000000
            if d > self.retry_after_cap_us:
                d = self.retry_after_cap_us
        elif self.backoff_base_us > 0:
            d = self.backoff_base_us
            for _ in range(attempt - 1):
                d *= 2
                if d >= self.backoff_max_us:
                    break
            if d > self.backoff_max_us:
                d = self.backoff_max_us
            self.rng = self.rng * 6364136223846793005 + 1442695040888963407
            d -= Int((self.rng >> 33) % UInt64(d // 2 + 1))
        if d > 0:
            _ = external_call["usleep", Int32](UInt32(d))

    def add_group(mut self, resource: Resource, scope: Scope) -> Int:
        """Register another resource/scope; returns the group index."""
        self.groups.append(LogGroup(resource, scope))
        return len(self.groups) - 1

    def emit(mut self, var record: LogRecord) raises:
        self.emit_to(0, record^)

    def emit_to(mut self, group: Int, var record: LogRecord) raises:
        self.groups[group].records.append(record^)
        self.pending += 1
        if self.pending >= self.batch_size:
            self.flush()

    def flush(mut self) raises:
        if self.pending == 0:
            return
        var payload = encode_log_groups(self.groups)
        var n = self.pending
        var attempt = 0
        while True:
            var ok = False
            var retryable = True
            var retry_after = -1
            try:
                var r = self.client.post(
                    self.endpoint + "/v1/logs",
                    payload.as_bytes(),
                    "application/json",
                    compression=self.compression,
                )
                if r.status >= 200 and r.status < 300:
                    ok = True
                elif (
                    r.status == 429
                    or r.status == 502
                    or r.status == 503
                    or r.status == 504
                ):
                    retryable = True
                    if r.status == 429 or r.status == 503:
                        retry_after = retry_after_seconds(
                            r.header("retry-after"), now_epoch_s()
                        )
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
            self._sleep_before_retry(attempt, retry_after)
        for g in range(len(self.groups)):
            self.groups[g].records.clear()
        self.pending = 0
