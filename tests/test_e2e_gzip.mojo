"""E2E-GZ-001: OTAP logs sent with gRPC gzip compression are accepted and
decoded by the real OpenTelemetry Collector (otelarrow receiver)."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.dfe import dfe_down, dfe_up
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    dfe_up("gzip", 14417)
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
    _ = sh("cat /tmp/dfe_gzip_logs_*.jsonl > /tmp/otelcol_gzip_otap.jsonl")
    var rc = sh(
        "python3 -I tests/pyref/check_collector_out.py /tmp/otelcol_gzip_otap.jsonl 10"
    )
    dfe_down("gzip")
    check(good, "exporter counters")
    check(rc == 0, "engine output mismatch; see /tmp/dfe_gzip.log")
    print("E2E-GZ-001 ok")
