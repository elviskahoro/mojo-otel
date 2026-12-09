"""CH-E2E-001..008: ClickHouseExporter against a real ClickHouse server:
schema creation, logs/traces/metrics round trip with exact row contents, a
10k-row batch, retry through a flaky proxy and error propagation."""

from mojo_otel.clickhouse.exporter import ClickHouseExporter
from mojo_otel.sdk.metrics import Metric, MetricGroup, NumberDataPoint
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.ch_data import T0, make_logs, make_metrics, make_spans, resource, scope
from tests.pyref.ch_harness import CH_HTTP, start_clickhouse, stop_clickhouse
from tests.pyref.harness import check, sh, sleep_ms


def q(mut ex: ClickHouseExporter, sql: String) raises -> String:
    return String(ex.query(sql + " FORMAT TSVRaw").strip())


def expect(mut ex: ClickHouseExporter, sql: String, want: String, what: String) raises:
    var got = q(ex, sql)
    check(got == want, what + ": got [" + got + "] want [" + want + "]")


def main() raises:
    start_clickhouse()
    var url = "http://127.0.0.1:" + String(CH_HTTP)
    var ex = ClickHouseExporter(url, database="e2e")
    var logs = make_logs()
    ex.export_logs(logs)
    ex.export_traces(make_spans())
    ex.export_metrics(make_metrics())
    check(ex.pending_rows() > 0, "buffered")
    ex.flush()
    check(ex.pending_rows() == 0 and ex.dropped_rows == 0, "flushed")
    expect(
        ex,
        "SELECT count() FROM system.tables WHERE database='e2e'",
        "7",
        "CH-E2E-001 seven tables",
    )
    expect(ex, "SELECT count() FROM e2e.otel_logs", "20", "CH-E2E-002 log rows")
    expect(
        ex,
        (
            "SELECT SeverityText, ServiceName, ScopeName, ScopeVersion,"
            " LogAttributes['i'], ResourceAttributes['process.pid'],"
            " toUnixTimestamp64Nano(Timestamp) FROM e2e.otel_logs WHERE Body='log"
            " body 2'"
        ),
        "ERROR\tsvc-a\tlib-a\t1.2.3\t2\t4242\t"
        + String(T0 + 2 * 1_000_000_007 + 123456789),
        "CH-E2E-002 log row",
    )
    expect(
        ex,
        (
            "SELECT lengthUTF8(Body), position(Body, '\u4e2d') > 0,"
            " countSubstrings(Body, '\n') FROM e2e.otel_logs WHERE Body LIKE 'unicode%'"
        ),
        "43\t1\t1",
        "CH-E2E-003 unicode body",
    )
    expect(
        ex,
        (
            "SELECT LogAttributes['uni'], length(LogAttributes['dbl_big']) FROM"
            " e2e.otel_logs WHERE Body='log body 0'"
        ),
        "h\u00e9llo \u4e16\u754c \U0001f600 end\t5",
        "CH-E2E-003 unicode attr",
    )
    expect(
        ex,
        (
            "SELECT toUnixTimestamp64Nano(Timestamp) FROM e2e.otel_logs WHERE"
            " Body='observed only'"
        ),
        String(T0 + 999),
        "CH-E2E-002 observed fallback",
    )
    expect(
        ex,
        "SELECT count() FROM e2e.otel_logs WHERE ServiceName=''",
        "1",
        "CH-E2E-002 no service",
    )
    expect(ex, "SELECT count() FROM e2e.otel_traces", "7", "CH-E2E-004 spans")
    expect(
        ex,
        (
            "SELECT SpanName, SpanKind, StatusCode, StatusMessage, Duration,"
            " length(`Events.Name`), length(`Links.TraceId`), ParentSpanId != '' FROM"
            " e2e.otel_traces WHERE SpanName='op-5'"
        ),
        "op-5\tConsumer\tError\tstatus \u00e9 5\t500005\t2\t2\t1",
        "CH-E2E-004 span row",
    )
    expect(
        ex,
        (
            "SELECT `Events.Name`, `Events.Attributes`[1]['ev.k'] FROM e2e.otel_traces"
            " WHERE SpanName='op-2'"
        ),
        "['event-0\u4e2d','event-1\u4e2d']\tv0",
        "CH-E2E-004 events",
    )
    expect(ex, "SELECT count() FROM e2e.otel_metrics_gauge", "9", "CH-E2E-005 gauge")
    expect(
        ex,
        (
            "SELECT count(), sum(IsMonotonic), max(AggregationTemporality) FROM"
            " e2e.otel_metrics_sum"
        ),
        "8\t4\t2",
        "CH-E2E-005 sum",
    )
    expect(
        ex,
        (
            "SELECT BucketCounts, ExplicitBounds, Min, Max, Count FROM"
            " e2e.otel_metrics_histogram WHERE Attributes['route']='/a/0'"
        ),
        "[1,2,7]\t[1,5.5]\t0.25\t99.5\t10",
        "CH-E2E-005 histogram",
    )
    expect(
        ex,
        (
            "SELECT Scale, PositiveOffset, PositiveBucketCounts, NegativeBucketCounts"
            " FROM e2e.otel_metrics_exponential_histogram WHERE"
            " Attributes['shape']='exp0'"
        ),
        "3\t-4\t[1,2,3,4,5]\t[3]",
        "CH-E2E-005 exp histogram",
    )
    expect(
        ex,
        (
            "SELECT `ValueAtQuantiles.Quantile`, `ValueAtQuantiles.Value` FROM"
            " e2e.otel_metrics_summary WHERE Attributes['q']='1'"
        ),
        "[0,0.5,0.99]\t[1,50.5,99.25]",
        "CH-E2E-005 summary",
    )
    expect(
        ex,
        (
            "SELECT `Exemplars.Value`, length(`Exemplars.TraceId`[1]) FROM"
            " e2e.otel_metrics_gauge WHERE Attributes['p']='1' AND"
            " MetricName='test.gauge'"
        ),
        "[5,2.75,0]\t32",
        "CH-E2E-005 exemplars",
    )
    print("CH-E2E-001..005 ok")

    # CH-E2E-006: 10k rows in one batch (and batch_size splitting).
    var big = ClickHouseExporter(
        url, database="e2e", table_prefix="big", batch_size=4000
    )
    var g = LogGroup(resource("bulk"), scope("bulk"))
    for i in range(10000):
        var r = LogRecord("bulk " + String(i), 9)
        r.time_unix_nano = UInt64(T0 + i)
        r.attributes.append(KeyValue("i", AnyValue(i)))
        g.records.append(r^)
    var gl = List[LogGroup]()
    gl.append(g^)
    big.export_logs(gl)
    big.flush()
    expect(
        big,
        (
            "SELECT count(), uniqExact(Body), sum(toInt64(LogAttributes['i'])) FROM"
            " e2e.big_logs"
        ),
        "10000\t10000\t49995000",
        "CH-E2E-006 10k",
    )
    check(big.requests >= 3 + 8, "batch split into several requests")
    big.shutdown()
    print("CH-E2E-006 ok")

    # CH-E2E-007: retry on transient failures through a flaky proxy.
    _ = sh(
        "python3 -I tests/pyref/ch_flaky_proxy.py 18124 18123 '503,500:252,pass'"
        " >/tmp/ch_proxy.log 2>&1 & echo $! > /tmp/ch_proxy.pid"
    )
    sleep_ms(1000)
    var rx = ClickHouseExporter(
        "http://127.0.0.1:18124",
        database="e2e",
        table_prefix="retry",
        create_schema=False,
    )
    ex.exec("CREATE TABLE IF NOT EXISTS e2e.retry_logs AS e2e.otel_logs")
    var rg = LogGroup(resource("retry"), scope("retry"))
    rg.records.append(LogRecord("once"))
    var rgl = List[LogGroup]()
    rgl.append(rg^)
    rx.export_logs(rgl)
    rx.flush()
    check(
        rx.retries == 2 and rx.exported_rows == 1,
        "CH-E2E-007 retries=" + String(rx.retries),
    )
    expect(ex, "SELECT count() FROM e2e.retry_logs", "1", "CH-E2E-007 exactly one row")
    _ = sh("kill $(cat /tmp/ch_proxy.pid) 2>/dev/null")
    # permanent error: not retried, propagated with the code, batch dropped.
    var bad = ClickHouseExporter(
        url, database="e2e", table_prefix="nope", create_schema=False
    )
    bad.export_logs(rgl)
    var failed = False
    try:
        bad.flush()
    except e:
        failed = True
        check("Code: 60" in String(e), "CH-E2E-008 error text: " + String(e))
    check(
        failed
        and bad.retries == 0
        and bad.dropped_rows == 1
        and bad.last_error_code == 60,
        "CH-E2E-008 permanent",
    )
    # transient exhaustion keeps the buffer.
    var down = ClickHouseExporter(
        "http://127.0.0.1:18199", create_schema=False, max_retries=1
    )
    down.export_logs(rgl)
    failed = False
    try:
        down.flush()
    except:
        failed = True
    check(
        failed and down.pending_rows() == 1 and down.retries == 1,
        "CH-E2E-008 transient keeps buffer",
    )
    # auth failure
    var wrong = ClickHouseExporter(
        url, username="nobody", password="x", create_schema=False
    )
    wrong.export_logs(rgl)
    failed = False
    try:
        wrong.flush()
    except:
        failed = True
    check(failed and wrong.retries == 0, "CH-E2E-008 auth permanent")
    print("CH-E2E-007..008 ok")
    ex.shutdown()
    stop_clickhouse()
