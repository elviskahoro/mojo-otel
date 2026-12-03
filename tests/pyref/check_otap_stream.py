"""usage: check_otap_stream.py DIR N [ordered|any]: decodes every stream dir
(numeric order) of a pipelined logs run; every body "line i" for i<N must
arrive exactly once (and in order if `ordered`); schema once per stream."""
import os, sys, pyarrow as pa
d, n, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
eos = b"\xff\xff\xff\xff\x00\x00\x00\x00"
bodies = []
for s in sorted((x for x in os.listdir(d) if x.isdigit()), key=int):
    p = f"{d}/{s}/30.bin"
    if not os.path.exists(p): continue
    t = pa.ipc.open_stream(open(p, "rb").read() + eos).read_all()
    bodies += [b["str"] for b in t.column("body").to_pylist()]
want = [f"line {i}" for i in range(n)]
assert len(bodies) == n and sorted(bodies) == sorted(want), (len(bodies), n)
if mode == "ordered": assert bodies == want, bodies[:20]
print("check_otap_stream ok", n, mode)
