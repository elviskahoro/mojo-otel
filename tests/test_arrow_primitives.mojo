"""ARROW-001..007: primitive columns, nulls, timestamps, metadata."""

from std.testing import TestSuite
from std.memory import bitcast

from mojo_otel.arrow import *
from mojo_otel.arrow.testing import (
    write_file,
    run_checker,
    one_batch_stream,
    int_column,
)


def _ints(*v: Int) -> List[Int]:
    var out = List[Int]()
    for x in v:
        out.append(x)
    return out^


def _check(name: String, data: List[UInt8], scenario: String) raises:
    var path = "/tmp/arrow_" + name + ".arrows"
    write_file(path, data)
    run_checker("check_primitives.py", path, scenario)


def test_arrow_001_signed_unsigned_ints() raises:
    """ARROW-001: Int8/16/32/64 and UInt8/16/32/64 with nulls and extremes."""
    var names = List[String]()
    names.append("i8")
    names.append("i16")
    names.append("i32")
    names.append("i64")
    names.append("u8")
    names.append("u16")
    names.append("u32")
    names.append("u64")
    var s = Schema()
    var rb = RecordBatchBuilder()
    var nulls = _ints(3)
    var imin = -9223372036854775807 - 1
    var imax = 9223372036854775807
    var data = List[List[Int]]()
    data.append(_ints(-128, 127, 0, 0, 5))
    data.append(_ints(-32768, 32767, -1, 0, 300))
    data.append(_ints(-2147483648, 2147483647, -1, 0, 70000))
    data.append(_ints(imin, imax, -1, 0, 1 << 40))
    data.append(_ints(0, 255, 128, 0, 7))
    data.append(_ints(0, 65535, 32768, 0, 300))
    data.append(_ints(0, 4294967295, 2147483648, 0, 70000))
    data.append(_ints(0, imax, 1 << 62, 0, 1 << 40))
    var widths = _ints(1, 2, 4, 8, 1, 2, 4, 8)
    for i in range(8):
        s.add_field(int_field(names[i], widths[i] * 8, i < 4))
        var vals = data[i].copy()
        rb.add_column(int_column(widths[i], vals, nulls))
    _check("001", one_batch_stream(s, rb), "ints")


def test_arrow_002_nullable_flag() raises:
    """ARROW-002: non-nullable vs nullable fields keep their flag."""
    var s = Schema()
    s.add_field(int_field("x", 32, True, nullable=False))
    s.add_field(int_field("y", 32, True))
    var rb = RecordBatchBuilder()
    rb.add_column(int_column(4, _ints(1, 2, 3), List[Int]()))
    rb.add_column(int_column(4, _ints(4, 0, 6), _ints(1)))
    _check("002", one_batch_stream(s, rb), "nonnull")


def test_arrow_003_float64() raises:
    """ARROW-003: Float64 incl. -0.0, inf, tiny values and null."""
    var s = Schema()
    s.add_field(float64_field("f"))
    var b = ArrayBuilder.fixed(8)
    b.append_f64(1.5)
    b.append_f64(-0.0)
    b.append_f64(Float64.MAX * 10.0)
    b.append_null()
    b.append_f64(1e-300)
    b.append_f64(-2.25)
    var rb = RecordBatchBuilder()
    rb.add_column(b.finish())
    _check("003", one_batch_stream(s, rb), "float64")


def test_arrow_004_boolean() raises:
    """ARROW-004: Boolean bitmap across byte boundaries with nulls."""
    var s = Schema()
    s.add_field(bool_field("b"))
    var b = ArrayBuilder.boolean()
    for i in range(21):
        if i % 5 == 4:
            b.append_null()
        else:
            b.append_bool(i % 3 == 0)
    var rb = RecordBatchBuilder()
    rb.add_column(b.finish())
    _check("004", one_batch_stream(s, rb), "bool")


def test_arrow_005_timestamp_duration() raises:
    """ARROW-005: Timestamp(ns, UTC), Timestamp without tz/ms, Duration(ns)."""
    var s = Schema()
    s.add_field(timestamp_field("ts"))
    s.add_field(duration_field("dur"))
    s.add_field(timestamp_field("ts_notz", UNIT_NANO, ""))
    s.add_field(timestamp_field("ts_ms", UNIT_MILLI))
    var rb = RecordBatchBuilder()
    rb.add_column(int_column(8, _ints(1700000000123456789, 0, 0), _ints(1)))
    rb.add_column(int_column(8, _ints(5, 1 << 40, 0), _ints(2)))
    rb.add_column(int_column(8, _ints(1, 2, 3), List[Int]()))
    rb.add_column(int_column(8, _ints(1, 2, 3), List[Int]()))
    _check("005", one_batch_stream(s, rb), "time")


def test_arrow_006_large_validity() raises:
    """ARROW-006: 1000 rows with periodic nulls."""
    var s = Schema()
    s.add_field(int_field("v", 64, True))
    var b = ArrayBuilder.fixed(8)
    for i in range(1000):
        if i % 7 == 3:
            b.append_null()
        else:
            b.append_int(i * 3)
    var rb = RecordBatchBuilder()
    rb.add_column(b.finish())
    _check("006", one_batch_stream(s, rb), "many")


def test_arrow_007_field_and_schema_metadata() raises:
    """ARROW-007: field and schema key/value metadata (OTAP encoding)."""
    var s = Schema()
    var f = int_field("id", 16, False)
    f.add_metadata("encoding", "delta")
    f.add_metadata("k2", "v2")
    s.add_field(f^)
    s.add_field(int_field("plain", 8, False))
    s.add_metadata("schema_key", "schema_val")
    var rb = RecordBatchBuilder()
    rb.add_column(int_column(2, _ints(1, 2), List[Int]()))
    rb.add_column(int_column(1, _ints(1, 2), List[Int]()))
    _check("007", one_batch_stream(s, rb), "metadata")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
