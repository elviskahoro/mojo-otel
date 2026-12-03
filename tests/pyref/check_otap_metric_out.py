"""usage: check_otap_metric_out.py DIR STREAM FIRST_BATCH NBATCHES: validates a
saved stream (payload bytes per type, schema once). Batch b of the stream is
reference batch FIRST_BATCH + b."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from check_otap_metrics_data import metrics as expected
d, stream, first, nb = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
EOS = b"\xff\xff\xff\xff\x00\x00\x00\x00"

def read(t):
    return list(pa.ipc.open_stream(open(f"{d}/{stream}/{t}.bin", "rb").read() + EOS))

def dsum(vals):
    out, a = [], 0
    for v in vals:
        a += v; out.append(a)
    return out

M = read(10)
assert len(M) == nb, (len(M), nb)
for i, mt in enumerate(M):
    exp = expected(first + i)
    assert mt.column("name").to_pylist() == [e["name"] for e in exp]
    assert dsum(mt.column("id").to_pylist()) == list(range(len(exp)))
ND, HD = read(11), read(13)
for i in range(nb):
    exp = expected(first + i)
    n = [p for e in exp if e["kind"] != "histogram" for p in e["points"]]
    h = [p for e in exp if e["kind"] == "histogram" for p in e["points"]]
    assert ND[i].num_rows == len(n) and HD[i].num_rows == len(h)
    assert HD[i].column("bucket_counts").to_pylist() == [p["buckets"] for p in h]
assert read(1)[0].to_pylist()[0]["key"] == "service.name"
print("check_otap_metric_out ok", nb)
