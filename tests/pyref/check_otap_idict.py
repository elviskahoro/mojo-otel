"""usage: check_otap_idict.py ARG SCENARIO. OTAP-IDICT-001..006: integer
dictionary columns decoded with pyarrow. Scenarios: arrow32, arrow64 (Arrow
level, ARG = .arrows file); logs, wide, traces, metrics, delta (ARG =
'PREFIX NBATCH N', OTAP BatchArrowRecords files)."""
import io, os, struct, sys
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from check_dict_lib import load_bars, streams

I64_MIN, I64_MAX = -(1 << 63), (1 << 63) - 1
BIG = [I64_MIN, I64_MAX, -1, 0, 42]
SEV = [1, 5, 9, 13, 17, 21, 24]
LOGS, LOG_ATTRS, SPANS, SPAN_ATTRS, NUM_ATTRS, EXEMPLARS = 30, 31, 40, 41, 15, 19


def dtype(vt, bits):
    return pa.dictionary({8: pa.uint8(), 16: pa.uint16()}[bits], vt)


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
    hp = field_pos(b, u32(b, 0), 2)
    dtbl = hp + u32(b, hp)
    p = field_pos(b, dtbl, 2)
    return bool(b[p]) if p is not None else False


def messages(data):
    f = pa.BufferReader(data)
    out = []
    while True:
        try:
            m = pa.ipc.read_message(f)
        except EOFError:
            break
        if m.type == "dictionary":
            out.append(("dict-delta" if is_delta(m.metadata) else "dict-full", m.body.size))
        else:
            out.append((m.type, 0))
    return out


def sub(t, path):
    """field type of a dotted path"""
    f = t.schema.field(path.split(".")[0])
    for p in path.split(".")[1:]:
        f = f.type.field(p)
    return f.type


def arrow_case(path, case):
    data = open(path, "rb").read()
    r = pa.ipc.open_stream(data)
    bs = list(r)
    kinds = [k for k, _ in messages(data)]
    if case == "arrow32":
        assert r.schema.field("c").type == dtype(pa.int32(), 8), r.schema
        a = [b.column(0) for b in bs]
        assert a[0].dictionary.to_pylist() == [-5, 7, 100000]
        assert a[0].to_pylist() == [-5, 7, -5, 100000]
        assert a[1].dictionary.to_pylist() == [-5, 7, 100000, -2147483648]
        assert a[1].to_pylist() == [7, -2147483648, None]
        assert a[2].to_pylist() == [-2147483648]
        assert a[3].dictionary.to_pylist() == [9] and a[3].to_pylist() == [9]
        assert kinds == ["schema", "dict-full", "record batch", "dict-delta", "record batch",
                         "record batch", "dict-full", "record batch"], kinds
    else:
        assert r.schema.field("c").type == dtype(pa.int64(), 16), r.schema
        assert bs[0].column(0).to_pylist() == [I64_MAX, I64_MIN]
        assert bs[1].column(0).dictionary.to_pylist() == [I64_MIN, I64_MAX, -1]
        assert bs[1].column(0).to_pylist() == [-1, I64_MIN]
        assert kinds == ["schema", "dict-full", "record batch", "dict-delta", "record batch"], kinds
    print("check_otap_idict ok", case)


def concat(tables, col):
    out = []
    for t in tables:
        out += t.column(col).to_pylist()
    return out


def attr_rows(tables):
    out = []
    for t in tables:
        assert sub(t, "int") == dtype(pa.int64(), 16), sub(t, "int")
        for r in t.to_pylist():
            if r["type"] == 2:
                out.append((r["key"], r["int"]))
    return sorted(out)


def decode_exemplar_dps(rb):
    """Go ExemplarParentIdDecoder (all rows carry an int value here)."""
    out, parent, prev = {}, 0, None
    for r in rb.select(["parent_id", "int_value"]).to_pylist():
        v = r["parent_id"]
        if prev is not None and prev == r["int_value"]:
            parent += v
        else:
            parent = v
        prev = r["int_value"]
        out.setdefault(parent, []).append(r["int_value"])
    return out


def main_case(prefix, nb, n, case):
    st = streams(load_bars(prefix, nb))
    if case in ("logs", "wide"):
        tabs = [t for _, t in st[LOGS]]
        ids = [s for s, _ in st[LOGS]]
        assert len(set(ids)) == len(ids)
        if case == "logs":
            assert len(tabs) == 1, ids
            assert sub(tabs[0], "severity_number") == dtype(pa.int32(), 8)
            assert concat(tabs, "severity_number") == [SEV[i % 7] for i in range(n)]
            bodies = concat(tabs, "body")
            for i, b in enumerate(bodies):
                if i % 3 == 1:
                    assert (b["type"], b["str"]) == (1, f"line {i}"), b
                else:
                    assert (b["type"], b["int"]) == (2, BIG[i % 5]), (i, b)
        else:
            assert len(tabs) == 2, ids
            assert [sub(t, "severity_number") for t in tabs] == [dtype(pa.int32(), 8), dtype(pa.int32(), 16)]
            assert concat(tabs, "severity_number") == [i * 7 for i in range(n)]
            assert [b["int"] for b in concat(tabs, "body")] == [i * 1000003 - 300000000 for i in range(n)]
        for t in tabs:
            assert sub(t, "body.int") == dtype(pa.int64(), 16), sub(t, "body.int")
        want = sorted([("n", i % 4 * 1000000) for i in range(n)] + [("w", BIG[(i + 2) % 5]) for i in range(n)])
        assert attr_rows([t for _, t in st[LOG_ATTRS]]) == want
    elif case == "traces":
        tabs = [t for _, t in st[SPANS]]
        assert len(tabs) == 1
        assert sub(tabs[0], "status.code") == dtype(pa.int32(), 8), sub(tabs[0], "status.code")
        assert [s["code"] for s in concat(tabs, "status")] == [i % 3 for i in range(n)]
        rows = attr_rows([t for _, t in st[SPAN_ATTRS]])
        assert rows == sorted(("dyn." + str(i), i) for i in range(n))
    elif case == "metrics":
        et = [t for _, t in st[EXEMPLARS]]
        assert len(et) == 1
        assert sub(et[0], "int_value") == dtype(pa.int64(), 8), sub(et[0], "int_value")
        per = 30
        for b, rb in enumerate(et[0].to_batches()):
            vals = rb.column("int_value").to_pylist()
            assert vals == sorted(vals), "exemplar rows sorted by value"
            got = decode_exemplar_dps(rb)
            for j in range(per):
                nn = b * per + j
                assert sorted(got[j]) == sorted([BIG[nn % 5], BIG[(nn + 1) % 5]]), (b, j, got.get(j))
        want = sorted(("n", i % 5) for i in range(n))
        assert attr_rows([t for _, t in st[NUM_ATTRS]]) == want
    else:  # delta
        raws = []
        for b in load_bars(prefix, nb):
            for pl in b.arrow_payloads:
                if pl.type == LOGS:
                    if raws and raws[-1][0] == pl.schema_id:
                        raws[-1][1].append(pl.record)
                    else:
                        raws.append((pl.schema_id, [pl.record]))
        for (sid, recs), (_, t) in zip(raws, st[LOGS]):
            msgs = messages(b"".join(recs) + b"\xff\xff\xff\xff\x00\x00\x00\x00")
            seen_rb, total, nd = False, 0, 0
            for kind, size in msgs:
                if kind == "record batch":
                    seen_rb = True
                if kind.startswith("dict"):
                    nd += 1
                    total += size
                    assert kind == "dict-full" or seen_rb
                    if seen_rb:
                        assert kind == "dict-delta", "full dictionary re-sent mid-stream"
            final = 0
            for col in t.flatten().columns:
                if pa.types.is_dictionary(col.type):
                    final += col.chunk(col.num_chunks - 1).dictionary.nbytes
            assert total <= 2 * final + 128 * nd, (sid, total, final, nd)
    print("check_otap_idict ok", case)


arg, case = sys.argv[1], sys.argv[2]
if case.startswith("arrow"):
    arrow_case(arg, case)
else:
    p, nb, n = arg.split()
    main_case(p, int(nb), int(n), case)
