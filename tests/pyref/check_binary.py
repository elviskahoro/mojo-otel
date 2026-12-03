import sys
import pyarrow as pa

path, case = sys.argv[1], sys.argv[2]
t = pa.ipc.open_stream(open(path, "rb")).read_all()
d = t.to_pydict()
S = t.schema

if case == "utf8":
    assert S.field("s").type == pa.string()
    assert d["s"] == ["hello", "", None, "héllo ✓ 日本", "x" * 1000], d["s"]
    assert t.column("s").null_count == 1
elif case == "binary":
    assert S.field("b").type == pa.binary()
    allb = bytes(range(256))
    assert d["b"] == [allb, b"", None, b"\x00\x00", b"abc"], d["b"]
elif case == "fixed":
    assert S.field("f8").type == pa.binary(8)
    assert S.field("f16").type == pa.binary(16)
    assert d["f8"] == [b"01234567", None, bytes(range(8))], d["f8"]
    assert d["f16"] == [bytes(range(16)), b"\xff" * 16, None], d["f16"]
elif case == "allnull":
    assert d["s"] == [None, None, None]
    assert t.column("s").null_count == 3
    assert d["i"] == [None, None, None]
elif case == "empty":
    assert t.num_rows == 0 and t.num_columns == 2
else:
    raise SystemExit("unknown case " + case)
print("ok", case)
