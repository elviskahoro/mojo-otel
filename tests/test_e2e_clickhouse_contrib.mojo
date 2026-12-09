"""CH-CMP-001..006: our ClickHouse exporter writes the same rows as the real
OpenTelemetry Collector contrib `clickhouse` exporter. Identical data goes
through the Collector (OTLP/HTTP JSON in, contrib exporter to database
contrib_cmp) and through ClickHouseExporter (database mojo_cmp); every column
common to both tables is compared (as a sorted multiset of toString values) and
then whole rows (EXCEPT both ways).

Documented intentional differences are listed in KNOWN_DIFF below."""

from mojo_otel.clickhouse.exporter import ClickHouseExporter, T_LOGS, N_TABLES
from mojo_otel.http.client import HttpClient
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from tests.pyref.ch_data import make_logs, make_metrics, make_spans
from tests.pyref.ch_harness import CH_HTTP, start_clickhouse, stop_clickhouse
from tests.pyref.harness import check, sh, sleep_ms


def post_otlp(mut c: HttpClient, path: String, body: String) raises:
    var h = List[String]()
    var r = c.post(
        "http://127.0.0.1:14507" + path, body.as_bytes(), "application/json", h
    )
    if r.status != 200:
        raise Error(
            "collector rejected "
            + path
            + ": "
            + String(r.status)
            + " "
            + String(from_utf8_lossy=Span(r.body))
        )


def tsv(mut ex: ClickHouseExporter, sql: String) raises -> String:
    return String(ex.query(sql + " FORMAT TSVRaw").strip())


def compare_table(
    mut ex: ClickHouseExporter, table: String, skip: String
) raises -> Int:
    """Compare mojo_cmp.<table> with contrib_cmp.<table>; returns row count."""
    var na = tsv(ex, "SELECT count() FROM contrib_cmp." + table)
    var nb = tsv(ex, "SELECT count() FROM mojo_cmp." + table)
    print("  " + table + ": contrib rows=" + na + " mojo rows=" + nb)
    check(na == nb, table + " row count differs")
    check(na != "0", table + " has no rows")
    var cols = tsv(
        ex,
        "SELECT arrayStringConcat(groupArray(name), ',') FROM (SELECT name FROM"
        " system.columns WHERE database='contrib_cmp' AND table='"
        + table
        + "' AND default_kind NOT IN ('MATERIALIZED','ALIAS') ORDER BY position)",
    )
    var common = String()
    var bad = 0
    for c in cols.split(","):
        var col = String(c)
        var inb = tsv(
            ex,
            "SELECT count() FROM system.columns WHERE database='mojo_cmp' AND table='"
            + table
            + "' AND name='"
            + col
            + "'",
        )
        if inb == "0":
            print("    MISSING in mojo table: " + col)
            bad += 1
            continue
        if col.find("Timestamp") and table.find("traces") and col == "Events.Timestamp":
            pass
        var q = (
            "SELECT (SELECT arraySort(groupArray(toString(`"
            + col
            + "`))) FROM contrib_cmp."
            + table
            + ") = (SELECT arraySort(groupArray(toString(`"
            + col
            + "`))) FROM mojo_cmp."
            + table
            + ")"
        )
        if tsv(ex, q) != "1":
            print("    DIFF column " + col)
            var arr_a = (
                "(SELECT groupArray(toString(`"
                + col
                + "`)) FROM contrib_cmp."
                + table
                + ")"
            )
            var arr_b = (
                "(SELECT groupArray(toString(`"
                + col
                + "`)) FROM mojo_cmp."
                + table
                + ")"
            )
            print(
                "      only in contrib: "
                + tsv(
                    ex,
                    "SELECT substring(toString(arrayFilter(x -> NOT has("
                    + arr_b
                    + ", x), "
                    + arr_a
                    + ")[1]),1,500)",
                )
            )
            print(
                "      only in mojo   : "
                + tsv(
                    ex,
                    "SELECT substring(toString(arrayFilter(x -> NOT has("
                    + arr_a
                    + ", x), "
                    + arr_b
                    + ")[1]),1,500)",
                )
            )
            bad += 1
        else:
            if common.byte_length() > 0:
                common += ","
            common += "`" + col + "`"
    check(bad == 0, table + ": " + String(bad) + " column(s) differ")
    var ab = tsv(
        ex,
        "SELECT count() FROM (SELECT "
        + common
        + " FROM contrib_cmp."
        + table
        + " EXCEPT SELECT "
        + common
        + " FROM mojo_cmp."
        + table
        + ")",
    )
    var ba = tsv(
        ex,
        "SELECT count() FROM (SELECT "
        + common
        + " FROM mojo_cmp."
        + table
        + " EXCEPT SELECT "
        + common
        + " FROM contrib_cmp."
        + table
        + ")",
    )
    check(
        ab == "0" and ba == "0",
        table + ": row EXCEPT contrib-mojo=" + ab + " mojo-contrib=" + ba,
    )
    return Int(atol(na))


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    start_clickhouse()
    var ex = ClickHouseExporter(
        "http://127.0.0.1:" + String(CH_HTTP), database="mojo_cmp"
    )
    ex.exec("DROP DATABASE IF EXISTS contrib_cmp")
    ex.exec("DROP DATABASE IF EXISTS mojo_cmp")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_ch.yaml >"
        " /tmp/otelcol_ch.log 2>&1 & echo $! > /tmp/otelcol_ch.pid"
    )
    var up = False
    for _i in range(100):
        if sh("curl -s -o /dev/null http://127.0.0.1:14507/") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_ch.log")
    var http = HttpClient(use_env_proxy=False)
    var logs = make_logs()
    var spans = make_spans()
    var metrics = make_metrics()
    post_otlp(http, "/v1/logs", encode_log_groups(logs))
    post_otlp(http, "/v1/traces", encode_trace_groups(spans))
    post_otlp(http, "/v1/metrics", encode_metric_groups(metrics))
    ex.export_logs(logs)
    ex.export_traces(spans)
    ex.export_metrics(metrics)
    ex.flush()
    _ = sh("kill $(cat /tmp/otelcol_ch.pid) 2>/dev/null")
    sleep_ms(500)
    print("CH-CMP: collector log:")
    _ = sh("head -c 2000 /tmp/otelcol_ch.log")
    _ = compare_table(ex, "otel_logs", "")
    print("CH-CMP-001 logs ok")
    _ = compare_table(ex, "otel_traces", "")
    print("CH-CMP-002 traces ok")
    _ = compare_table(ex, "otel_metrics_gauge", "")
    print("CH-CMP-003 gauge ok")
    _ = compare_table(ex, "otel_metrics_sum", "")
    print("CH-CMP-004 sum ok")
    _ = compare_table(ex, "otel_metrics_histogram", "")
    print("CH-CMP-005 histogram ok")
    _ = compare_table(ex, "otel_metrics_exponential_histogram", "")
    _ = compare_table(ex, "otel_metrics_summary", "")
    print("CH-CMP-006 exponential histogram and summary ok")
    ex.shutdown()
    stop_clickhouse()
