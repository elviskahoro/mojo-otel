"""E2E-GZ-001: OTAP logs sent with gRPC gzip compression are accepted and
decoded by the real OpenTelemetry Collector (otelarrow receiver)."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_gzip_otap.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_gzip.yaml >"
        " /tmp/otelcol_gzip.log 2>&1 & echo $! > /tmp/otelcol_gzip.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_gzip.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_gzip.log")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var ex = OtapLogExporter("127.0.0.1", 14417, res, batch_size=4, compression="gzip")
    for i in range(10):
        var r = LogRecord("hello " + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        r.severity_text = "INFO"
        r.attributes.append(KeyValue("n", AnyValue(i)))
        r.attributes.append(KeyValue("ok", AnyValue(True)))
        r.attributes.append(KeyValue("f", AnyValue(0.5 * Float64(i))))
        r.attributes.append(KeyValue("s", AnyValue("v" + String(i % 3))))
        var raw = List[UInt8]()
        raw.append(1)
        raw.append(255)
        r.attributes.append(KeyValue("y", AnyValue(raw^)))
        ex.emit(r^)
    ex.shutdown()
    var good = ex.exported == 10 and ex.dropped == 0 and ex.reconnects == 0
    sleep_ms(1500)
    var rc = sh(
        "python3 -I tests/pyref/check_collector_out.py /tmp/otelcol_gzip_otap.jsonl 10"
    )
    _ = sh("kill $(cat /tmp/otelcol_gzip.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol_gzip.log")
    print("E2E-GZ-001 ok")
