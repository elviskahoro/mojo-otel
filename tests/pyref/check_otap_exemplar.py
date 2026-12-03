"""usage: check_otap_exemplar.py BAR SCENARIO. OTAP-EXEMPLAR-001/002 (see
tests/test_otap_exemplar.mojo)."""
import os, sys
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords

NUM_E, NUM_EA = 19, 22
m = BatchArrowRecords()
m.ParseFromString(open(sys.argv[1], "rb").read())
EOS = b"\xff\xff\xff\xff\x00\x00\x00\x00"
tabs = {pl.type: pa.ipc.open_stream(pl.record + EOS).read_all() for pl in m.arrow_payloads}
ex = tabs[NUM_E]
enc = ex.column("parent_id").to_pylist()
iv = ex.column("int_value").to_pylist()
dv = ex.column("double_value").to_pylist()
kind = [0 if (a is None and b is None) else (1 if a is not None else 2) for a, b in zip(iv, dv)]
val = [a if a is not None else b for a, b in zip(iv, dv)]
assert list(zip(kind, val)) == sorted(zip(kind, val), key=lambda x: (x[0], x[1] or 0)), "sorted by value"
assert ex.column("id").to_pylist() == [0] + [1] * (ex.num_rows - 1)  # delta ids


def decode_parents(rows):
    out, parent, ptype, pval = [], 0, 0, None
    for v, a, b in rows:
        if a is not None:
            parent, ptype, pval = (parent + v, 1, a) if (ptype == 1 and pval == a) else (v, 1, a)
        elif b is not None:
            parent, ptype, pval = (parent + v, 2, b) if (ptype == 2 and pval == b) else (v, 2, b)
        else:
            parent += v
        out.append(parent)
    return out


dps = decode_parents(zip(enc, iv, dv))
if sys.argv[2] == "sorted":
    assert enc == [0, 1, 3, 0, 2, 3, 0, 1, 1, 1, 2, 0, 1, 4], enc
    assert dps == [0, 1, 4, 0, 2, 5, 0, 1, 2, 3, 2, 0, 1, 5], dps
    ea = tabs[NUM_EA].to_pylist()
    attr_of, parent, prev = {}, 0, None
    for r in ea:
        ident = (r["type"], r["key"], r["str"])
        parent = parent + r["parent_id"] if ident == prev else r["parent_id"]
        prev = ident
        attr_of.setdefault(parent, []).append(r["str"])
    ids, acc = [], 0
    for d in ex.column("id").to_pylist():
        acc += d
        ids.append(acc)
    got = sorted(attr_of[i][0] for i in ids if i in attr_of)
    want = sorted(["0/0", "0/1", "0/2", "0/3", "1/0", "1/1", "1/2", "2/0", "2/1", "2/2", "3/0", "4/0", "5/0", "5/1"])
    assert got == want, got
    for dp, i in zip(dps, ids):
        if i in attr_of:
            assert attr_of[i][0].startswith(f"{dp}/"), (dp, attr_of[i])
    assert sorted(dps) == sorted([0] * 4 + [1] * 3 + [2] * 3 + [3] + [4] + [5] * 2)
else:
    assert sum(enc) <= 3 * 39, sum(enc)
    assert sorted(dps) == sorted([d for d in range(40) for _ in range(3)])
    assert [v for _, v in zip(kind, val)] == sorted(val)
print("check_otap_exemplar ok", sys.argv[2])
