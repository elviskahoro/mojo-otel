import struct, sys
import pyarrow as pa

path, case = sys.argv[1], sys.argv[2]


def u32(b, o): return struct.unpack_from("<I", b, o)[0]
def i32(b, o): return struct.unpack_from("<i", b, o)[0]
def u16(b, o): return struct.unpack_from("<H", b, o)[0]


def field_pos(b, tbl, slot):
    vt = tbl - i32(b, tbl)
    if 4 + 2 * slot >= u16(b, vt):
        return None
    o = u16(b, vt + 4 + 2 * slot)
    return tbl + o if o else None


def is_delta(meta):
    b = bytes(meta)
    root = u32(b, 0)
    hp = field_pos(b, root, 2)
    dtbl = hp + u32(b, hp)
    p = field_pos(b, dtbl, 2)
    return bool(b[p]) if p is not None else False


def messages():
    f = open(path, "rb")
    out = []
    while True:
        try:
            m = pa.ipc.read_message(f)
        except EOFError:
            break
        out.append(("dict-delta" if is_delta(m.metadata) else "dict-full")
                   if m.type == "dictionary" else m.type)
    return out


def batches():
    r = pa.ipc.open_stream(open(path, "rb"))
    return r.schema, list(r)


def dec(arr):
    return [None if v is None else v for v in arr.to_pylist()]


def idx(arr):
    return arr.indices.to_pylist()


schema, bs = batches()
msgs = messages()

if case == "utf8_u8":
    t = schema.field("c").type
    assert t == pa.dictionary(pa.uint8(), pa.string()), t
    a = bs[0].column(0)
    assert a.dictionary.to_pylist() == ["a", "b", "c"]
    assert idx(a) == [0, 1, 0, None, 2, 1], idx(a)
    assert a.to_pylist() == ["a", "b", "a", None, "c", "b"]
    assert msgs == ["schema", "dict-full", "record batch"], msgs
elif case == "binary_u16":
    t = schema.field("c").type
    assert t == pa.dictionary(pa.uint16(), pa.binary()), t
    a = bs[0].column(0)
    assert a.dictionary.to_pylist() == [b"zz", b"\xff\x00\xfe", b""], a.dictionary.to_pylist()
    assert a.to_pylist() == [b"zz", b"\xff\x00\xfe", b"", b"zz", None]
elif case == "delta":
    assert len(bs) == 2
    a, b = bs[0].column(0), bs[1].column(0)
    assert a.dictionary.to_pylist() == ["x", "y"]
    assert a.to_pylist() == ["x", "y", "x"]
    assert b.dictionary.to_pylist() == ["x", "y", "z", "w"], b.dictionary.to_pylist()
    assert b.to_pylist() == ["y", "z", "w", None]
    assert msgs == ["schema", "dict-full", "record batch", "dict-delta", "record batch"], msgs
elif case == "nodelta":
    assert len(bs) == 2
    assert bs[1].column(0).dictionary.to_pylist() == ["x", "y", "z"]
    assert msgs == ["schema", "dict-full", "record batch", "dict-full", "record batch"], msgs
elif case == "replace":
    assert len(bs) == 2
    assert bs[0].column(0).to_pylist() == ["x", "y"]
    a = bs[1].column(0)
    assert a.dictionary.to_pylist() == ["s", "q", "r"], a.dictionary.to_pylist()
    assert a.to_pylist() == ["s", "q", "r"]
    assert msgs == ["schema", "dict-full", "record batch", "dict-full", "record batch"], msgs
elif case == "unchanged":
    assert len(bs) == 2
    assert msgs == ["schema", "dict-full", "record batch", "record batch"], msgs
    assert bs[1].column(0).to_pylist() == ["b", "a"]
elif case == "multi":
    b = bs[0]
    assert schema.field("c1").type == pa.dictionary(pa.uint8(), pa.string())
    assert schema.field("c2").type == pa.dictionary(pa.uint16(), pa.binary())
    assert schema.field("st").type.field("inner").type == pa.dictionary(pa.uint8(), pa.string())
    assert b.column(0).to_pylist() == ["a", "b", "a"]
    assert b.column(1).to_pylist() == [b"1", b"1", b"2"]
    assert b.column(2).to_pylist() == [{"inner": "n1"}, {"inner": "n2"}, {"inner": "n1"}]
    assert msgs.count("dict-full") == 3, msgs
elif case == "many":
    a = bs[0].column(0)
    assert len(a.dictionary) == 300
    assert idx(a) == list(range(300)) + [299, 0]
    assert a.to_pylist()[299] == "v299"
    assert schema.field("c").type.index_type == pa.uint16()
elif case == "full256":
    a = bs[0].column(0)
    assert len(a.dictionary) == 256 and idx(a)[255] == 255
else:
    raise SystemExit("unknown case " + case)
print("ok", case)
