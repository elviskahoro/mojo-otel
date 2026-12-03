"""usage: check_otap_delivery.py traces|metrics DIR N: at-least-once check for
a pipelined run saved by otap_trace_server.py / otap_metric_server.py. Every
record (span "span-i" for i<N, or metric batch b<N) in a non-nacked batch of any
stream must appear >=1 time; prints the duplicate count (extra copies)."""
import os, sys, collections, pyarrow as pa
kind, d, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
EOS = b"\xff\xff\xff\xff\x00\x00\x00\x00"
ty = 40 if kind == "traces" else 13  # payload type that identifies records
seen = collections.Counter()
for s in sorted((x for x in os.listdir(d) if x.isdigit()), key=int):
    p = f"{d}/{s}/{ty}.bin"
    if not os.path.exists(p): continue
    raw = open(p, "rb").read()
    def rd(buf): return list(pa.ipc.open_stream(buf + EOS)) if buf else []
    batches = rd(raw)
    cut = set()
    nk = f"{d}/{s}/nacked.txt"
    if os.path.exists(nk):
        for line in open(nk):
            t, a, b = (int(x) for x in line.split())
            if t == ty:
                k0, k1 = len(rd(raw[:a])), len(rd(raw[:b]))
                cut |= set(range(k0, k1))
    for k, rb in enumerate(batches):
        if k in cut: continue
        if kind == "traces":
            for nm in rb.column("name").to_pylist(): seen[int(nm.split("-")[1])] += 1
        else:
            for bc in rb.column("bucket_counts").to_pylist()[:1]: seen[bc[3] - 4] += 1
missing = [i for i in range(n) if seen[i] == 0]
assert not missing, ("lost", missing[:10], len(missing))
assert set(seen) <= set(range(n)), set(seen) - set(range(n))
print("check_otap_delivery ok", kind, "records", n, "duplicates", sum(seen.values()) - n)
