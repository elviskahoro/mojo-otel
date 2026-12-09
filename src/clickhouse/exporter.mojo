"""ClickHouse exporter (CH-EXP-*): writes logs, traces and metrics in the
ClickStack / OpenTelemetry Collector contrib `clickhouse` exporter layout over
ClickHouse's HTTP interface (`INSERT ... FORMAT JSONEachRow`).

Rows are buffered per table and sent when `batch_size` rows are queued (and on
`flush` / `shutdown`). A failed request is retried with the shared OTLP/HTTP
backoff policy (`HttpSender`) when the failure is transient; the buffer of a
transiently failing table is kept for the next flush, a permanently failing
batch (syntax, unknown table, auth, parse errors) is dropped and counted.
"""

from std.ffi import external_call

from mojo_otel.clickhouse.encode import (
    GroupCtx,
    exp_histogram_row,
    histogram_row,
    log_row,
    number_row,
    span_row,
    summary_row,
)
from mojo_otel.clickhouse.schema import (
    logs_ddl,
    metrics_exp_histogram_ddl,
    metrics_gauge_ddl,
    metrics_histogram_ddl,
    metrics_sum_ddl,
    metrics_summary_ddl,
    parse_version,
    qualified,
    quote_ident,
    traces_ddl,
)
from mojo_otel.otlp.http_send import HttpSender, now_epoch_s, retry_after_seconds
from mojo_otel.sdk.metrics import MetricGroup, MetricKind
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import LogGroup

comptime T_LOGS = 0
comptime T_TRACES = 1
comptime T_GAUGE = 2
comptime T_SUM = 3
comptime T_HISTOGRAM = 4
comptime T_EXP_HISTOGRAM = 5
comptime T_SUMMARY = 6
comptime N_TABLES = 7


def urlencode(s: String) -> String:
    """Percent-encode everything but unreserved characters."""
    var hexd = "0123456789ABCDEF"
    var out = List[UInt8]()
    for b in s.as_bytes():
        var keep = (
            (b >= 48 and b <= 57)
            or (b >= 65 and b <= 90)
            or (b >= 97 and b <= 122)
            or b == 45
            or b == 46
            or b == 95
            or b == 126
        )
        if keep:
            out.append(b)
        else:
            out.append(37)
            out.append(hexd.as_bytes()[Int(b >> 4)])
            out.append(hexd.as_bytes()[Int(b & 15)])
    return String(from_utf8_lossy=Span(out))


def exception_code(body: String) -> Int:
    """`Code: 60. DB::Exception: ...` -> 60 (-1 if the body has no code)."""
    var i = body.find("Code: ")
    if not i:
        return -1
    var rest = String(body[byte = i.value() + 6 :])
    var n = 0
    var seen = False
    for b in rest.as_bytes():
        if b < 48 or b > 57:
            break
        n = n * 10 + Int(b) - 48
        seen = True
    return n if seen else -1


def is_retryable(status: Int, code: Int) -> Bool:
    """Whether a failed ClickHouse HTTP response may succeed when repeated.

    408/429/502/503/504 and the transient server exceptions below are
    retryable (TIMEOUT_EXCEEDED 159, TOO_MANY_SIMULTANEOUS_QUERIES 202,
    NO_FREE_CONNECTION 203, SOCKET_TIMEOUT 209, NETWORK_ERROR 210,
    MEMORY_LIMIT_EXCEEDED 241, TABLE_IS_READ_ONLY 242, TOO_MANY_PARTS 252,
    KEEPER_EXCEPTION 999, UNKNOWN_STATUS_OF_INSERT 319, SERVER_OVERLOADED 427
    ...); every other 4xx/5xx with a code (syntax, unknown table/column, parse,
    auth, access) is permanent. A 5xx without a code (proxy) is retryable."""
    if (
        status == 408
        or status == 429
        or status == 502
        or status == 503
        or status == 504
    ):
        return True
    if code >= 0:
        return (
            code == 159
            or code == 202
            or code == 203
            or code == 209
            or code == 210
            or code == 241
            or code == 242
            or code == 252
            or code == 319
            or code == 425
            or code == 427
            or code == 999
            or code == 1002
        )
    return status >= 500


struct ClickHouseExporter(Movable):
    """Export logs, traces and metrics to ClickHouse (ClickStack schema)."""

    var endpoint: String
    var database: String
    var username: String
    var password: String
    var tables: List[String]
    var ttl: String
    var create_schema: Bool
    var async_insert: Bool
    var batch_size: Int
    var max_buffered_rows: Int
    var sender: HttpSender
    var schema_ready: Bool
    var bodies: List[String]
    var counts: List[Int]
    # Counters.
    var exported_rows: Int
    var dropped_rows: Int
    var requests: Int
    var retries: Int
    var last_status: Int
    var last_error_code: Int
    var last_error_permanent: Bool

    def __init__(
        out self,
        endpoint: String,
        database: String = "default",
        username: String = "default",
        password: String = "",
        table_prefix: String = "otel",
        ttl: String = "",
        create_schema: Bool = True,
        async_insert: Bool = False,
        compression: String = "gzip",
        batch_size: Int = 10000,
        max_retries: Int = 3,
        backoff_base_us: Int = 1000,
        backoff_max_us: Int = 50000,
        timeout_secs: Int = 60,
        ca_file: String = "",
        verify: Bool = True,
        proxy: String = "",
    ):
        """`ttl` is an interval expression (`INTERVAL 3 DAY`); empty = no TTL.
        Tables are `<prefix>_logs`, `<prefix>_traces`, `<prefix>_metrics_gauge`
        ... (contrib names with prefix `otel`); assign `tables[T_*]` to
        override one."""
        var ep = endpoint
        while ep.endswith("/"):
            var cut = ep.byte_length() - 1
            var shorter = String(ep[byte=:cut])
            ep = shorter^
        self.endpoint = ep
        self.database = database
        self.username = username
        self.password = password
        self.tables = List[String]()
        self.tables.append(table_prefix + "_logs")
        self.tables.append(table_prefix + "_traces")
        self.tables.append(table_prefix + "_metrics_gauge")
        self.tables.append(table_prefix + "_metrics_sum")
        self.tables.append(table_prefix + "_metrics_histogram")
        self.tables.append(table_prefix + "_metrics_exponential_histogram")
        self.tables.append(table_prefix + "_metrics_summary")
        self.ttl = ttl
        self.create_schema = create_schema
        self.async_insert = async_insert
        self.batch_size = batch_size if batch_size > 0 else 10000
        self.max_buffered_rows = self.batch_size * 10
        self.sender = HttpSender(
            self.endpoint,
            max_retries=max_retries,
            ca_file=ca_file,
            verify=verify,
            backoff_base_us=backoff_base_us,
            backoff_max_us=backoff_max_us,
            compression=compression,
            proxy=proxy,
        )
        self.sender.client.timeout_secs = timeout_secs
        self.schema_ready = not create_schema
        self.bodies = List[String]()
        self.counts = List[Int]()
        for _ in range(N_TABLES):
            self.bodies.append(String())
            self.counts.append(0)
        self.exported_rows = 0
        self.dropped_rows = 0
        self.requests = 0
        self.retries = 0
        self.last_status = 0
        self.last_error_code = -1
        self.last_error_permanent = False

    # ---- HTTP -----------------------------------------------------------

    def _request(
        mut self, params: String, body: String, compress: Bool
    ) raises -> String:
        """POST to the HTTP interface; retries transient failures, raises a
        `clickhouse: ...` error (with `Code: N` text) otherwise."""
        var headers = List[String]()
        headers.append("X-ClickHouse-User: " + self.username)
        if self.password.byte_length() > 0:
            headers.append("X-ClickHouse-Key: " + self.password)
        var attempt = 0
        while True:
            var retryable: Bool
            var retry_after = -1
            var err: String
            self.requests += 1
            try:
                var r = self.sender.client.post(
                    self.endpoint + "/?" + params,
                    body.as_bytes(),
                    "text/plain; charset=UTF-8",
                    headers,
                    compression="gzip" if compress
                    and self.sender.compression == "gzip" else "",
                )
                var text = String(from_utf8_lossy=Span(r.body))
                self.last_status = r.status
                if r.status >= 200 and r.status < 300:
                    return text^
                var code = exception_code(text)
                var hc = r.header("x-clickhouse-exception-code")
                if code < 0 and hc.byte_length() > 0:
                    try:
                        code = Int(atol(String(hc.strip())))
                    except:
                        code = -1
                self.last_error_code = code
                retryable = is_retryable(r.status, code)
                if r.status == 429 or r.status == 503:
                    retry_after = retry_after_seconds(
                        r.header("retry-after"), now_epoch_s()
                    )
                var shown = String(text.strip())
                if shown.byte_length() > 600:
                    shown = String(shown[byte=:600]) + "..."
                err = "clickhouse: HTTP " + String(r.status) + ": " + shown
            except e:
                self.last_status = 0
                self.last_error_code = -1
                retryable = True
                err = "clickhouse: transport error: " + String(e)
            attempt += 1
            if not retryable or attempt > self.sender.max_retries:
                self.last_error_permanent = not retryable
                raise Error(err)
            self.retries += 1
            self.sender._sleep_before_retry(attempt, retry_after)

    def exec(mut self, sql: String) raises:
        """Run a statement (DDL) on the server."""
        _ = self._request("wait_end_of_query=1", sql, False)

    def query(mut self, sql: String) raises -> String:
        """Run a statement and return the raw response body (put `FORMAT TSV`
        or similar in the SQL)."""
        return self._request("wait_end_of_query=1", sql, False)

    # ---- schema ---------------------------------------------------------

    def ensure_schema(mut self) raises:
        """CREATE DATABASE/TABLE IF NOT EXISTS for all seven tables (ClickStack
        layout; text indexes on ClickHouse >= 26.2, bloom filters before)."""
        if self.schema_ready:
            return
        var ver = parse_version(self.query("SELECT version()"))
        var text_index = ver >= 2602
        self.exec("CREATE DATABASE IF NOT EXISTS " + quote_ident(self.database))
        var db = self.database
        self.exec(logs_ddl(db, self.tables[T_LOGS], self.ttl, text_index))
        self.exec(traces_ddl(db, self.tables[T_TRACES], self.ttl, text_index))
        self.exec(metrics_gauge_ddl(db, self.tables[T_GAUGE], self.ttl))
        self.exec(metrics_sum_ddl(db, self.tables[T_SUM], self.ttl))
        self.exec(metrics_histogram_ddl(db, self.tables[T_HISTOGRAM], self.ttl))
        self.exec(metrics_exp_histogram_ddl(db, self.tables[T_EXP_HISTOGRAM], self.ttl))
        self.exec(metrics_summary_ddl(db, self.tables[T_SUMMARY], self.ttl))
        self.schema_ready = True

    # ---- buffering and sending -----------------------------------------

    def _add(mut self, t: Int, row: String) raises:
        self.bodies[t] += row
        self.counts[t] += 1
        if self.counts[t] >= self.batch_size:
            self._flush_table(t)

    def _flush_table(mut self, t: Int) raises:
        var n = self.counts[t]
        if n == 0:
            return
        self.ensure_schema()
        var q = (
            "INSERT INTO "
            + qualified(self.database, self.tables[t])
            + " FORMAT JSONEachRow"
        )
        var params = "query=" + urlencode(q)
        params += "&async_insert=" + ("1" if self.async_insert else "0")
        params += "&wait_for_async_insert=1"
        params += "&input_format_skip_unknown_fields=1"
        params += "&date_time_input_format=basic"
        try:
            var body = self.bodies[t].copy()
            _ = self._request(params, body, True)
        except e:
            if self.last_error_permanent or n > self.max_buffered_rows:
                self.dropped_rows += n
                self.bodies[t] = String()
                self.counts[t] = 0
            raise e^
        self.exported_rows += n
        self.bodies[t] = String()
        self.counts[t] = 0

    def flush(mut self) raises:
        """Send every buffered row. Raises the first error (all tables are
        attempted)."""
        var first = String()
        var failed = False
        for t in range(N_TABLES):
            try:
                self._flush_table(t)
            except e:
                if not failed:
                    first = String(e)
                failed = True
        if failed:
            raise Error(first)

    def shutdown(mut self) raises:
        """Flush and close the HTTP connection."""
        try:
            self.flush()
        finally:
            self.sender.client.close()

    def pending_rows(self) -> Int:
        var n = 0
        for t in range(N_TABLES):
            n += self.counts[t]
        return n

    # ---- signals --------------------------------------------------------

    def export_logs(mut self, groups: List[LogGroup]) raises:
        """Queue (and send once `batch_size` is reached) log records."""
        for g in range(len(groups)):
            ref grp = groups[g]
            if len(grp.records) == 0:
                continue
            var c = GroupCtx(
                grp.resource.attributes,
                grp.resource.schema_url,
                grp.scope.name,
                grp.scope.version,
                grp.scope.attributes,
                grp.scope.schema_url,
                grp.scope.dropped_attributes_count,
            )
            for i in range(len(grp.records)):
                self._add(T_LOGS, log_row(c, grp.records[i]))

    def export_traces(mut self, groups: List[SpanGroup]) raises:
        """Queue (and send once `batch_size` is reached) spans."""
        for g in range(len(groups)):
            ref grp = groups[g]
            if len(grp.spans) == 0:
                continue
            var c = GroupCtx(
                grp.resource.attributes,
                grp.resource.schema_url,
                grp.scope.name,
                grp.scope.version,
                grp.scope.attributes,
                grp.scope.schema_url,
                grp.scope.dropped_attributes_count,
            )
            for i in range(len(grp.spans)):
                self._add(T_TRACES, span_row(c, grp.spans[i]))

    def export_metrics(mut self, groups: List[MetricGroup]) raises:
        """Queue (and send once `batch_size` is reached) metric data points
        into the gauge/sum/histogram/exponential_histogram/summary tables."""
        for g in range(len(groups)):
            ref grp = groups[g]
            var c = GroupCtx(
                grp.resource.attributes,
                grp.resource.schema_url,
                grp.scope.name,
                grp.scope.version,
                grp.scope.attributes,
                grp.scope.schema_url,
                grp.scope.dropped_attributes_count,
            )
            for m in range(len(grp.metrics)):
                ref met = grp.metrics[m]
                if met.kind == MetricKind.GAUGE:
                    for i in range(len(met.number_points)):
                        self._add(
                            T_GAUGE,
                            number_row(
                                c,
                                met.name,
                                met.description,
                                met.unit,
                                met.number_points[i],
                                False,
                                0,
                                False,
                            ),
                        )
                elif met.kind == MetricKind.SUM:
                    for i in range(len(met.number_points)):
                        self._add(
                            T_SUM,
                            number_row(
                                c,
                                met.name,
                                met.description,
                                met.unit,
                                met.number_points[i],
                                True,
                                met.temporality,
                                met.is_monotonic,
                            ),
                        )
                elif met.kind == MetricKind.HISTOGRAM:
                    for i in range(len(met.histogram_points)):
                        self._add(
                            T_HISTOGRAM,
                            histogram_row(
                                c,
                                met.name,
                                met.description,
                                met.unit,
                                met.histogram_points[i],
                                met.temporality,
                            ),
                        )
                elif met.kind == MetricKind.EXP_HISTOGRAM:
                    for i in range(len(met.exp_histogram_points)):
                        self._add(
                            T_EXP_HISTOGRAM,
                            exp_histogram_row(
                                c,
                                met.name,
                                met.description,
                                met.unit,
                                met.exp_histogram_points[i],
                                met.temporality,
                            ),
                        )
                elif met.kind == MetricKind.SUMMARY:
                    for i in range(len(met.summary_points)):
                        self._add(
                            T_SUMMARY,
                            summary_row(
                                c,
                                met.name,
                                met.description,
                                met.unit,
                                met.summary_points[i],
                            ),
                        )
