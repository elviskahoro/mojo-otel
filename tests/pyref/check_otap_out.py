"""usage: check_otap_out.py DIR STREAM EXPECTED_LOG_ROWS: validates a saved stream."""
import sys, pyarrow as pa
d, stream, rows = sys.argv[1], sys.argv[2], int(sys.argv[3])
eos = b"\xff\xff\xff\xff\x00\x00\x00\x00"
def read(t): return pa.ipc.open_stream(open(f"{d}/{stream}/{t}.bin", "rb").read() + eos).read_all()
logs = read(30)
assert logs.num_rows == rows, (logs.num_rows, rows)
bodies = [b["str"] for b in logs.column("body").to_pylist()]
assert bodies == [f"line {i}" for i in range(rows)], bodies[:5]
la = read(31); assert la.num_rows == rows
ra = read(1); assert ra.to_pylist()[0]["key"] == "service.name"
print("check_otap_out ok", rows)
