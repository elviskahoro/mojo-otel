"""ARROW-020..028: dictionary-encoded Utf8/Binary, delta and replacement."""

from std.testing import TestSuite, assert_true

from mojo_otel.arrow import *
from mojo_otel.arrow.testing import write_file, run_checker, bytes_of


def _check(name: String, data: List[UInt8], scenario: String) raises:
    var path = "/tmp/arrow_" + name + ".arrows"
    write_file(path, data)
    run_checker("check_dictionary.py", path, scenario)


def _schema1(id: Int, is_string: Bool, bits: Int) -> Schema:
    var s = Schema()
    s.add_field(dict_field("c", id, is_string, bits))
    return s^


def _batch(mut db: DictBuilder) -> RecordBatchBuilder:
    var rb = RecordBatchBuilder()
    rb.add_column(db.finish())
    rb.add_dictionary(db.dictionary())
    return rb^


def test_arrow_020_utf8_uint8() raises:
    """ARROW-020: Dictionary<UInt8, Utf8> with repeats and a null."""
    var db = DictBuilder(0, True, 8)
    db.append_str("a")
    db.append_str("b")
    db.append_str("a")
    db.append_null()
    db.append_str("c")
    db.append_str("b")
    var w = StreamWriter()
    var out = w.write_schema(_schema1(0, True, 8))
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("020", out, "utf8_u8")


def test_arrow_021_binary_uint16() raises:
    """ARROW-021: Dictionary<UInt16, Binary> with non-UTF8 values."""
    var db = DictBuilder(1, False, 16)
    var odd = List[UInt8]()
    odd.append(0xFF)
    odd.append(0)
    odd.append(0xFE)
    db.append_bytes(bytes_of("zz"))
    db.append_bytes(odd)
    db.append_bytes(List[UInt8]())
    db.append_bytes(bytes_of("zz"))
    db.append_null()
    var w = StreamWriter()
    var out = w.write_schema(_schema1(1, False, 16))
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("021", out, "binary_u16")


def test_arrow_022_delta() raises:
    """ARROW-022: second batch extends the dictionary -> DictionaryBatch isDelta."""
    var db = DictBuilder(0, True, 8)
    db.append_str("x")
    db.append_str("y")
    db.append_str("x")
    var w = StreamWriter()
    var out = w.write_schema(_schema1(0, True, 8))
    out.extend(w.write_batch(_batch(db)))
    db.append_str("y")
    db.append_str("z")
    db.append_str("w")
    db.append_null()
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("022", out, "delta")


def test_arrow_023_deltas_disabled() raises:
    """ARROW-023: delta_dictionaries=False re-sends the full dictionary."""
    var db = DictBuilder(0, True, 8)
    db.append_str("x")
    db.append_str("y")
    var w = StreamWriter(False)
    var out = w.write_schema(_schema1(0, True, 8))
    out.extend(w.write_batch(_batch(db)))
    db.append_str("z")
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("023", out, "nodelta")


def test_arrow_024_replacement() raises:
    """ARROW-024: clear_dictionary() forces a full replacement even if larger."""
    var db = DictBuilder(0, True, 8)
    db.append_str("x")
    db.append_str("y")
    var w = StreamWriter()
    var out = w.write_schema(_schema1(0, True, 8))
    out.extend(w.write_batch(_batch(db)))
    db.clear_dictionary()
    db.append_str("s")
    db.append_str("q")
    db.append_str("r")
    # indices are relative to the new dictionary: s=0 q=1 r=2 -> reorder rows
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("024", out, "replace")


def test_arrow_025_unchanged_dictionary_not_resent() raises:
    """ARROW-025: an unchanged dictionary emits no second DictionaryBatch."""
    var db = DictBuilder(0, True, 8)
    db.append_str("a")
    db.append_str("b")
    var w = StreamWriter()
    var out = w.write_schema(_schema1(0, True, 8))
    out.extend(w.write_batch(_batch(db)))
    db.append_str("b")
    db.append_str("a")
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("025", out, "unchanged")


def test_arrow_026_multiple_and_nested_dictionaries() raises:
    """ARROW-026: two dict columns + a dict child inside a struct, distinct ids."""
    var inner = List[Field]()
    inner.append(dict_field("inner", 3, True, 8))
    var s = Schema()
    s.add_field(dict_field("c1", 1, True, 8))
    s.add_field(dict_field("c2", 2, False, 16))
    s.add_field(struct_field("st", inner^))
    var d1 = DictBuilder(1, True, 8)
    var d2 = DictBuilder(2, False, 16)
    var d3 = DictBuilder(3, True, 8)
    d1.append_str("a")
    d1.append_str("b")
    d1.append_str("a")
    d2.append_bytes(bytes_of("1"))
    d2.append_bytes(bytes_of("1"))
    d2.append_bytes(bytes_of("2"))
    d3.append_str("n1")
    d3.append_str("n2")
    d3.append_str("n1")
    var rb = RecordBatchBuilder()
    rb.add_column(d1.finish())
    rb.add_column(d2.finish())
    var kids = List[Column]()
    kids.append(d3.finish())
    rb.add_column(struct_column(3, kids^))
    rb.add_dictionary(d1.dictionary())
    rb.add_dictionary(d2.dictionary())
    rb.add_dictionary(d3.dictionary())
    var w = StreamWriter()
    var out = w.write_schema(s)
    out.extend(w.write_batch(rb))
    out.extend(w.finish())
    _check("026", out, "multi")


def test_arrow_027_uint16_many_values() raises:
    """ARROW-027: 300 distinct values need indices above 255 (UInt16)."""
    var db = DictBuilder(0, True, 16)
    for i in range(300):
        db.append_str("v" + String(i))
    db.append_str("v299")
    db.append_str("v0")
    var w = StreamWriter()
    var out = w.write_schema(_schema1(0, True, 16))
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("027", out, "many")


def test_arrow_028_uint8_limit() raises:
    """ARROW-028: 256 distinct values fit UInt8; the 257th raises."""
    var db = DictBuilder(0, True, 8)
    for i in range(256):
        db.append_str("k" + String(i))
    var w = StreamWriter()
    var out = w.write_schema(_schema1(0, True, 8))
    out.extend(w.write_batch(_batch(db)))
    out.extend(w.finish())
    _check("028", out, "full256")
    var raised = False
    try:
        db.append_str("one-too-many")
    except:
        raised = True
    assert_true(raised)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
