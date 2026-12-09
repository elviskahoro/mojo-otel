"""COL-500..COL-519: Prometheus text parser and the conversion to OTLP metrics
(unit tests), plus COL-520..COL-539 the REAL collector's prometheus receiver
and mojo-otelcol scraping the same targets (tests/pyref/prom_diff.py compares
the file exporter output after normalisation)."""

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.promrecv import (
    PrometheusReceiver,
    ScrapeTarget,
    convert_scrape,
)
from mojo_otel.collector.promtext import parse_prom_text
from mojo_otel.collector.yaml import parse_yaml
from mojo_otel.sdk.metrics import MetricKind
from mojo_otel.sdk.types import AnyValue, KeyValue
from std.collections import Dict
from tests.pyref.colproc import collector_cmd, signal_collector
from tests.pyref.harness import check, sh, sleep_ms

comptime TEXT = """# HELP http_requests_total The total \\\\ requests.
# TYPE http_requests_total counter
http_requests_total{method="post",code="200"} 1027 1395066363000
http_requests_total{method="post",code="400"} 3
# TYPE temp gauge
temp{place="a\\"b\\\\c\\nd"} -3.5
temp{place="x"} NaN
temp{place="y"} +Inf
temp{place="z"} -Inf
# TYPE lat histogram
lat_bucket{le="0.5"} 9
lat_bucket{le="0.1"} 5
lat_bucket{le="+Inf"} 12
lat_sum 4.25
lat_count 12
# TYPE rpc summary
rpc{quantile="0.5"} 0.2
rpc{quantile="0.99"} 0.9
rpc_sum 17.5
rpc_count 40
untyped_thing{a="b"} 7
# TYPE sc_total counter
sc_total{otel_scope_name="myscope",otel_scope_version="1.2",x="1"} 4
target_info{env="prod"} 1
"""


def target() -> ScrapeTarget:
    var t = ScrapeTarget()
    t.job = "j"
    t.address = "h:9100"
    t.label_keys.append("env")
    t.label_vals.append("dev")
    return t^


def attr(a: List[KeyValue], k: String) -> String:
    for i in range(len(a)):
        if a[i].key == k:
            return a[i].value.s
    return "<none>"


def main() raises:
    # ---- COL-500 parser ----
    var p = parse_prom_text(TEXT)
    check(len(p.samples) == 18, "COL-500 sample count " + String(len(p.samples)))
    check(p.type_of("lat") == "histogram" and p.type_of("nope") == "", "COL-500 TYPE")
    check(
        p.help_of("http_requests_total") == "The total \\ requests.",
        "COL-500 HELP unescape: " + p.help_of("http_requests_total"),
    )
    check(
        p.samples[0].has_ts and p.samples[0].ts_ms == 1395066363000, "COL-500 timestamp"
    )
    check(
        p.samples[2].vals[0] == 'a"b\\c\nd',
        "COL-501 label escapes: " + p.samples[2].vals[0],
    )
    check(p.samples[3].value != p.samples[3].value, "COL-502 NaN")
    check(
        p.samples[4].value > 1e308 and p.samples[5].value < -1e308, "COL-502 +Inf/-Inf"
    )
    var om = parse_prom_text(
        '# TYPE a gauge\n# UNIT a bytes\na 1 # {trace_id="x"} 1 2\n# EOF\nb 2\n'
    )
    check(
        om.eof and len(om.samples) == 1 and om.unit_of("a") == "bytes",
        "COL-503 OpenMetrics EOF/UNIT/exemplar",
    )
    var bad = False
    try:
        _ = parse_prom_text("a{x=1} 2\n")
    except:
        bad = True
    check(bad, "COL-504 unquoted label value is an error")
    bad = False
    try:
        _ = parse_prom_text("a 1 2 3\nb\n")
    except:
        bad = True
    check(bad, "COL-504 missing value is an error")
    print("COL-500..504 ok")

    # ---- COL-510 conversion ----
    var t = target()
    var b = convert_scrape(t, p, True, UInt64(5_000_000_000_000), 0.25)
    check(
        len(b.metrics) == 2,
        "COL-510 two scope groups (default + myscope): " + String(len(b.metrics)),
    )
    var g = b.metrics[0].copy()
    check(
        attr(g.resource.attributes, "service.name") == "j"
        and attr(g.resource.attributes, "service.instance.id") == "h:9100",
        "COL-511 job/instance resource",
    )
    check(
        attr(g.resource.attributes, "server.port") == "9100"
        and attr(g.resource.attributes, "url.scheme") == "http",
        "COL-511 server.port/url.scheme",
    )
    check(
        attr(g.resource.attributes, "env") == "dev"
        and attr(g.resource.attributes, "exported_env") == "prod",
        "COL-512 target_info labels become resource attributes",
    )
    var by = Dict[String, Int]()
    for i in range(len(g.metrics)):
        by[g.metrics[i].name] = i
    var up = g.metrics[by["up"]].copy()
    check(
        up.number_points[0].double_value == 1.0
        and attr(up.number_points[0].attributes, "env") == "dev",
        "COL-514 up",
    )
    check(
        "scrape_duration_seconds" in by
        and "scrape_samples_scraped" in by
        and "scrape_series_added" in by
        and "scrape_samples_post_metric_relabeling" in by,
        "COL-514 synthetic series",
    )
    check(
        g.metrics[by["scrape_samples_scraped"]].number_points[0].double_value == 18.0,
        "COL-514 samples scraped",
    )
    var c = g.metrics[by["http_requests_total"]].copy()
    check(
        c.kind == MetricKind.SUM
        and c.is_monotonic
        and len(c.number_points) == 2
        and c.description == "The total \\ requests.",
        "COL-515 counter is monotonic cumulative Sum",
    )
    check(
        c.number_points[0].time_unix_nano == 1395066363000000000,
        "COL-515 sample timestamp honored",
    )
    var gm = g.metrics[by["temp"]].copy()
    check(gm.kind == MetricKind.GAUGE and len(gm.number_points) == 4, "COL-516 gauge")
    var h = g.metrics[by["lat"]].copy()
    check(
        h.kind == MetricKind.HISTOGRAM and len(h.histogram_points) == 1,
        "COL-517 histogram family",
    )
    var hp = h.histogram_points[0].copy()
    check(
        len(hp.explicit_bounds) == 2
        and hp.explicit_bounds[0] == 0.1
        and hp.explicit_bounds[1] == 0.5,
        "COL-517 sorted bounds",
    )
    check(
        len(hp.bucket_counts) == 3
        and hp.bucket_counts[0] == 5
        and hp.bucket_counts[1] == 4
        and hp.bucket_counts[2] == 3,
        "COL-517 cumulative -> per-bucket",
    )
    check(hp.count == 12 and hp.sum == 4.25, "COL-517 count/sum")
    var sm = g.metrics[by["rpc"]].copy()
    check(
        sm.kind == MetricKind.SUMMARY
        and len(sm.summary_points[0].quantiles) == 2
        and sm.summary_points[0].count == 40,
        "COL-518 summary",
    )
    var sc = b.metrics[1].metrics[0].copy()
    check(
        b.metrics[1].scope.name == "myscope"
        and b.metrics[1].scope.version == "1.2"
        and sc.name == "sc_total",
        "COL-513 otel_scope_*",
    )
    check(
        attr(sc.number_points[0].attributes, "x") == "1"
        and len(sc.number_points[0].attributes) == 2,
        "COL-513 scope labels are not point attributes",
    )
    var un = g.metrics[by["untyped_thing"]].copy()
    check(
        un.kind == MetricKind.GAUGE and un.metadata[0].value.s == "unknown",
        "COL-519 untyped is a gauge",
    )
    # a second scrape adds no new series
    var b2 = convert_scrape(t, p, True, UInt64(6_000_000_000_000), 0.1)
    var added = 0.0
    for i in range(len(b2.metrics[0].metrics)):
        if b2.metrics[0].metrics[i].name == "scrape_series_added":
            added = b2.metrics[0].metrics[i].number_points[0].double_value
    check(added == 0.0, "COL-514 scrape_series_added counts new series only")
    # label conflicts
    var t2 = target()
    var clash = parse_prom_text('m{env="x",job="jj"} 1\n')
    var b3 = convert_scrape(t2, clash, True, UInt64(1), 0.0)
    var mm = b3.metrics[0].metrics[len(b3.metrics[0].metrics) - 1].copy()
    check(
        attr(mm.number_points[0].attributes, "exported_env") == "x"
        and attr(mm.number_points[0].attributes, "env") == "dev"
        and attr(mm.number_points[0].attributes, "exported_job") == "jj",
        "COL-519 clashing labels get exported_ (honor_labels off)",
    )
    var t3 = target()
    t3.honor_labels = True
    var b4 = convert_scrape(t3, clash, True, UInt64(1), 0.0)
    var m4 = b4.metrics[0].metrics[len(b4.metrics[0].metrics) - 1].copy()
    check(
        attr(m4.number_points[0].attributes, "env") == "x",
        "COL-519 honor_labels keeps scraped label",
    )
    # failed scrape
    var t4 = target()
    var b5 = convert_scrape(t4, parse_prom_text(""), False, UInt64(1), 0.0)
    check(
        len(b5.metrics) == 1
        and len(b5.metrics[0].metrics) == 5
        and b5.metrics[0].metrics[0].number_points[0].double_value == 0.0,
        "COL-514 failed scrape: up 0 and nothing else",
    )
    print("COL-510..519 ok")

    # ---- COL-505 config ----
    var rc = PrometheusReceiver.from_config(
        parse_yaml(
            "config:\n  scrape_configs:\n    - job_name: a\n      scrape_interval: 5s\n"
            "      scrape_timeout: 2s\n      metrics_path: m\n      scheme: https\n    "
            "  basic_auth: {username: u, password: p}\n      static_configs:\n        -"
            " targets: ['x:1', 'y:2']\n          labels: {k: v}\n"
        )
    )
    check(
        len(rc.targets) == 2
        and rc.targets[0].interval_ms == 5000
        and rc.targets[1].timeout_ms == 2000
        and rc.targets[0].path == "/m",
        "COL-505 config parsed",
    )
    check(
        rc.targets[0].headers[0] == "Authorization: Basic dTpw",
        "COL-505 basic auth header: " + rc.targets[0].headers[0],
    )
    var bad2 = False
    try:
        _ = PrometheusReceiver.from_config(
            parse_yaml(
                "config:\n  scrape_configs:\n    - job_name: a\n      scrape_interval:"
                " 1s\n      scrape_timeout: 5s\n"
            )
        )
    except:
        bad2 = True
    check(bad2, "COL-505 timeout > interval rejected")
    print("COL-505 ok")

    if sh('test -n "$MOJO_OTELCOL_BIN" && test -x build/otelcol/otelcol-contrib') != 0:
        print("COL-520+ skipped (needs MOJO_OTELCOL_BIN and build/otelcol)")
        return
    _ = sh("bash scripts/fetch_otelcol.sh")
    check(
        sh("python3 -I tests/pyref/prom_diff.py") == 0,
        "COL-520..539 real vs mojo prometheus receiver differ (see above)",
    )
    print("COL-520..539 ok")
