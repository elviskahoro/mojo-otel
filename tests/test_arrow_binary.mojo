"""ARROW-010..014: Utf8, Binary, FixedSizeBinary(8/16), all-null, empty."""

from std.testing import TestSuite

from mojo_otel.arrow import *
from mojo_otel.arrow.testing import (
    write_file,
    run_checker,
    one_batch_stream,
    bytes_of,
)


def _check(name: String, data: List[UInt8], scenario: String) raises:
    var path = "/tmp/arrow_" + name + ".arrows"
    write_file(path, data)
    run_checker("check_binary.py", path, scenario)


def test_arrow_010_utf8() raises:
    """ARROW-010: Utf8 with empty string, null, multibyte text, long value."""
    var s = Schema()
    s.add_field(utf8_field("s"))
    var b = ArrayBuilder.varlen()
    b.append_str("hello")
    b.append_str("")
    b.append_null()
    b.append_str("héllo ✓ 日本")
    b.append_str("x" * 1000)
    var rb = RecordBatchBuilder()
    rb.add_column(b.finish())
    _check("010", one_batch_stream(s, rb), "utf8")


def test_arrow_011_binary() raises:
    """ARROW-011: Binary holding every byte value, empty, null."""
    var s = Schema()
    s.add_field(binary_field("b"))
    var b = ArrayBuilder.varlen()
    var all = List[UInt8]()
    for i in range(256):
        all.append(UInt8(i))
    b.append_bytes(all)
    b.append_bytes(List[UInt8]())
    b.append_null()
    var z = List[UInt8]()
    z.append(0)
    z.append(0)
    b.append_bytes(z)
    b.append_bytes(bytes_of("abc"))
    var rb = RecordBatchBuilder()
    rb.add_column(b.finish())
    _check("011", one_batch_stream(s, rb), "binary")


def test_arrow_012_fixed_size_binary() raises:
    """ARROW-012: FixedSizeBinary(8) and (16) (trace/span ids) with nulls."""
    var s = Schema()
    s.add_field(fixed_binary_field("f8", 8))
    s.add_field(fixed_binary_field("f16", 16))
    var a = ArrayBuilder.fixed(8)
    a.append_fixed(bytes_of("01234567"))
    a.append_null()
    var seq8 = List[UInt8]()
    for i in range(8):
        seq8.append(UInt8(i))
    a.append_fixed(seq8)
    var c = ArrayBuilder.fixed(16)
    var seq16 = List[UInt8]()
    var ff = List[UInt8]()
    for i in range(16):
        seq16.append(UInt8(i))
        ff.append(0xFF)
    c.append_fixed(seq16)
    c.append_fixed(ff)
    c.append_null()
    var rb = RecordBatchBuilder()
    rb.add_column(a.finish())
    rb.add_column(c.finish())
    _check("012", one_batch_stream(s, rb), "fixed")


def test_arrow_013_all_null() raises:
    """ARROW-013: all-null Utf8 and Int32 columns."""
    var s = Schema()
    s.add_field(utf8_field("s"))
    s.add_field(int_field("i", 32, True))
    var a = ArrayBuilder.varlen()
    var c = ArrayBuilder.fixed(4)
    for _ in range(3):
        a.append_null()
        c.append_null()
    var rb = RecordBatchBuilder()
    rb.add_column(a.finish())
    rb.add_column(c.finish())
    _check("013", one_batch_stream(s, rb), "allnull")


def test_arrow_014_zero_rows() raises:
    """ARROW-014: zero-row batch."""
    var s = Schema()
    s.add_field(utf8_field("s"))
    s.add_field(int_field("i", 32, True))
    var rb = RecordBatchBuilder()
    rb.add_column(ArrayBuilder.varlen().finish())
    rb.add_column(ArrayBuilder.fixed(4).finish())
    _check("014", one_batch_stream(s, rb), "empty")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
