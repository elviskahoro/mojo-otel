"""ARROW-040..043: stream framing, multiple batches, schema reset, errors."""

from std.testing import TestSuite, assert_true

from mojo_otel.arrow import *
from mojo_otel.arrow.testing import write_file, run_checker, int_column


def _check(name: String, data: List[UInt8], scenario: String) raises:
    var path = "/tmp/arrow_" + name + ".arrows"
    write_file(path, data)
    run_checker("check_stream.py", path, scenario)


def _ns_schema() -> Schema:
    var s = Schema()
    s.add_field(int_field("n", 64, True))
    s.add_field(utf8_field("s"))
    return s^


def _batch(rows: Int) -> RecordBatchBuilder:
    var n = ArrayBuilder.fixed(8)
    var s = ArrayBuilder.varlen()
    for i in range(rows):
        n.append_int(i)
        s.append_str("r" + String(i))
    var rb = RecordBatchBuilder()
    rb.add_column(n.finish())
    rb.add_column(s.finish())
    return rb^


def test_arrow_040_multiple_batches_and_alignment() raises:
    """ARROW-040: many batches per stream (incl. empty), 8-byte aligned frames, EOS."""
    var w = StreamWriter()
    var out = w.write_schema(_ns_schema())
    # batch 0: n=[1,null,3] s=[a,b,null]
    var n0 = ArrayBuilder.fixed(8)
    n0.append_int(1)
    n0.append_null()
    n0.append_int(3)
    var s0 = ArrayBuilder.varlen()
    s0.append_str("a")
    s0.append_str("b")
    s0.append_null()
    var b0 = RecordBatchBuilder()
    b0.add_column(n0.finish())
    b0.add_column(s0.finish())
    out.extend(w.write_batch(b0))
    out.extend(w.write_batch(_batch(0)))
    var n2 = ArrayBuilder.fixed(8)
    n2.append_int(9)
    var s2 = ArrayBuilder.varlen()
    s2.append_null()
    var b2 = RecordBatchBuilder()
    b2.add_column(n2.finish())
    b2.add_column(s2.finish())
    out.extend(w.write_batch(b2))
    out.extend(w.write_batch(_batch(5)))
    out.extend(w.finish())
    _check("040", out, "multi")


def test_arrow_041_schema_reset_new_stream() raises:
    """ARROW-041: one writer, three streams; dictionary state reset per stream."""
    var w = StreamWriter()
    _ = w.write_schema(_ns_schema())  # a schema reset without EOS is allowed
    var first = Schema()
    first.add_field(int_field("x", 64, True))
    var out = w.write_schema(first)
    var xs = ArrayBuilder.fixed(8)
    xs.append_int(1)
    xs.append_int(2)
    var rb = RecordBatchBuilder()
    rb.add_column(xs.finish())
    out.extend(w.write_batch(rb))
    out.extend(w.finish())

    var ds = Schema()
    ds.add_field(dict_field("c", 0, True, 8))
    var db = DictBuilder(0, True, 8)
    db.append_str("p")
    db.append_str("q")
    out.extend(w.write_schema(ds))
    var rb1 = RecordBatchBuilder()
    rb1.add_column(db.finish())
    rb1.add_dictionary(db.dictionary())
    out.extend(w.write_batch(rb1))
    out.extend(w.finish())

    db.append_str("p")
    db.append_str("q")
    db.append_str("q")
    out.extend(w.write_schema(ds))
    var rb2 = RecordBatchBuilder()
    rb2.add_column(db.finish())
    rb2.add_dictionary(db.dictionary())
    out.extend(w.write_batch(rb2))
    out.extend(w.finish())
    _check("041", out, "reset")


def test_arrow_042_batch_validation_errors() raises:
    """ARROW-042: wrong column count / ragged column lengths are rejected."""
    var w = StreamWriter()
    _ = w.write_schema(_ns_schema())
    var rb = RecordBatchBuilder()
    rb.add_column(int_column(8, List[Int](), List[Int]()))
    var raised = False
    try:
        _ = w.write_batch(rb)
    except:
        raised = True
    assert_true(raised)
    var n = ArrayBuilder.fixed(8)
    n.append_int(1)
    var s = ArrayBuilder.varlen()
    var rb2 = RecordBatchBuilder()
    rb2.add_column(n.finish())
    rb2.add_column(s.finish())
    raised = False
    try:
        _ = w.write_batch(rb2)
    except:
        raised = True
    assert_true(raised)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
