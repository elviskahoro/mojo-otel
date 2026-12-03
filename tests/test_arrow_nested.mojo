"""ARROW-030..033: Struct, List, Dense Union (OTAP AnyValue style)."""

from std.testing import TestSuite

from mojo_otel.arrow import *
from mojo_otel.arrow.testing import write_file, run_checker, one_batch_stream


def _check(name: String, data: List[UInt8], scenario: String) raises:
    var path = "/tmp/arrow_" + name + ".arrows"
    write_file(path, data)
    run_checker("check_nested.py", path, scenario)


def _valid(*v: Int) -> List[Bool]:
    var out = List[Bool]()
    for x in v:
        out.append(x != 0)
    return out^


def _offs(*v: Int) -> List[Int]:
    var out = List[Int]()
    for x in v:
        out.append(x)
    return out^


def test_arrow_030_struct() raises:
    """ARROW-030: Struct<a:Int32,b:Utf8> with null struct row and null children."""
    var kids = List[Field]()
    kids.append(int_field("a", 32, True))
    kids.append(utf8_field("b"))
    var s = Schema()
    s.add_field(struct_field("st", kids^))
    var a = ArrayBuilder.fixed(4)
    var b = ArrayBuilder.varlen()
    a.append_int(1)
    b.append_str("x")
    a.append_null()  # row 1 is a null struct; child slots hold anything
    b.append_null()
    a.append_null()
    b.append_str("z")
    a.append_int(4)
    b.append_null()
    var cols = List[Column]()
    cols.append(a.finish())
    cols.append(b.finish())
    var rb = RecordBatchBuilder()
    rb.add_column(struct_column(4, cols^, _valid(1, 0, 1, 1)))
    _check("030", one_batch_stream(s, rb), "struct")


def test_arrow_031_list() raises:
    """ARROW-031: List<Int32>, List<Utf8>, List<Struct> with empty and null lists."""
    var s = Schema()
    s.add_field(list_field("li", int_field("item", 32, True)))
    s.add_field(list_field("ls", utf8_field("item")))
    var sk = List[Field]()
    sk.append(utf8_field("k"))
    sk.append(int_field("v", 64, True))
    s.add_field(list_field("lst", struct_field("item", sk^)))

    var ints = ArrayBuilder.fixed(4)
    ints.append_int(1)
    ints.append_int(2)
    ints.append_int(3)
    ints.append_null()
    var li = list_column(_offs(0, 2, 2, 2, 4), ints.finish(), _valid(1, 1, 0, 1))

    var strs = ArrayBuilder.varlen()
    strs.append_str("a")
    strs.append_str("b")
    strs.append_str("c")
    strs.append_str("")
    var ls = list_column(_offs(0, 1, 1, 4, 4), strs.finish(), _valid(1, 0, 1, 1))

    var k = ArrayBuilder.varlen()
    var v = ArrayBuilder.fixed(8)
    k.append_str("p")
    v.append_int(1)
    k.append_str("q")
    v.append_int(2)
    k.append_str("r")
    v.append_null()
    var kids = List[Column]()
    kids.append(k.finish())
    kids.append(v.finish())
    var lst = list_column(
        _offs(0, 2, 2, 3, 3), struct_column(3, kids^), _valid(1, 1, 1, 0)
    )

    var rb = RecordBatchBuilder()
    rb.add_column(li^)
    rb.add_column(ls^)
    rb.add_column(lst^)
    _check("031", one_batch_stream(s, rb), "list")


def _any_value_union(name: String) -> Field:
    var ch = List[Field]()
    ch.append(utf8_field("str"))
    ch.append(int_field("int", 64, True))
    ch.append(float64_field("double"))
    ch.append(bool_field("bool"))
    ch.append(binary_field("bytes"))
    var ids = List[Int]()
    for i in range(5):
        ids.append(i)
    return dense_union_field(name, ch^, ids^)


def test_arrow_032_dense_union() raises:
    """ARROW-032: Dense union of str/int/double/bool/bytes, custom ids, nested."""
    var s = Schema()
    s.add_field(_any_value_union("v"))

    var str_c = ArrayBuilder.varlen()
    str_c.append_str("s0")
    str_c.append_str("s1")
    var int_c = ArrayBuilder.fixed(8)
    int_c.append_int(42)
    int_c.append_int(-7)
    var dbl_c = ArrayBuilder.fixed(8)
    dbl_c.append_f64(2.5)
    var bool_c = ArrayBuilder.boolean()
    bool_c.append_bool(True)
    var by_c = ArrayBuilder.varlen()
    var two = List[UInt8]()
    two.append(1)
    two.append(2)
    by_c.append_bytes(two)
    var children = List[Column]()
    children.append(str_c.finish())
    children.append(int_c.finish())
    children.append(dbl_c.finish())
    children.append(bool_c.finish())
    children.append(by_c.finish())
    var v = dense_union_column(
        _offs(0, 1, 2, 3, 0, 4, 1),
        _offs(0, 0, 0, 0, 1, 0, 1),
        children^,
    )

    var rb = RecordBatchBuilder()
    rb.add_column(v^)
    _check("032", one_batch_stream(s, rb), "union")


def test_arrow_033_union_custom_ids_and_nested() raises:
    """ARROW-033: dense union with type ids {3,7}, alone and inside a struct."""
    var ch2 = List[Field]()
    ch2.append(int_field("n", 32, True))
    ch2.append(utf8_field("s"))
    var ids2 = List[Int]()
    ids2.append(3)
    ids2.append(7)
    var ch3 = List[Field]()
    ch3.append(dense_union_field("u", ch2.copy(), ids2.copy()))
    var s = Schema()
    s.add_field(dense_union_field("v2", ch2^, ids2^))
    s.add_field(struct_field("outer", ch3^))

    def mk_u2() raises -> Column:
        var n = ArrayBuilder.fixed(4)
        n.append_int(5)
        n.append_int(6)
        var q = ArrayBuilder.varlen()
        q.append_str("q")
        var ch = List[Column]()
        ch.append(n.finish())
        ch.append(q.finish())
        return dense_union_column(_offs(3, 7, 3), _offs(0, 0, 1), ch^)

    var rb = RecordBatchBuilder()
    rb.add_column(mk_u2())
    # struct wrapping a union of {n:int32, s:utf8}
    var n3 = ArrayBuilder.fixed(4)
    n3.append_int(1)
    n3.append_int(3)
    var s3 = ArrayBuilder.varlen()
    s3.append_str("two")
    var ch3c = List[Column]()
    ch3c.append(n3.finish())
    ch3c.append(s3.finish())
    var u3 = dense_union_column(_offs(3, 7, 3), _offs(0, 0, 1), ch3c^)
    var outer_kids = List[Column]()
    outer_kids.append(u3^)
    rb.add_column(struct_column(3, outer_kids^))
    _check("033", one_batch_stream(s, rb), "union2")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
