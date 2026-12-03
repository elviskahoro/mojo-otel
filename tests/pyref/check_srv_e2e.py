"""usage: check_srv_e2e.py PREFIX N. Every expected log body must appear
verbatim in the protobuf bytes our server received (gunzipped by us)."""
import glob, sys
prefix, n = sys.argv[1], int(sys.argv[2])
metas = sorted(glob.glob(prefix + "*.meta"))
assert metas, "nothing received for " + prefix
blob = b""
for m in metas:
    blob += open(m[:-5] + ".bin", "rb").read()
    print(open(m).read().strip())
for i in range(n):
    body = ("msg-%d-" % i).encode() + b"x" * 2000
    assert blob.count(body) == 1, ("missing or duplicated", i, blob.count(body))
print("check_srv_e2e ok", prefix, n, "records,", len(metas), "requests,", len(blob), "bytes")
