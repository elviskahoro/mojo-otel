"""usage: check_otap_groups.py PREFIX SCENARIO. Decodes the BatchArrowRecords
files written by tests/test_otap_groups.mojo with pyarrow, undoes the delta /
quasi-delta id encodings (spec 6.4) and checks resource and scope ids,
RESOURCE_ATTRS / SCOPE_ATTRS, empty values, optional SPANS columns and span
splitting."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords
import minicbor

prefix, scenario = sys.argv[1], sys.argv[2]
EOS = b"\xff\xff\xff\xff\x00\x00\x00\x00"


def load(name):
    m = BatchArrowRecords(); m.ParseFromString(open(prefix + name, "rb").read())
    return m


def tables(bar, only=None):
    out = {}
    for pl in bar.arrow_payloads:
        if only is not None and pl.type != only:
            continue
        tb = pa.ipc.open_stream(pl.record + EOS).read_all()
        for i, f in enumerate(tb.schema):
            if pa.types.is_timestamp(f.type) or pa.types.is_duration(f.type):
                tb = tb.set_column(i, f.name, tb.column(i).cast(pa.int64()))
        out[pl.type] = (pl.schema_id, tb)
    return out


def rows(tb):
    for i, f in enumerate(tb.schema):
        if pa.types.is_timestamp(f.type) or pa.types.is_duration(f.type):
            tb = tb.set_column(i, f.name, tb.column(i).cast(pa.int64()))
    out = []
    for r in tb.to_pylist():
        out.append({k: (v.as_py() if hasattr(v, "as_py") else v) for k, v in r.items()})
    return out


def cum(xs):
    o, a = [], 0
    for x in xs:
        a += x; o.append(a)
    return o


def attr_val(r):
    t = r["type"]
    if t == 0:
        for k in ("str", "int", "double", "bool", "bytes", "ser"):
            assert r[k] is None, ("empty row has value", r)
        return None
    if t == 1: return r["str"]
    if t == 2: return r["int"]
    if t == 3: return r["double"]
    if t == 4: return r["bool"]
    if t == 7: return r["bytes"]
    return minicbor.loads(r["ser"])


def decode_attrs(tb):
    out, prev, parent = {}, None, 0
    for r in rows(tb):
        v = attr_val(r)
        ident = (r["type"], r["key"], repr(v))
        same = prev == ident and r["type"] in (1, 2, 3, 4, 7)
        parent = parent + r["parent_id"] if same else r["parent_id"]
        prev = ident
        out.setdefault(parent, {})[r["key"]] = v
    return out


def ids(tb, field="resource"):
    return cum([r[field]["id"] for r in rows(tb)])


SCOPE_ATTRS = {1: {"sa": 1, "sb": "xs1"}, 2: {"sa": 1, "sb": "xs2"}}
RES_ATTRS = {0: {"service.name": "a", "r.n": 7}, 1: {"service.name": "b"},
             2: {"service.name": "a", "r.n": 7}}


def common(t, n_expect, rid, sid):
    main_t = {"logs": 30, "traces": 40, "metrics": 10}[scenario]
    sch, main = t[main_t]
    assert main.num_rows == n_expect, main.num_rows
    assert ids(main, "resource") == rid, ids(main, "resource")
    assert ids(main, "scope") == sid, ids(main, "scope")
    assert decode_attrs(t[1][1]) == RES_ATTRS, decode_attrs(t[1][1])
    assert decode_attrs(t[2][1]) == SCOPE_ATTRS, decode_attrs(t[2][1])
    names = [(r["scope"]["name"], r["scope"]["version"]) for r in rows(main)]
    return main, names


if scenario == "logs":
    t = tables(load("logs.pb"))
    main, names = common(t, 7, [0, 0, 0, 1, 2, 2, 2], [0, 0, 0, 1, 2, 2, 2])
    assert names == [("s0", "1")] * 3 + [("s1", "2")] + [("s2", "3")] * 3, names
    rs = rows(main)
    # row 2 = array body, row 6 = empty body
    assert rs[6]["body"]["type"] == 0
    for k in ("str", "int", "double", "bool", "bytes", "ser"):
        assert rs[6]["body"][k] is None, k
    assert rs[2]["body"]["type"] == 6
    assert minicbor.loads(rs[2]["body"]["ser"]) == [None, 3, {"n": None, "v": "x"}]
    assert rs[0]["body"]["type"] == 1 and rs[0]["body"]["str"] == "g0r0"
    la = decode_attrs(t[31][1])
    assert la[6]["e1"] is None and la[6]["e2"] is None, la[6]
    assert la[6]["arr"] == [None, 3, {"n": None, "v": "x"}]
    assert la[3] == {"k": 1}, la[3]
    assert la[0] == {"k": 0}
elif scenario == "traces":
    t = tables(load("traces.pb"))
    main, names = common(t, 8, [0, 0, 0, 1, 1, 2, 2, 2], [0, 0, 0, 1, 1, 2, 2, 2])
    assert names == [("s0", "1")] * 3 + [("s1", "2")] * 2 + [("s2", "3")] * 3, names
    sa = decode_attrs(t[41][1])
    assert all(sa[i] == {"empty": None} for i in range(8)), sa
elif scenario == "metrics":
    t = tables(load("metrics.pb"))
    main, names = common(t, 6, [0, 0, 1, 1, 2, 2], [0, 0, 1, 1, 2, 2])
    assert names == [("s0", "1")] * 2 + [("s1", "2")] * 2 + [("s2", "3")] * 2, names
    assert [r["name"] for r in rows(main)] == ["m00", "m01", "m10", "h", "m30", "m31"]
    dp = rows(t[11][1])
    assert len(dp) == 10 and cum([r["parent_id"] for r in dp]) == [0, 0, 1, 1, 2, 2, 4, 4, 5, 5], dp
elif scenario == "columns":
    bs = [load("col%d.pb" % i) for i in range(3)]
    sp = [[p for p in b.arrow_payloads if p.type == 40][0] for b in bs]
    ts = [tables(bs[0], 40), tables(bs[1], 40)]
    if sp[1].schema_id == sp[2].schema_id:
        # same stream: batch 2 continues batch 1 (no schema message)
        tb = pa.ipc.open_stream(sp[1].record + sp[2].record + EOS).read_all()
        t2 = tb.slice(2)
        ts.append({40: (sp[2].schema_id, t2)})
    else:
        ts.append(tables(bs[2], 40))
    sids = [t[40][0] for t in ts]
    assert len(set(sids)) == 2 and sids[1] == sids[2] and sids[0] != sids[1], sids
    assert ts[0][40][1].schema.names == ["id", "resource", "scope", "start_time_unix_nano",
        "duration_time_unix_nano", "trace_id", "span_id", "trace_state", "parent_span_id",
        "name", "kind", "status"]
    s1 = ts[1][40][1]
    for n in ("schema_url", "dropped_attributes_count", "dropped_events_count",
              "dropped_links_count", "flags"):
        assert n in s1.schema.names, n
    r1 = rows(s1)
    assert [r["dropped_attributes_count"] for r in r1] == [2, 3]
    assert [r["dropped_events_count"] for r in r1] == [1, 1]
    assert [r["dropped_links_count"] for r in r1] == [None, 4]
    assert [r["flags"] for r in r1] == [257, None]
    assert [r["schema_url"] for r in r1] == ["https://example.com/scope"] * 2
    assert r1[0]["resource"]["schema_url"] == "https://example.com/res"
    assert r1[0]["resource"]["dropped_attributes_count"] == 5
    assert r1[0]["scope"]["dropped_attributes_count"] == 6
    # batch 2: columns stay, values null
    r2 = rows(ts[2][40][1])
    assert [r["dropped_attributes_count"] for r in r2] == [None, None]
    assert [r["flags"] for r in r2] == [None, None]
    assert r2[0]["resource"]["schema_url"] is None
    assert ts[2][40][1].schema.names == s1.schema.names
elif scenario == "split":
    bars = [load("split%d.pb" % i) for i in range(2)]
    assert [b.batch_id for b in bars] == [0, 1]
    sp = [[p for p in b.arrow_payloads if p.type == 40][0] for b in bars]
    if sp[0].schema_id == sp[1].schema_id:
        tbs = [pa.ipc.open_stream(sp[0].record + sp[1].record + EOS).read_all()]
    else:  # dictionary width growth reset the stream between the two batches
        tbs = [pa.ipc.open_stream(p.record + EOS).read_all() for p in sp]
    bl = [b for t in tbs for b in t.to_batches()]
    assert [b.num_rows for b in bl] == [65535, 4465]
    names = []
    for b in bl:
        r = rows(pa.Table.from_batches([b]))
        assert cum([x["id"] for x in r]) == list(range(len(r)))
        names += [x["name"] for x in r]
    assert sorted(names) == sorted("s%d" % i for i in range(70000))
else:
    raise SystemExit("unknown scenario " + scenario)
