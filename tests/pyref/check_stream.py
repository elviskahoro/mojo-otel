import io, struct, sys
import pyarrow as pa

path, case = sys.argv[1], sys.argv[2]
data = open(path, "rb").read()


def u16(b, o): return struct.unpack_from("<H", b, o)[0]
def i32(b, o): return struct.unpack_from("<i", b, o)[0]
def u32(b, o): return struct.unpack_from("<I", b, o)[0]


def body_length(meta):
    root = u32(meta, 0)
    vt = root - i32(meta, root)
    assert u16(meta, vt) > 4 + 2 * 3
    o = u16(meta, vt + 4 + 2 * 3)
    return struct.unpack_from("<q", meta, root + o)[0] if o else 0


def split_streams(data):
    """Walk the raw framing, asserting alignment; return per-stream byte ranges."""
    pos, start, streams, nmsg = 0, 0, [], 0
    while pos < len(data):
        assert u32(data, pos) == 0xFFFFFFFF, "missing continuation at %d" % pos
        mlen = u32(data, pos + 4)
        if mlen == 0:
            pos += 8
            streams.append((start, pos, nmsg))
            start, nmsg = pos, 0
            continue
        assert (8 + mlen) % 8 == 0 and pos % 8 == 0, (pos, mlen)
        meta = data[pos + 8: pos + 8 + mlen]
        bl = body_length(meta)
        assert bl % 8 == 0, bl
        pos += 8 + mlen + bl
        nmsg += 1
    assert pos == len(data) and start == len(data), "trailing bytes without EOS"
    return streams


streams = split_streams(data)

if case == "multi":
    assert len(streams) == 1
    r = pa.ipc.open_stream(io.BytesIO(data))
    bs = list(r)
    assert [b.num_rows for b in bs] == [3, 0, 1, 5], [b.num_rows for b in bs]
    assert bs[0].column("n").to_pylist() == [1, None, 3]
    assert bs[0].column("s").to_pylist() == ["a", "b", None]
    assert bs[2].column("n").to_pylist() == [9] and bs[2].column("s").to_pylist() == [None]
    assert bs[3].column("n").to_pylist() == [0, 1, 2, 3, 4]
    assert bs[3].column("s").to_pylist() == ["r0", "r1", "r2", "r3", "r4"]
    assert streams[0][2] == 5  # schema + 4 batches
elif case == "reset":
    assert len(streams) == 3, streams
    a = pa.ipc.open_stream(io.BytesIO(data[streams[0][0]:streams[0][1]])).read_all()
    assert a.schema.names == ["x"] and a.column("x").to_pylist() == [1, 2]
    for k in (1, 2):
        sl = data[streams[k][0]:streams[k][1]]
        r = pa.ipc.open_stream(io.BytesIO(sl))
        assert r.schema.field("c").type == pa.dictionary(pa.uint8(), pa.string())
        t = r.read_all()
        arr = t.column("c").chunk(0)
        # same builder, dictionary state reset => full dictionary re-sent
        assert arr.dictionary.to_pylist() == ["p", "q"], (k, arr.dictionary.to_pylist())
        assert arr.to_pylist() == (["p", "q"] if k == 1 else ["p", "q", "q"])
else:
    raise SystemExit("unknown case " + case)
print("ok", case)
