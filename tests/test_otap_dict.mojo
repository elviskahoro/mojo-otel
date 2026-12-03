"""OTAP-DICT-001..006: dictionary-encoded columns in OTAP payloads (spec 4.2,
4.3, 5). Streams are decoded with pyarrow.

001/002/003: logs / traces / metrics: scope, severity_text, ids, names, units
use Dict(u8); attribute `key` starts Dict(u8) and overflows to Dict(u16)
mid-run (a schema reset: new schema_id, fresh IPC stream), `str` is Dict(u16).
004: more than 65536 distinct keys fall back to plain Utf8.
005: dictionaries shrink repetitive payloads (bytes compared with plain).
006: schema_id is stable between resets and changes exactly at a reset."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.sdk.metrics import Metric
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope
from tests.pyref.dict_data import dict_log, dict_metric, dict_span
from tests.pyref.harness import check


def resource() -> Resource:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    return res^


def rep_log(i: Int) -> LogRecord:
    """Repetitive production-like record: few distinct values."""
    var r = LogRecord("request handled")
    r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
    r.severity_text = "INFO"
    r.attributes.append(KeyValue("service.name", AnyValue("checkout")))
    r.attributes.append(KeyValue("cloud.region", AnyValue("us-east-1")))
    r.attributes.append(KeyValue("deployment.environment", AnyValue("production")))
    r.attributes.append(
        KeyValue("http.request.method", AnyValue("GET" if i % 4 else "POST"))
    )
    r.attributes.append(
        KeyValue("http.route", AnyValue("/api/v1/orders/" + String(i % 3)))
    )
    return r^


def run_logs(dictionaries: Bool, nb: Int, per: Int, prefix: String) raises -> Int:
    var enc = OtapLogsEncoder()
    enc.set_dictionaries(dictionaries)
    var res = resource()
    var total = 0
    for b in range(nb):
        var recs = List[LogRecord]()
        for i in range(per):
            recs.append(rep_log(b * per + i))
        var bar = enc.encode(res, Scope(), recs)
        var raw = bar.encode()
        total += len(raw)
        write_file(prefix + String(b) + ".pb", raw)
    return total


def main() raises:
    # OTAP-DICT-001: logs, 600 records in 30 batches
    var lenc = OtapLogsEncoder()
    var res0 = resource()
    for b in range(30):
        var recs = List[LogRecord]()
        for i in range(20):
            recs.append(dict_log(b * 20 + i))
        write_file(
            "/tmp/otap_dict_logs" + String(b) + ".pb",
            lenc.encode(res0, Scope(), recs).encode(),
        )
    run_checker("check_otap_dict.py", "/tmp/otap_dict_logs 30 600", "logs")
    print("OTAP-DICT-001 ok")

    # OTAP-DICT-002: traces
    var tenc = OtapTracesEncoder()
    var res = resource()
    for b in range(30):
        var g = SpanGroup(res, Scope())
        for i in range(20):
            g.spans.append(dict_span(b * 20 + i))
        var groups = List[SpanGroup]()
        groups.append(g^)
        write_file(
            "/tmp/otap_dict_traces" + String(b) + ".pb", tenc.encode(groups).encode()
        )
    run_checker("check_otap_dict.py", "/tmp/otap_dict_traces 30 600", "traces")
    print("OTAP-DICT-002 ok")

    # OTAP-DICT-003: metrics
    var menc = OtapMetricsEncoder()
    for b in range(30):
        var ms = List[Metric]()
        for i in range(20):
            ms.append(dict_metric(b * 20 + i))
        write_file(
            "/tmp/otap_dict_metrics" + String(b) + ".pb",
            menc.encode(res, Scope(), ms).encode(),
        )
    run_checker("check_otap_dict.py", "/tmp/otap_dict_metrics 30 600", "metrics")
    print("OTAP-DICT-003 ok")

    # OTAP-DICT-004: 70000 distinct keys: u8 -> u16 -> plain
    var penc = OtapLogsEncoder()
    var nxt = 0
    var nfiles = 0
    while nxt < 70000:
        var recs = List[LogRecord]()
        var cnt = 200 if nxt == 0 else 1000
        for _ in range(cnt):
            var r = LogRecord("x")
            r.attributes.append(KeyValue("pk" + String(nxt), AnyValue(1)))
            recs.append(r^)
            nxt += 1
        write_file(
            "/tmp/otap_dict_plain" + String(nfiles) + ".pb",
            penc.encode(res, Scope(), recs).encode(),
        )
        nfiles += 1
    check(penc.log_attrs.resets == 2, "two resets (u8->u16->plain)")
    run_checker(
        "check_otap_dict_plain.py",
        "/tmp/otap_dict_plain",
        String(nfiles) + " " + String(nxt),
    )
    print("OTAP-DICT-004 ok")

    # OTAP-DICT-005: repetitive data, 40 batches x 50 records, 8 distinct values
    var plain = run_logs(False, 40, 50, "/tmp/otap_dict_size_plain")
    var dct = run_logs(True, 40, 50, "/tmp/otap_dict_size_dict")
    print("OTAP-DICT-005 bytes: plain", plain, "dict", dct)
    check(dct * 3 < plain * 2, "dictionary payloads are at least a third smaller")

    # OTAP-DICT-006: schema_id stable until a reset, then new
    var enc = OtapLogsEncoder()
    var ids = List[String]()
    for b in range(30):
        var recs = List[LogRecord]()
        for i in range(20):
            recs.append(dict_log(b * 20 + i))
        var bar = enc.encode(res, Scope(), recs)
        for p in bar.arrow_payloads:
            if p.type == 31:
                ids.append(p.schema_id)
    var changes = 0
    for i in range(1, len(ids)):
        if ids[i] != ids[i - 1]:
            changes += 1
    check(changes == 1, "exactly one schema reset for 600 distinct keys")
    check(enc.log_attrs.resets == 1, "reset counter")
    print("OTAP-DICT-006 ok")
