"""usage: check_otap_metrics.py BAR0 BAR1. Decodes both BatchArrowRecords,
joins each payload type's records into one IPC stream (schema once), undoes
delta / quasi-delta id encodings and compares with the reference data."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords
from check_otap_metrics_data import metrics as expected

bars = []
for p in sys.argv[1:3]:
    m = BatchArrowRecords(); m.ParseFromString(open(p, "rb").read()); bars.append(m)
assert [b.batch_id for b in bars] == [0, 1]
# distinct schema ids per payload type
ids = {pl.type: pl.schema_id for pl in bars[0].arrow_payloads}
assert len(set(ids.values())) == len(ids), ids
assert set(ids) == {10, 11, 13, 15, 17, 1}, ids  # METRICS NDP HDP NDP_ATTRS HDP_ATTRS RES_ATTRS

KIND = {1: "str", 2: "int", 3: "double", 4: "bool"}
EOS = b"\xff\xff\xff\xff\x00\x00\x00\x00"


def read_batches(t):
    pls = [pl for b in bars for pl in b.arrow_payloads if pl.type == t]
    assert len(pls) == 2, (t, len(pls))
    reader = pa.ipc.open_stream(b"".join(p.record for p in pls) + EOS)  # no 2nd schema
    return [reader.read_next_batch(), reader.read_next_batch()]


def delta_decode(vals):
    out, acc = [], 0
    for v in vals:
        acc += v
        out.append(acc)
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


M, ND, HD, NA, HA, RA = (read_batches(t) for t in (10, 11, 13, 15, 17, 1))
for b in range(2):
    exp = expected(b)
    mt = M[b]
    assert mt.schema.names == ["id", "resource", "scope", "metric_type", "name", "description",
        "unit", "aggregation_temporality", "is_monotonic"], mt.schema.names
    assert mt.schema.field("id").type == pa.uint16()
    assert delta_decode(mt.column("id").to_pylist()) == list(range(len(exp)))
    assert mt.column("name").to_pylist() == [e["name"] for e in exp]
    assert mt.column("metric_type").to_pylist() == [{"gauge": 1, "sum": 2, "histogram": 3}[e["kind"]] for e in exp]
    assert mt.column("unit").to_pylist() == [e["unit"] or None for e in exp]
    assert mt.column("description").to_pylist() == [e["desc"] or None for e in exp]
    assert mt.column("aggregation_temporality").to_pylist() == [e.get("temp") for e in exp]
    assert mt.column("is_monotonic").to_pylist() == [e.get("mono") for e in exp]
    assert mt.column("scope").to_pylist()[0] == {"id": 0, "name": "mojo-otel", "version": "0.1.0"}

    for (dps, attrs, kinds) in ((ND[b], NA[b], ("gauge", "sum")), (HD[b], HA[b], ("histogram",))):
        pts = [(i, p) for i, e in enumerate(exp) if e["kind"] in kinds for p in e["points"]]
        assert dps.num_rows == len(pts)
        assert dps.schema.field("id").type == pa.uint32()
        assert dps.schema.field("parent_id").type == pa.uint16()
        assert delta_decode(dps.column("id").to_pylist()) == list(range(len(pts)))
        assert delta_decode(dps.column("parent_id").to_pylist()) == [i for i, _ in pts]
        tn = [v.value for v in dps.column("time_unix_nano")]
        assert tn == [p["time"] for _, p in pts], tn
        assert str(dps.schema.field("time_unix_nano").type) == "timestamp[ns, tz=UTC]"
        assert attrs.schema.field("parent_id").type == pa.uint32()
        assert decode_attrs(attrs) == {n: p["attrs"] for n, (_, p) in enumerate(pts) if p["attrs"]}, decode_attrs(attrs)
        if "gauge" in kinds:
            assert dps.column("int_value").to_pylist() == [p.get("int") for _, p in pts]
            assert dps.column("double_value").to_pylist() == [p.get("double") for _, p in pts]
        else:
            assert dps.column("count").to_pylist() == [p["count"] for _, p in pts]
            assert dps.column("sum").to_pylist() == [p["sum"] for _, p in pts]
            assert dps.column("bucket_counts").to_pylist() == [p["buckets"] for _, p in pts]
            assert dps.column("explicit_bounds").to_pylist() == [p["bounds"] for _, p in pts]
            assert dps.column("min").to_pylist() == [p.get("min") for _, p in pts]
            assert dps.column("max").to_pylist() == [p.get("max") for _, p in pts]
            assert str(dps.schema.field("bucket_counts").type) == "list<item: uint64>"
r = RA[0].to_pylist()
assert r[0]["key"] == "service.name" and r[0]["str"] == "demo"
print("check_otap_metrics ok")
