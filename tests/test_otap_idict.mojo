"""OTAP-IDICT-001..006: integer dictionary columns (spec section 5 "Optimized
Encodings"), decoded with pyarrow.

001: Arrow level: DictBuilder.integer (Int32 / Int64 / UInt16 values), delta
     dictionaries carry only the new entries, replacement, offset-only tails.
002: logs: severity_number Dict(u8) of Int32 and body.int Dict(u16) of Int64
     (full Int64 range incl. MIN/MAX), int attribute values Dict(u16).
003: logs: 600 distinct severity numbers: u8 -> u16 is a schema reset with a new
     schema_id, values survive.
004: traces: status.code Dict(u8) of Int32.
005: metrics: exemplar int_value Dict(u8) of Int64, int data point attributes.
006: dictionaries are sent as deltas: the dictionary bytes of a stream stay
     linear in the number of distinct values (no per-batch full copy).
OTAP-EXEMPLAR-001/002 live in tests/test_otap_exemplar.mojo."""

from mojo_otel.arrow import *
from mojo_otel.arrow.dictionary import int_key_bytes
from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.sdk.metrics import Exemplar, Metric, NumberDataPoint
from mojo_otel.sdk.trace import SpanGroup, Status
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource, Scope
from tests.pyref.dict_data import BASE, dict_span
from tests.pyref.harness import check

comptime I64_MIN = -9223372036854775807 - 1
comptime I64_MAX = 9223372036854775807


def resource() -> Resource:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    return res^


def big(i: Int) -> Int:
    var t = List[Int]()
    t.append(I64_MIN)
    t.append(I64_MAX)
    t.append(-1)
    t.append(0)
    t.append(42)
    return t[i % 5]


def sev(i: Int) -> Int:
    var t = List[Int]()
    t.append(1)
    t.append(5)
    t.append(9)
    t.append(13)
    t.append(17)
    t.append(21)
    t.append(24)
    return t[i % 7]


def int_log(i: Int, wide: Bool) -> LogRecord:
    var r = LogRecord("x", severity_number=(i * 7 if wide else sev(i)))
    r.time_unix_nano = UInt64(BASE + i)
    if wide:
        r.set_body(AnyValue(i * 1000003 - 300000000))
    elif i % 3 == 1:
        r.set_body(AnyValue("line " + String(i)))
    else:
        r.set_body(AnyValue(big(i)))
    r.attributes.append(KeyValue("n", AnyValue(i % 4 * 1000000)))
    r.attributes.append(KeyValue("w", AnyValue(big(i + 2))))
    return r^


def write_logs(prefix: String, wide: Bool, nb: Int, per: Int) raises:
    var enc = OtapLogsEncoder()
    var res = resource()
    for b in range(nb):
        var recs = List[LogRecord]()
        for i in range(per):
            recs.append(int_log(b * per + i, wide))
        write_file(
            prefix + String(b) + ".pb", enc.encode(res, Scope(), recs).encode()
        )


def _isch(name: String, bits: Int, signed: Bool, ib: Int) -> Schema:
    var s = Schema()
    s.add_field(dict_int_field(name, 0, bits, signed, ib))
    return s^


def _ibatch(mut db: DictBuilder) -> RecordBatchBuilder:
    var rb = RecordBatchBuilder()
    rb.add_column(db.finish())
    rb.add_dictionary(db.dictionary())
    return rb^


def arrow_level() raises:
    # Int32 values, UInt8 indices; second batch adds one entry (delta), third
    # adds none (no dictionary message), fourth replaces.
    var db = DictBuilder.integer(0, 32, 8)
    db.append_int_value(-5)
    db.append_int_value(7)
    db.append_int_value(-5)
    db.append_int_value(100000)
    var w = StreamWriter()
    var out = w.write_schema(_isch("c", 32, True, 8))
    out.extend(w.write_batch(_ibatch(db)))
    db.append_int_value(7)
    db.append_int_value(-2147483648)
    db.append_null()
    out.extend(w.write_batch(_ibatch(db)))
    db.append_int_value(-2147483648)
    out.extend(w.write_batch(_ibatch(db)))
    db.clear_dictionary()
    db.append_int_value(9)
    out.extend(w.write_batch(_ibatch(db)))
    out.extend(w.finish())
    write_file("/tmp/otap_idict_arrow32.arrows", out)
    run_checker("check_otap_idict.py", "/tmp/otap_idict_arrow32.arrows", "arrow32")

    # Int64 values with UInt16 indices, a tail-only DictValues (offset) batch.
    var w2 = StreamWriter()
    var o2 = w2.write_schema(_isch("c", 64, True, 16))
    var d1 = DictValues.integer(0, 64)
    d1.values.append(int_key_bytes(I64_MIN, 8))
    d1.values.append(int_key_bytes(I64_MAX, 8))
    var ab = ArrayBuilder.fixed(2)
    ab.append_int(1)
    ab.append_int(0)
    var rb1 = RecordBatchBuilder()
    rb1.add_column(ab.finish())
    rb1.add_dictionary(d1^)
    o2.extend(w2.write_batch(rb1))
    var d2 = DictValues.integer(0, 64)  # only the new entry, offset 2
    d2.offset = 2
    d2.values.append(int_key_bytes(-1, 8))
    var ab2 = ArrayBuilder.fixed(2)
    ab2.append_int(2)
    ab2.append_int(0)
    var rb2 = RecordBatchBuilder()
    rb2.add_column(ab2.finish())
    rb2.add_dictionary(d2^)
    o2.extend(w2.write_batch(rb2))
    var d3 = DictValues.integer(0, 64)
    d3.offset = 5  # tail starting after what was sent: rejected
    d3.values.append(int_key_bytes(1, 8))
    var ab3 = ArrayBuilder.fixed(2)
    ab3.append_int(0)
    var rb3 = RecordBatchBuilder()
    rb3.add_column(ab3.finish())
    rb3.add_dictionary(d3^)
    var raised = False
    try:
        _ = w2.write_batch(rb3)
    except:
        raised = True
    check(raised, "tail that skips unsent entries is rejected")
    o2.extend(w2.finish())
    write_file("/tmp/otap_idict_arrow64.arrows", o2)
    run_checker("check_otap_idict.py", "/tmp/otap_idict_arrow64.arrows", "arrow64")


def main() raises:
    arrow_level()
    print("OTAP-IDICT-001 ok")

    write_logs("/tmp/otap_idict_logs", False, 10, 30)
    run_checker("check_otap_idict.py", "/tmp/otap_idict_logs 10 300", "logs")
    print("OTAP-IDICT-002 ok")

    write_logs("/tmp/otap_idict_wide", True, 20, 30)
    run_checker("check_otap_idict.py", "/tmp/otap_idict_wide 20 600", "wide")
    print("OTAP-IDICT-003 ok")

    var tenc = OtapTracesEncoder()
    var res = resource()
    for b in range(10):
        var g = SpanGroup(res, Scope())
        for i in range(30):
            var sp = dict_span(b * 30 + i)
            sp.status = Status((b * 30 + i) % 3, "")
            g.spans.append(sp^)
        var groups = List[SpanGroup]()
        groups.append(g^)
        write_file(
            "/tmp/otap_idict_traces" + String(b) + ".pb", tenc.encode(groups).encode()
        )
    run_checker("check_otap_idict.py", "/tmp/otap_idict_traces 10 300", "traces")
    print("OTAP-IDICT-004 ok")

    var menc = OtapMetricsEncoder()
    for b in range(10):
        var ms = List[Metric]()
        for i in range(30):
            var n = b * 30 + i
            var g = Metric.gauge("m")
            var p = NumberDataPoint(n, UInt64(BASE + n))
            p.attributes.append(KeyValue("n", AnyValue(n % 5)))
            for k in range(2):
                p.exemplars.append(Exemplar(big(n + k), UInt64(BASE + n)))
            g.number_points.append(p^)
            ms.append(g^)
        write_file(
            "/tmp/otap_idict_metrics" + String(b) + ".pb",
            menc.encode(res, Scope(), ms).encode(),
        )
    run_checker("check_otap_idict.py", "/tmp/otap_idict_metrics 10 300", "metrics")
    print("OTAP-IDICT-005 ok")

    # OTAP-IDICT-006: delta dictionary bytes stay linear (wide logs stream).
    run_checker("check_otap_idict.py", "/tmp/otap_idict_wide 20 600", "delta")
    print("OTAP-IDICT-006 ok")
