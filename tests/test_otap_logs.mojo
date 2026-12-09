"""OTAP-LOGS-001: LOGS/LOG_ATTRS/RESOURCE_ATTRS payloads decode with pyarrow and
match the OTAP schema and values; OTAP-LOGS-002: second batch on the same
encoder omits the schema message and still decodes as one stream."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    var enc = OtapLogsEncoder()
    for batch in range(2):
        var recs = List[LogRecord]()
        for i in range(3):
            var r = LogRecord("line " + String(batch * 3 + i))
            r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
            r.severity_text = "INFO"
            r.attributes.append(KeyValue("n", AnyValue(i)))
            r.attributes.append(KeyValue("ok", AnyValue(True)))
            r.attributes.append(KeyValue("f", AnyValue(1.5)))
            r.attributes.append(KeyValue("s", AnyValue("v")))
            var raw = List[UInt8]()
            raw.append(1)
            raw.append(255)
            r.attributes.append(KeyValue("y", AnyValue(raw^)))
            recs.append(r^)
        var bar = enc.encode(res, Scope(), recs)
        var path = "/tmp/otap_logs_bar" + String(batch) + ".pb"
        write_file(path, bar.encode())
    run_checker(
        "check_otap_logs.py", "/tmp/otap_logs_bar0.pb", "/tmp/otap_logs_bar1.pb"
    )
    print("OTAP-LOGS-001/002 ok")
