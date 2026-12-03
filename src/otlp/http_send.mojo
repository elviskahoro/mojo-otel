"""Shared OTLP/HTTP POST with retry/backoff/Retry-After (used by the trace and
metric exporters; same policy as HttpLogExporter)."""

from std.ffi import external_call

from mojo_otel.http.client import post


struct HttpSender(Copyable, Movable):
    var endpoint: String
    var max_retries: Int
    var ca_file: String
    var verify: Bool
    var backoff_base_us: Int
    var backoff_max_us: Int
    var retry_after_cap_us: Int
    var rng: UInt64

    def __init__(
        out self,
        endpoint: String,
        max_retries: Int = 3,
        ca_file: String = "",
        verify: Bool = True,
        backoff_base_us: Int = 1000,
        backoff_max_us: Int = 50000,
        retry_after_cap_us: Int = 5000000,
    ):
        self.endpoint = endpoint
        self.max_retries = max_retries
        self.ca_file = ca_file
        self.verify = verify
        self.backoff_base_us = backoff_base_us
        self.backoff_max_us = backoff_max_us
        self.retry_after_cap_us = retry_after_cap_us
        self.rng = UInt64(0x9E3779B97F4A7C15)

    def _sleep_before_retry(mut self, attempt: Int, retry_after_s: Int):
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

    def send(mut self, path: String, payload: String) -> Bool:
        """POST `payload`; True if accepted (2xx), False if dropped."""
        var attempt = 0
        while True:
            var ok = False
            var retryable = True
            var retry_after = -1
            try:
                var r = post(
                    self.endpoint + path,
                    payload.as_bytes(),
                    "application/json",
                    verify=self.verify,
                    ca_file=self.ca_file,
                )
                if r.status >= 200 and r.status < 300:
                    ok = True
                elif r.status == 429 or r.status == 502 or r.status == 503 or r.status == 504:
                    if r.status == 429 or r.status == 503:
                        var ra = r.header("retry-after")
                        if ra.byte_length() > 0:
                            try:
                                retry_after = Int(atol(ra))
                            except:
                                pass
                else:
                    retryable = False
            except:
                retryable = True
            if ok:
                return True
            attempt += 1
            if not retryable or attempt > self.max_retries:
                return False
            self._sleep_before_retry(attempt, retry_after)
