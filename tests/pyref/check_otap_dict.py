"""usage: check_otap_dict.py 'PREFIX NBATCH N' KIND. OTAP-DICT-001/002/003: decodes
every IPC stream of a run of `N` records in NBATCH batches with pyarrow and
checks column encodings, schema resets and values.
KIND is logs, traces or metrics."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
from check_dict_lib import *

kind = sys.argv[2]
prefix, nb, n = sys.argv[1].split()[0], int(sys.argv[1].split()[1]), int(sys.argv[1].split()[2])
st = streams(load_bars(prefix, nb))
ATTR = {"logs": 31, "traces": 41, "metrics": 15}[kind]
MAIN = {"logs": 30, "traces": 40, "metrics": 10}[kind]

# Attribute table: key starts u8, overflows to u16 (>256 distinct) = schema reset.
at = st[ATTR]
assert len(at) >= 2, [s for s, _ in at]
widths = [col_widths(t, "key") for _, t in at]
assert widths[0] == "u8" and widths[-1] == "u16", widths
assert all(w in ("u8", "u16") for w in widths)
assert [col_widths(t, "str") for _, t in at] == ["u16"] * len(at)  # spec: Dict(u16) only
assert len({s for s, _ in at}) == len(at)  # every reset has a new schema_id
assert attr_rows([t for _, t in at]) == expected_attr_rows(n)
# dictionary encoded columns decode to the plain native type
for _, t in at:
    assert str(t.column("key").type) .startswith("dictionary<values=string")

main = st[MAIN]
if kind == "logs":
    for _, t in main:
        assert col_widths(t, "scope.name") == "u8" and col_widths(t, "scope.version") == "u8"
        assert col_widths(t, "severity_text") == "u8"
        assert col_widths(t, "body.str") == "u16"
        assert col_widths(t, "trace_id") == "u8" and col_widths(t, "span_id") == "u8"
    bodies, sev = [], []
    for _, t in main:
        bodies += [b["str"] for b in t.column("body").to_pylist()]
        sev += t.column("severity_text").to_pylist()
    assert bodies == [f"line {i}" for i in range(n)]
    assert sev == ["INFO" if i % 3 else "WARN" for i in range(n)]
elif kind == "traces":
    for _, t in main:
        assert col_widths(t, "name") == "u8"
        assert col_widths(t, "trace_id") == "u8", col_widths(t, "trace_id")
        assert col_widths(t, "parent_span_id") == "u8"
        assert col_widths(t, "scope.name") == "u8"
    names, tids, sids, pids = [], [], [], []
    for _, t in main:
        names += t.column("name").to_pylist()
        tids += t.column("trace_id").to_pylist()
        sids += t.column("span_id").to_pylist()
        pids += t.column("parent_span_id").to_pylist()
    mk = lambda ln, seed: bytes((seed * 16 + j) & 255 for j in range(ln))
    assert names == [f"op.{i % 7}" for i in range(n)]
    assert tids == [mk(16, i // 4) for i in range(n)]
    assert sids == [mk(8, i) for i in range(n)]
    assert pids == [mk(8, i - 1) if i % 2 else None for i in range(n)]
else:
    for _, t in main:
        for c in ("name", "description", "unit", "scope.name"):
            assert col_widths(t, c) == "u8", c
    names, descs = [], []
    for _, t in main:
        names += t.column("name").to_pylist()
        descs += t.column("description").to_pylist()
    assert names == [f"m.{i % 5}" for i in range(n)]
    assert descs == [f"d.{i % 2}" for i in range(n)]
print("check_otap_dict ok", kind, [(s, w) for (s, _), w in zip(at, widths)])
