"""usage: check_otap_metrics_rich.py BAR0 BAR1,BAR_ATTRS. BAR0/BAR1 are two
batches of the rich reference metrics from one encoder (summary,
exponential histogram, exemplars, flags); BAR_ATTRS comes from an encoder with
emit_metric_attrs. Joins each payload type's records into one IPC stream
(schema once), undoes the id encodings the way the Go receiver does (delta ids,
delta parent_id on data points, quasi-delta on attributes, exemplar parent_id
decoder keyed on int_value/double_value) and compares with the reference."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords
from check_otap_metrics_data import rich

def load(p):
    m = BatchArrowRecords(); m.ParseFromString(open(p, "rb").read()); return m

ARGS = [sys.argv[1]] + sys.argv[2].split(",")
bars = [load(p) for p in ARGS[:2]]
MET, NUM, SUM, HIST, EXP = 10, 11, 12, 13, 14
NUM_A, SUM_A, HIST_A, EXP_A = 15, 16, 17, 18
NUM_E, HIST_E, EXP_E, NUM_EA, HIST_EA, EXP_EA = 19, 20, 21, 22, 23, 24
ids = {pl.type: pl.schema_id for pl in bars[0].arrow_payloads}
assert len(set(ids.values())) == len(ids), ids
assert set(ids) == {MET, NUM, SUM, HIST, EXP, NUM_A, SUM_A, HIST_A, EXP_A, NUM_E, HIST_E,
                    EXP_E, NUM_EA, HIST_EA, EXP_EA, 1}, sorted(ids)
assert 26 not in ids  # METRIC_ATTRS is opt-in
EOS = b"\xff\xff\xff\xff\x00\x00\x00\x00"
KIND = {1: "str", 2: "int", 3: "double", 4: "bool"}


def batches(t):
    pls = [pl for b in bars for pl in b.arrow_payloads if pl.type == t]
    assert len(pls) == 2, (t, len(pls))
    r = pa.ipc.open_stream(b"".join(p.record for p in pls) + EOS)
    return [r.read_next_batch(), r.read_next_batch()]


def prefix(vals):
    out, acc = [], 0
    for v in vals:
        acc += v; out.append(acc)
    return out


def decode_attrs(rb):
    out, prev, parent = {}, None, 0
    for r in rb.to_pylist():
        val = r[KIND[r["type"]]]
        ident = (r["type"], r["key"], val)
        parent = parent + r["parent_id"] if ident == prev else r["parent_id"]
        prev = ident
        out.setdefault(parent, {})[r["key"]] = val
    return out


def decode_exemplars(rb, attrs_rb):
    """Mirror of Go ExemplarParentIdDecoder; returns {dp_id: [exemplar]}."""
    attrs = decode_attrs(attrs_rb) if attrs_rb is not None else {}
    out, parent, ptype, pval, ex_id = {}, 0, 0, None, 0
    times = [v.value for v in rb.column("time_unix_nano")]
    cols = rb.drop_columns(["time_unix_nano"]).to_pylist()
    for r, tm in zip(cols, times):
        ex_id += r["id"]
        iv, dv, v = r["int_value"], r["double_value"], r["parent_id"]
        if iv is not None:
            if ptype == 1 and pval == iv: parent += v
            else: parent, ptype, pval = v, 1, iv
        elif dv is not None:
            if ptype == 2 and pval == dv: parent += v
            else: parent, ptype, pval = v, 2, dv
        else:
            parent += v
        e = dict(time=tm, attrs=attrs.get(ex_id, {}),
                 span=r["span_id"].hex() if r["span_id"] else None,
                 trace=r["trace_id"].hex() if r["trace_id"] else None)
        if iv is not None: e["int"] = iv
        if dv is not None: e["double"] = dv
        out.setdefault(parent, []).append(e)
    return out


T = {k: batches(k) for k in ids}
for b in range(2):
    exp = rich(b)
    mt = T[MET][b]
    assert mt.column("name").to_pylist() == [e["name"] for e in exp]
    codes = {"gauge": 1, "sum": 2, "histogram": 3, "exp_histogram": 4, "summary": 5}
    assert mt.column("metric_type").to_pylist() == [codes[e["kind"]] for e in exp]
    assert mt.column("aggregation_temporality").to_pylist() == [e.get("temp") for e in exp]
    assert mt.column("is_monotonic").to_pylist() == [e.get("mono") for e in exp]
    assert prefix(mt.column("id").to_pylist()) == list(range(len(exp)))

    for (dpt, at, et, eat, kinds) in ((NUM, NUM_A, NUM_E, NUM_EA, ("gauge", "sum")),
                                      (HIST, HIST_A, HIST_E, HIST_EA, ("histogram",)),
                                      (EXP, EXP_A, EXP_E, EXP_EA, ("exp_histogram",)),
                                      (SUM, SUM_A, None, None, ("summary",))):
        dps = T[dpt][b]
        pts = [(i, p) for i, e in enumerate(exp) if e["kind"] in kinds for p in e["points"]]
        assert dps.num_rows == len(pts), (dpt, dps.num_rows, len(pts))
        assert prefix(dps.column("id").to_pylist()) == list(range(len(pts)))
        assert prefix(dps.column("parent_id").to_pylist()) == [i for i, _ in pts]
        assert [v.value for v in dps.column("time_unix_nano")] == [p["time"] for _, p in pts]
        assert [v.value or 0 for v in dps.column("start_time_unix_nano")] == [p.get("start", 0) for _, p in pts]
        assert [f or 0 for f in dps.column("flags").to_pylist()] == [p.get("flags", 0) for _, p in pts]
        assert dps.schema.field("flags").type == pa.uint32()
        got_attrs = decode_attrs(T[at][b])
        assert got_attrs == {n: p["attrs"] for n, (_, p) in enumerate(pts) if p["attrs"]}, (dpt, got_attrs)
        if et is not None:
            gex = decode_exemplars(T[et][b], T[eat][b])
            wex = {n: p["exemplars"] for n, (_, p) in enumerate(pts) if p.get("exemplars")}
            # rows are sorted by exemplar value (spec 6.4.3), so the order
            # inside one data point is not the input order: compare as sets.
            canon = lambda d: {k: sorted(v, key=lambda e: repr(sorted(e.items()))) for k, v in d.items()}
            assert canon(gex) == canon(wex), (dpt, gex, wex)
        else:
            assert dpt == SUM
        if dpt == NUM:
            assert dps.column("int_value").to_pylist() == [p.get("int") for _, p in pts]
            assert dps.column("double_value").to_pylist() == [p.get("double") for _, p in pts]
        elif dpt == SUM:
            assert dps.column("count").to_pylist() == [p["count"] for _, p in pts]
            assert dps.column("sum").to_pylist() == [p["sum"] for _, p in pts]
            q = dps.schema.field("quantile").type
            assert str(q) == "list<item: struct<quantile: double, value: double>>", str(q)
            assert [[(x["quantile"], x["value"]) for x in l] for l in dps.column("quantile").to_pylist()] == [p["quantiles"] for _, p in pts]
        elif dpt == HIST:
            assert dps.column("count").to_pylist() == [p["count"] for _, p in pts]
            assert dps.column("bucket_counts").to_pylist() == [p["buckets"] for _, p in pts]
            assert dps.column("explicit_bounds").to_pylist() == [p["bounds"] for _, p in pts]
        else:
            assert dps.schema.field("scale").type == pa.int32()
            assert dps.column("scale").to_pylist() == [p["scale"] for _, p in pts]
            assert dps.column("zero_count").to_pylist() == [p["zero"] for _, p in pts]
            assert dps.column("zero_threshold").to_pylist() == [p["zthr"] for _, p in pts]
            assert dps.column("min").to_pylist() == [p.get("min") for _, p in pts]
            assert dps.column("max").to_pylist() == [p.get("max") for _, p in pts]
            for side in ("pos", "neg"):
                col = dps.column({"pos": "positive", "neg": "negative"}[side]).to_pylist()
                assert [(c["offset"], c["bucket_counts"]) for c in col] == [p[side] for _, p in pts], side
    # exemplar tables are only present for batches that have them (all do here)
    assert T[NUM_E][b].schema.field("parent_id").type == pa.uint32()
    vt = lambda n: (lambda t: t.value_type if pa.types.is_dictionary(t) else t)(T[NUM_E][b].schema.field(n).type)
    assert vt("span_id") == pa.binary(8)  # Dict(u8) or plain
    assert vt("trace_id") == pa.binary(16)

# opt-in METRIC_ATTRS
mb = load(ARGS[2])
byt = {pl.type: pl for pl in mb.arrow_payloads}
assert 26 in byt
rb = pa.ipc.open_stream(byt[26].record + EOS).read_next_batch()
assert rb.schema.field("parent_id").type == pa.uint16()
assert decode_attrs(rb) == {0: {"unit.hint": "s", "n": 4}, 3: {"unit.hint": "s"}}, decode_attrs(rb)
print("check_otap_metrics_rich ok")
