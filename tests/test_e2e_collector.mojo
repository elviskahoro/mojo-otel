"""E2E-001: logs sent with OTAP over gRPC are accepted and decoded by the real
OpenTelemetry Collector (contrib otelarrow receiver). Content is verified from
the collector's file exporter output."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.anyvalue_data import nested_record
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_out.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol.yaml >"
        " /tmp/otelcol.log 2>&1 & echo $! > /tmp/otelcol.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol.log")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var ex = OtapLogExporter("127.0.0.1", 14317, res, batch_size=4)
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
    for i in range(14):  # OTAP-CBOR-004: map/array attrs, map/array/scalar bodies
        ex.emit(nested_record(i))
    ex.shutdown()
    var good = ex.exported == 24 and ex.dropped == 0 and ex.reconnects == 0
    sleep_ms(1500)
    var rc = sh(
        "python3 -I tests/pyref/check_collector_out.py /tmp/otelcol_out.jsonl 10 14"
    )
    _ = sh("kill $(cat /tmp/otelcol.pid) 2>/dev/null")
    check(good, "exporter counters")
    check(rc == 0, "collector output mismatch; see /tmp/otelcol.log")
    print("E2E-001 ok")
