"""usage: check_otap_logs.py BAR0 BAR1. Decodes both BatchArrowRecords, joins
each payload type's records into one IPC stream and validates with pyarrow."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords

bars = []
for p in sys.argv[1:3]:
    m = BatchArrowRecords(); m.ParseFromString(open(p, "rb").read()); bars.append(m)
assert [b.batch_id for b in bars] == [0, 1]

streams = {}
for b in bars:
    for pl in b.arrow_payloads:
        streams.setdefault(pl.type, []).append(pl)
assert set(streams) == {30, 31, 1}, set(streams)  # LOGS, LOG_ATTRS, RESOURCE_ATTRS

def read(t):
    pls = streams[t]
    assert len(pls) == 2
    # Second payload must not repeat the schema message: stream continues.
    data = b"".join(p.record for p in pls) + b"\xff\xff\xff\xff\x00\x00\x00\x00"
    return pa.ipc.open_stream(data).read_all()

logs = read(30)
assert logs.num_rows == 6
assert logs.schema.names == ["id", "resource", "scope", "time_unix_nano", "observed_time_unix_nano",
    "trace_id", "span_id", "severity_number", "severity_text", "body"], logs.schema.names
assert str(logs.schema.field("time_unix_nano").type) == "timestamp[ns, tz=UTC]"
assert logs.column("id").to_pylist() == [0, 1, 1, 0, 1, 1]  # delta encoded ids
assert logs.column("body").to_pylist()[4] ["type"] == 1 and logs.column("body").to_pylist()[4]["str"] == "line 4"
assert logs.column("scope").to_pylist()[0] == {"id": 0, "name": "mojo-otel", "version": "0.1.0"}
assert logs.column("severity_text").to_pylist() == ["INFO"] * 6
assert logs.column("trace_id").null_count == 6

la = read(31)
assert la.num_rows == 30, la.num_rows
KIND = {1: "str", 2: "int", 3: "double", 4: "bool", 7: "bytes"}

def decode_batch(rb):
    """Undo quasi-delta (spec 6.4.3): delta while type, key, value match."""
    out, prev, parent = {}, None, 0
    for r in rb.to_pylist():
        val = r[KIND[r["type"]]]
        ident = (r["type"], r["key"], val)
        parent = parent + r["parent_id"] if ident == prev else r["parent_id"]
        prev = ident
        out.setdefault(parent, {})[r["key"]] = val
    return out

for rb in la.to_batches():
    got = decode_batch(rb)
    assert got == {i: {"n": i, "ok": True, "f": 1.5, "s": "v", "y": b"\x01\xff"} for i in range(3)}, got

ra = read(1)
assert ra.num_rows == 2
assert ra.to_pylist()[0]["key"] == "service.name" and ra.to_pylist()[0]["str"] == "demo"
print("check_otap_logs ok")
