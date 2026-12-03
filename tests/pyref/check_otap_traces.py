"""usage: check_otap_traces.py BAR0 BAR1. Decodes both BatchArrowRecords,
joins each payload type's records into one IPC stream, undoes delta and
quasi-delta encoding (spec 6.4) and compares every span with the fixture."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords
import check_otap_traces_lib as L

bars = []
for p in sys.argv[1:3]:
    m = BatchArrowRecords(); m.ParseFromString(open(p, "rb").read()); bars.append(m)
assert [b.batch_id for b in bars] == [0, 1]

streams = {}
for b in bars:
    got = [pl.type for pl in b.arrow_payloads]
    assert sorted(got) == [1, 40, 41, 42, 43, 44, 45], got
    for pl in b.arrow_payloads:
        streams.setdefault(pl.type, []).append(pl)
ids = {t: {p.schema_id for p in pls} for t, pls in streams.items()}
all_ids = [next(iter(v)) for v in ids.values()]
assert all(len(v) == 1 for v in ids.values()) and len(set(all_ids)) == 7, ids

def read(t):
    pls = streams[t]; assert len(pls) == 2
    data = b"".join(p.record for p in pls) + b"\xff\xff\xff\xff\x00\x00\x00\x00"
    tb = pa.ipc.open_stream(data).read_all()
    assert not tb.schema.metadata or b"encoding" not in str(tb.schema.metadata).encode()
    for f in tb.schema:
        assert not f.metadata, (t, f.name, f.metadata)
    return tb

KIND = {1: "str", 2: "int", 3: "double", 4: "bool"}

def cumsum(xs):
    out, a = [], 0
    for x in xs:
        a += x; out.append(a)
    return out

def decode_attrs(rb):
    """Quasi-delta over (type, key, value): {parent: {key: value}}."""
    out, prev, parent = {}, None, 0
    for r in rb.to_pylist():
        val = r[KIND[r["type"]]]
        ident = (r["type"], r["key"], val)
        parent = parent + r["parent_id"] if ident == prev else r["parent_id"]
        prev = ident
        out.setdefault(parent, {})[r["key"]] = val
    return out

def decode_parent(rows, eqcol):
    out, prev, parent = [], None, 0
    for r in rows:
        parent = parent + r["parent_id"] if r[eqcol] == prev else r["parent_id"]
        prev = r[eqcol]; out.append(parent)
    return out

def batches(t):
    tb = read(t); bs = tb.to_batches(); assert len(bs) == 2, (t, len(bs))
    out = []
    for rb in bs:  # ns timestamps/durations -> int64 (python datetime is us)
        for i, f in enumerate(rb.schema):
            if pa.types.is_timestamp(f.type) or pa.types.is_duration(f.type):
                rb = rb.set_column(i, f.name, rb.column(i).cast(pa.int64()))
        out.append(rb)
    return out

SP, SA, EV, LK, EA, LA, RA = (batches(t) for t in (40, 41, 42, 43, 44, 45, 1))

# Schema checks.
assert read(40).schema.names == ["id", "resource", "scope", "start_time_unix_nano",
    "duration_time_unix_nano", "trace_id", "span_id", "trace_state", "parent_span_id",
    "name", "kind", "status"], read(40).schema.names
assert str(read(40).schema.field("start_time_unix_nano").type) == "timestamp[ns, tz=UTC]"
assert str(read(40).schema.field("duration_time_unix_nano").type) == "duration[ns]"
assert str(read(42).schema.field("parent_id").type) == "uint16"
assert str(read(44).schema.field("parent_id").type) == "uint32"
assert str(read(41).schema.field("parent_id").type) == "uint16"
assert str(read(42).schema.field("id").type) == "uint32"

for b in range(2):
    rows = SP[b].to_pylist()
    assert [r["id"] for r in rows] == [0, 1, 1]  # delta of 0,1,2
    assert [r["resource"]["id"] for r in rows] == [0, 0, 1]  # delta of 0,0,1
    assert [r["scope"]["id"] for r in rows] == [0, 0, 1]
    span_ids = cumsum([r["id"] for r in rows])
    res_ids = cumsum([r["resource"]["id"] for r in rows])
    ra = decode_attrs(RA[b]); sa = decode_attrs(SA[b])
    # events
    evrows = EV[b].to_pylist()
    ev_parent = decode_parent(evrows, "name")
    ev_ids = cumsum([r["id"] for r in evrows])
    assert ev_ids == list(range(len(evrows)))
    ea = decode_attrs(EA[b])
    evs = {}
    for r, p, i in zip(evrows, ev_parent, ev_ids):
        evs.setdefault(p, []).append((r["name"], r["time_unix_nano"], ea[i]))
    lkrows = LK[b].to_pylist()
    lk_parent = decode_parent(lkrows, "trace_id")
    lk_ids = cumsum([r["id"] for r in lkrows])
    la = decode_attrs(LA[b])
    lks = {}
    for r, p, i in zip(lkrows, lk_parent, lk_ids):
        lks.setdefault(p, []).append((r["trace_id"].hex(), r["span_id"].hex(),
                                      r["trace_state"] or "", la[i]))
    got = []
    for r, sid, rid in zip(rows, span_ids, res_ids):
        got.append({
            "name": r["name"], "kind": r["kind"], "trace_id": r["trace_id"].hex(),
            "span_id": r["span_id"].hex(),
            "parent": r["parent_span_id"].hex() if r["parent_span_id"] else "",
            "start": r["start_time_unix_nano"],
            "end": r["start_time_unix_nano"] + r["duration_time_unix_nano"],
            "trace_state": r["trace_state"] or "",
            "attrs": sa[sid],
            "status": (r["status"]["code"], r["status"]["status_message"] or ""),
            "events": evs.get(sid, []), "links": lks.get(sid, []),
            "res": ra[rid],
            "scope": (r["scope"]["name"], r["scope"]["version"]),
        })
    want = [L.canon(s) for s in L.expected_batch(b)]
    assert len(got) == len(want)
    for g, w in zip(got, want):
        assert g == w, "\nGOT  %r\nWANT %r" % (g, w)
print("check_otap_traces ok")
