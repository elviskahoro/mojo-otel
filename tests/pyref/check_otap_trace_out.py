"""usage: check_otap_trace_out.py DIR STREAM N: validates a stream saved by
otap_trace_server.py, N spans, each with 1 attr, 1 event (+attr), 1 link (+attr)."""
import sys, pyarrow as pa
d, stream, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
eos = b"\xff\xff\xff\xff\x00\x00\x00\x00"
def read(t): return pa.ipc.open_stream(open(f"{d}/{stream}/{t}.bin", "rb").read() + eos).read_all()
sp = read(40)
assert sp.num_rows == n, (sp.num_rows, n)
assert sp.column("name").to_pylist() == [f"span-{i}" for i in range(n)]
for t in (41, 42, 43, 44, 45):
    assert read(t).num_rows == n, (t, read(t).num_rows)
assert read(42).column("name").to_pylist() == ["ev"] * n
assert read(1).to_pylist()[0]["str"] == "demo"
print("check_otap_trace_out ok", n)
