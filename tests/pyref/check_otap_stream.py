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
    raw = open(p, "rb").read()
    t = pa.ipc.open_stream(raw + eos).read_all()
    got = [b["str"] for b in t.column("body").to_pylist()]
    nk = f"{d}/{s}/nacked.txt"
    if os.path.exists(nk):  # rows of nacked batches are resent on a new stream
        cut = []
        for line in open(nk):
            ty, a, b = (int(x) for x in line.split())
            if ty == 30:
                r0 = pa.ipc.open_stream(raw[:a] + eos).read_all().num_rows if a else 0
                r1 = pa.ipc.open_stream(raw[:b] + eos).read_all().num_rows
                cut += range(r0, r1)
        got = [x for i, x in enumerate(got) if i not in set(cut)]
    bodies += got
want = [f"line {i}" for i in range(n)]
assert len(bodies) == n and sorted(bodies) == sorted(want), (len(bodies), n)
if mode == "ordered": assert bodies == want, bodies[:20]
print("check_otap_stream ok", n, mode)
