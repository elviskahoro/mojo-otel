import math, sys
import pyarrow as pa

path, case = sys.argv[1], sys.argv[2]
t = pa.ipc.open_stream(open(path, "rb")).read_all()
d = t.to_pydict() if case != 'time' else None
S = t.schema

if case == "ints":
    exp = {
        "i8": (pa.int8(), [-128, 127, 0, None, 5]),
        "i16": (pa.int16(), [-32768, 32767, -1, None, 300]),
        "i32": (pa.int32(), [-2147483648, 2147483647, -1, None, 70000]),
        "i64": (pa.int64(), [-9223372036854775808, 9223372036854775807, -1, None, 1 << 40]),
        "u8": (pa.uint8(), [0, 255, 128, None, 7]),
        "u16": (pa.uint16(), [0, 65535, 32768, None, 300]),
        "u32": (pa.uint32(), [0, 4294967295, 2147483648, None, 70000]),
        "u64": (pa.uint64(), [0, 9223372036854775807, 1 << 62, None, 1 << 40]),
    }
    assert t.num_rows == 5 and t.num_columns == len(exp), (t.num_rows, t.num_columns)
    for k, (ty, vals) in exp.items():
        assert S.field(k).type == ty, (k, S.field(k).type)
        assert d[k] == vals, (k, d[k])
        assert S.field(k).nullable
elif case == "nonnull":
    assert S.field("x").nullable is False
    assert S.field("y").nullable is True
    assert d["x"] == [1, 2, 3] and d["y"] == [4, None, 6]
    assert t.column("x").null_count == 0 and t.column("y").null_count == 1
elif case == "float64":
    v = d["f"]
    assert S.field("f").type == pa.float64()
    assert v[0] == 1.5 and v[1] == -0.0 and math.copysign(1, v[1]) == -1
    assert v[2] == math.inf and v[3] is None and v[4] == 1e-300 and v[5] == -2.25
    assert t.column("f").null_count == 1
elif case == "bool":
    exp = [(i % 3 == 0) if i % 5 != 4 else None for i in range(21)]
    assert S.field("b").type == pa.bool_()
    assert d["b"] == exp, d["b"]
elif case == "time":
    assert S.field("ts").type == pa.timestamp("ns", tz="UTC"), S.field("ts").type
    assert S.field("dur").type == pa.duration("ns")
    assert S.field("ts_notz").type == pa.timestamp("ns")
    assert S.field("ts_ms").type == pa.timestamp("ms", tz="UTC")
    ts = t.column("ts").cast(pa.int64()).to_pylist()
    assert ts == [1700000000123456789, None, 0], ts
    du = t.column("dur").cast(pa.int64()).to_pylist()
    assert du == [5, 1 << 40, None], du
elif case == "many":
    n = 1000
    vs = d["v"]
    assert len(vs) == n
    for i in range(n):
        assert vs[i] == (None if i % 7 == 3 else i * 3), (i, vs[i])
elif case == "metadata":
    f = S.field("id")
    assert f.metadata == {b"encoding": b"delta", b"k2": b"v2"}, f.metadata
    assert S.field("plain").metadata is None
    assert S.metadata == {b"schema_key": b"schema_val"}, S.metadata
    assert d["id"] == [1, 2]
else:
    raise SystemExit("unknown case " + case)
print("ok", case)
