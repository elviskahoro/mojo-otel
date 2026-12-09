"""Writes /tmp/sec_arrow/ok.arrow (zstd-compressed IPC stream) and variants whose
per-buffer uncompressed-length prefix is forged (SEC-010)."""
import os
import struct
import sys

import pyarrow as pa

d = "/tmp/sec_arrow"
os.makedirs(d, exist_ok=True)
t = pa.table({"a": pa.array(list(range(1000)), pa.int64()), "b": pa.array(list(range(1000)), pa.int64())})
sink = pa.BufferOutputStream()
opts = pa.ipc.IpcWriteOptions(compression="zstd")
with pa.ipc.new_stream(sink, t.schema, options=opts) as w:
    w.write_table(t)
raw = sink.getvalue().to_pybytes()
open(d + "/ok.arrow", "wb").write(raw)
want = struct.pack("<q", 8000)
assert raw.count(want) >= 2, raw.count(want)
for name, claim in (("huge", 1 << 40), ("cap", 100 << 20), ("sum", 60 << 20), ("neg", -5)):
    open("%s/%s.arrow" % (d, name), "wb").write(raw.replace(want, struct.pack("<q", claim)))
