"""E2E-GZ-002: OTLP/HTTP logs sent gzip-compressed over one keep-alive
connection are accepted and decoded by the real OpenTelemetry Collector
(`otlp` receiver). Content is verified from the collector's file output."""

from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_gzip_otlp.jsonl /tmp/otelcol_gzip_otap.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_gzip.yaml >"
        " /tmp/otelcol_gzip_http.log 2>&1 & echo $! > /tmp/otelcol_gzip_http.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_gzip_http.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_gzip_http.log")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var ex = HttpLogExporter(
        "http://127.0.0.1:14418", res, batch_size=4, compression="gzip"
    )
    for i in range(10):
        var r = LogRecord("hello " + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        r.severity_text = "INFO"
        r.attributes.append(KeyValue("n", AnyValue(i)))
        ex.emit(r^)
    ex.flush()
    var good = ex.exported == 10 and ex.dropped == 0
    var reused = ex.client.reuses
    sleep_ms(1500)
    var rc = sh(
        "python3 -I tests/pyref/check_otlp_gzip_out.py /tmp/otelcol_gzip_otlp.jsonl 10"
    )
    _ = sh("kill $(cat /tmp/otelcol_gzip_http.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(reused >= 2, "keep-alive reused the connection, reuses=" + String(reused))
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_gzip_http.log")
    print("E2E-GZ-002 ok")
