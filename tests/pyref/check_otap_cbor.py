"""usage: check_otap_cbor.py FILE N|jsonN. Shared expectations for
tests/pyref/anyvalue_data.mojo records. With a BatchArrowRecords file, validate
the OTAP tables with pyarrow; with jsonN, validate the OTLP/JSON encoding."""
import sys, os, json
sys.path.insert(0, os.path.dirname(__file__))
import minicbor


def nested_map(i):
    return {"a": i, "neg": -1000 - i, "b": [1, "x", 2.5, True, b"\x01\xff"],
            "c": {"d": {"e": "deep é"}, "f": []}}


def expect_attrs(i):
    return {"n": i, "m": nested_map(i), "arr": [i, [i, "n"], {"k": False}], "same": nested_map(7)}


def expect_body(i):
    t = i % 7
    return [f"text {i}", -300 - i, 2.5, True, {"event": "login", "user": {"id": i}},
            [1, "two", 3.5], b"\x00\xab"][t]


def to_json_any(v):
    if isinstance(v, bool): return {"boolValue": v}
    if isinstance(v, int): return {"intValue": str(v)}
    if isinstance(v, float): return {"doubleValue": v}
    if isinstance(v, str): return {"stringValue": v}
    if isinstance(v, bytes):
        import base64; return {"bytesValue": base64.b64encode(v).decode()}
    if isinstance(v, list): return {"arrayValue": {"values": [to_json_any(x) for x in v]}}
    return {"kvlistValue": {"values": [{"key": k, "value": to_json_any(x)} for k, x in v.items()]}}


def from_json_any(j):
    """Normalise OTLP/JSON AnyValue (collector or our own) to python values."""
    (k, v), = j.items()
    if k == "stringValue": return v
    if k == "boolValue": return v
    if k == "intValue": return int(v)
    if k == "doubleValue": return float(v)
    if k == "bytesValue":
        import base64; return base64.b64decode(v)
    if k == "arrayValue": return [from_json_any(x) for x in v.get("values", [])]
    if k == "kvlistValue": return {e["key"]: from_json_any(e["value"]) for e in v.get("values", [])}
    raise AssertionError(j)


def check_json(path, n):
    d = json.load(open(path))
    recs = d["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
    assert len(recs) == n
    for i, r in enumerate(recs):
        got = {a["key"]: from_json_any(a["value"]) for a in r["attributes"]}
        assert got == expect_attrs(i), (i, got)
        assert from_json_any(r["body"]) == expect_body(i), (i, r["body"])
        # exact structural form (key order, empty containers)
        want = to_json_any(expect_body(i))
        assert r["body"] == want, (r["body"], want)


def check_otap(path):
    import pyarrow as pa
    from arrow_pb import BatchArrowRecords
    m = BatchArrowRecords(); m.ParseFromString(open(path, "rb").read())
    st = {pl.type: pl.record for pl in m.arrow_payloads}
    rd = lambda t: pa.ipc.open_stream(st[t] + b"\xff\xff\xff\xff\x00\x00\x00\x00").read_all()
    logs, la = rd(30), rd(31)
    n = logs.num_rows
    assert la.schema.names == ["parent_id", "key", "type", "str", "int", "double", "bool", "bytes", "ser"], la.schema.names
    t = la.schema.field("ser").type  # Dict(u16) when encoded
    assert (t.value_type if pa.types.is_dictionary(t) else t) == pa.binary()
    body_fields = [f.name for f in logs.schema.field("body").type]
    assert body_fields == ["type", "str", "int", "double", "bool", "bytes", "ser"], body_fields
    # attrs: decode with quasi-delta; map(5)/slice(6) rows keep absolute parent ids
    prev, parent, got = None, 0, {}
    seen_complex = 0
    for r in la.to_pylist():
        t = r["type"]
        if t in (5, 6):
            seen_complex += 1
            assert r["str"] is None and r["int"] is None and r["bytes"] is None
            parent = r["parent_id"]  # never delta
            val = minicbor.loads(r["ser"])
            assert isinstance(val, dict if t == 5 else list)
            prev = None
        else:
            assert r["ser"] is None
            val = r[{1: "str", 2: "int", 3: "double", 4: "bool", 7: "bytes"}[t]]
            ident = (t, r["key"], val)
            parent = parent + r["parent_id"] if ident == prev else r["parent_id"]
            prev = ident
        got.setdefault(parent, {})[r["key"]] = val
    assert seen_complex == 3 * n
    for i in range(n):
        assert got[i] == expect_attrs(i), (i, got[i])
    # the three identical "same" rows must have each been written with absolute parent ids
    same = [r["parent_id"] for r in la.to_pylist() if r["key"] == "same"]
    assert sorted(same) == list(range(n)), same
    # bodies
    for i, b in enumerate(logs.column("body").to_pylist()):
        t = i % 7
        want_type = [1, 2, 3, 4, 5, 6, 7][t]
        assert b["type"] == want_type, (i, b)
        active = {1: "str", 2: "int", 3: "double", 4: "bool", 5: "ser", 6: "ser", 7: "bytes"}[want_type]
        for k in ("str", "int", "double", "bool", "bytes", "ser"):
            if k != active:
                assert b[k] is None, (i, k, b)
        v = b[active]
        if want_type in (5, 6):
            v = minicbor.loads(v)
        assert v == expect_body(i), (i, v)


if __name__ == "__main__":
    a = sys.argv[2]
    if a.startswith("json"):
        check_json(sys.argv[1], int(a[4:]))
    else:
        check_otap(sys.argv[1])
    print("check_otap_cbor ok")
