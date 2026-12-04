"""Shared OTLP/HTTP POST with retry/backoff/Retry-After (used by the trace and
metric exporters; same policy as HttpLogExporter)."""

from std.ffi import external_call

from mojo_otel.http.client import HttpClient


def _days_from_civil(y_in: Int, m: Int, d: Int) -> Int:
    """Days since 1970-01-01 of a proleptic Gregorian date."""
    var y = y_in - 1 if m <= 2 else y_in
    var era = (y if y >= 0 else y - 399) // 400
    var yoe = y - era * 400
    var mp = (m + 9) % 12
    var doy = (153 * mp + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def parse_http_date(v: String) -> Int:
    """Epoch seconds of an IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`),
    or -1 if `v` is not one."""
    var comma = v.find(",")
    var rest = String(v[byte=comma.value() + 1 :]) if comma else v
    var tok = List[String]()
    for t in rest.split(" "):
        if t.byte_length() > 0:
            tok.append(String(t))
    if len(tok) < 5 or tok[4] != "GMT":
        return -1
    var months = String("JanFebMarAprMayJunJulAugSepOctNovDec")
    var mon = -1
    for i in range(12):
        if String(months[byte=i * 3 : i * 3 + 3]) == tok[1]:
            mon = i + 1
    var hms = tok[3].split(":")
    if mon < 0 or len(hms) != 3:
        return -1
    try:
        var day = Int(atol(tok[0]))
        var year = Int(atol(tok[2]))
        var h = Int(atol(String(hms[0])))
        var mi = Int(atol(String(hms[1])))
        var sec = Int(atol(String(hms[2])))
        if day < 1 or day > 31 or year < 1970 or h > 23 or mi > 59 or sec > 60:
            return -1
        return _days_from_civil(year, mon, day) * 86400 + h * 3600 + mi * 60 + sec
    except:
        return -1


def retry_after_seconds(value: String, now_s: Int) -> Int:
    """Delay in seconds from a Retry-After value (delta-seconds or HTTP-date,
    RFC 9110 10.2.3); -1 if absent/unparsable. Past dates give 0."""
    var v = String(value.strip())
    if v.byte_length() == 0:
        return -1
    var all_digits = True
    for b in v.as_bytes():
        if b < 48 or b > 57:
            all_digits = False
    if all_digits:
        try:
            return Int(atol(v))
        except:
            return -1
    var t = parse_http_date(v)
    if t < 0:
        return -1
    var d = t - now_s
    return d if d > 0 else 0


def now_epoch_s() -> Int:
    return external_call["time", Int](Int(0))


struct HttpSender(Movable):
    var client: HttpClient
    var compression: String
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
        compression: String = "",
        keep_alive: Bool = True,
        proxy: String = "",
    ):
        self.client = HttpClient(
            verify, ca_file, keep_alive=keep_alive, proxy=proxy
        )
        self.compression = compression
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
        """POST JSON `payload` to endpoint + path; True if accepted (2xx),
        False if dropped."""
        return self.send_bytes(
            self.endpoint + path,
            payload.as_bytes(),
            "application/json",
            List[String](),
        )

    def send_bytes(
        mut self,
        url: String,
        body: Span[UInt8, _],
        content_type: String,
        headers: List[String],
    ) -> Bool:
        """POST `body` to the full `url` with extra `Name: value` headers,
        retrying 429/502/503/504 and network errors."""
        var attempt = 0
        while True:
            var ok = False
            var retryable = True
            var retry_after = -1
            var why = String("")
            try:
                var r = self.client.post(
                    url,
                    body,
                    content_type,
                    headers,
                    compression=self.compression,
                )
                if r.status >= 200 and r.status < 300:
                    ok = True
                elif r.status == 429 or r.status == 502 or r.status == 503 or r.status == 504:
                    if r.status == 429 or r.status == 503:
                        retry_after = retry_after_seconds(
                            r.header("retry-after"), now_epoch_s()
                        )
                else:
                    retryable = False
                if not ok:
                    why = "HTTP status " + String(r.status)
            except e:
                retryable = True
                why = String(e)
            if ok:
                return True
            attempt += 1
            if not retryable or attempt > self.max_retries:
                print("otlp http send to " + url + " gave up: " + why)
                return False
            self._sleep_before_retry(attempt, retry_after)
