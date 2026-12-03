import sys
import pyarrow as pa

path, case = sys.argv[1], sys.argv[2]
r = pa.ipc.open_stream(open(path, "rb"))
S = r.schema
t = r.read_all()

if case == "struct":
    ty = S.field("st").type
    assert pa.types.is_struct(ty)
    assert [f.name for f in ty] == ["a", "b"]
    assert ty.field("a").type == pa.int32() and ty.field("b").type == pa.string()
    assert t.column("st").to_pylist() == [
        {"a": 1, "b": "x"}, None, {"a": None, "b": "z"}, {"a": 4, "b": None}
    ], t.column("st").to_pylist()
    assert t.column("st").null_count == 1
elif case == "list":
    assert S.field("li").type == pa.list_(pa.field("item", pa.int32()))
    assert S.field("ls").type == pa.list_(pa.field("item", pa.string()))
    assert t.column("li").to_pylist() == [[1, 2], [], None, [3, None]], t.column("li").to_pylist()
    assert t.column("ls").to_pylist() == [["a"], None, ["b", "c", ""], []]
    lt = S.field("lst").type
    assert pa.types.is_list(lt) and pa.types.is_struct(lt.value_type)
    assert t.column("lst").to_pylist() == [
        [{"k": "p", "v": 1}, {"k": "q", "v": 2}], [], [{"k": "r", "v": None}], None
    ], t.column("lst").to_pylist()
elif case == "union":
    ty = S.field("v").type
    assert pa.types.is_union(ty) and ty.mode == "dense", ty
    assert [ty.field(i).name for i in range(ty.num_fields)] == ["str", "int", "double", "bool", "bytes"]
    assert list(ty.type_codes) == [0, 1, 2, 3, 4], ty.type_codes
    arr = t.column("v").combine_chunks()
    assert arr.type_codes.to_pylist() == [0, 1, 2, 3, 0, 4, 1], arr.type_codes
    assert arr.offsets.to_pylist() == [0, 0, 0, 0, 1, 0, 1], arr.offsets
    assert arr.to_pylist() == ["s0", 42, 2.5, True, "s1", b"\x01\x02", -7], arr.to_pylist()
elif case == "union2":
    ty2 = S.field("v2").type
    assert list(ty2.type_codes) == [3, 7], ty2.type_codes
    a2 = t.column("v2").combine_chunks()
    assert a2.to_pylist() == [5, "q", 6], a2.to_pylist()
    # union inside a struct, also keeps working
    assert t.column("outer").to_pylist() == [{"u": 1}, {"u": "two"}, {"u": 3}], t.column("outer").to_pylist()
else:
    raise SystemExit("unknown case " + case)
print("ok", case)
