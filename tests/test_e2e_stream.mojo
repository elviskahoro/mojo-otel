"""OTAP-STREAM-008: pipelined (max_inflight=8) OTAP log export of many small
batches is accepted and decoded by the Rust otap-dataflow engine."""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.dfe import dfe_down, dfe_up
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    dfe_up("stream", 14357)
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("mojo-demo")))
    var n = 400
    var ex = OtapLogExporter("127.0.0.1", 14357, res, batch_size=5, max_inflight=8)
    for i in range(n):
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
    var good = ex.exported == n and ex.dropped == 0 and ex.reconnects == 0
    sleep_ms(1500)
    _ = sh("cat /tmp/dfe_stream_logs_*.jsonl > /tmp/dfe_stream_all.jsonl")
    var rc = sh(
        "python3 -I tests/pyref/check_stream_collector.py"
        " /tmp/dfe_stream_all.jsonl "
        + String(n)
    )
    dfe_down("stream")
    check(
        good,
        "exporter counters "
        + String(ex.exported)
        + "/"
        + String(ex.dropped)
        + "/"
        + String(ex.reconnects),
    )
    check(rc == 0, "engine output mismatch; see /tmp/dfe_stream.log")
    print("OTAP-STREAM-008 ok")
