"""ZLIB-001..ZLIB-006: gzip via system zlib, validated against Python."""

from mojo_otel.zlib import gzip_compress, gzip_decompress
from tests.pyref.harness import check, payload, same, sh


def write_file(path: String, data: List[UInt8]) raises:
    with open(path, "w") as f:
        f.write_bytes(Span(data))


def read_file(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def text_payload(n: Int) -> List[UInt8]:
    """Compressible data."""
    var o = List[UInt8](capacity=n)
    for i in range(n):
        o.append(UInt8(97 + (i * i // 7) % 5))
    return o^


def roundtrip_py(name: String, data: List[UInt8]) raises:
    """Ours -> python gunzip equals data; python gzip -> ours equals data;
    our bytes equal python's zlib.compressobj(6, 8, 31) bytes."""
    var base = "/tmp/mo_zlib_" + name
    write_file(base + ".raw", data)
    var ours = gzip_compress(Span(data))
    write_file(base + ".ours.gz", ours)
    var py = (
        "import zlib,gzip;d=open('"
        + base
        + ".raw','rb').read();assert gzip.decompress(open('"
        + base
        + ".ours.gz','rb').read())==d;c=zlib.compressobj(6,8,31);g=bytearray(c.compress(d)+c.flush());g[9]=3;g=bytes(g);assert"
        " g==open('"  # gzip OS byte: macOS zlib writes its own code
        + base
        + ".ours.gz','rb').read(),'bytes differ';open('"
        + base
        + ".py.gz','wb').write(gzip.compress(d,5,mtime=12345))"
    )
    check(sh('python3 -I -c "' + py + '"') == 0, "python check " + name)
    var back = gzip_decompress(Span(read_file(base + ".py.gz")), 1 << 30)
    check(same(back, data), "decompress python gzip " + name)
    check(same(gzip_decompress(Span(ours), 1 << 30), data), "self roundtrip " + name)


def main() raises:
    roundtrip_py("empty", List[UInt8]())
    print("ZLIB-001 ok")
    roundtrip_py("small", text_payload(100))
    print("ZLIB-002 ok")
    roundtrip_py("random", payload(300000, 3))
    print("ZLIB-003 ok")
    roundtrip_py("big", text_payload(3_000_000))
    roundtrip_py("bigrand", payload(2_000_000, 9))
    print("ZLIB-004 ok")
    var big = gzip_compress(Span(text_payload(3_000_000)))
    var raised = False
    try:
        _ = gzip_decompress(Span(big), 1_000_000)
    except:
        raised = True
    check(raised, "ZLIB-005 bomb limit")
    print("ZLIB-005 ok")
    var bad = List[UInt8]()
    for i in range(20):
        bad.append(UInt8(i))
    raised = False
    try:
        _ = gzip_decompress(Span(bad), 1000)
    except:
        raised = True
    var trunc = List[UInt8]()
    for i in range(len(big) // 2):
        trunc.append(big[i])
    var raised2 = False
    try:
        _ = gzip_decompress(Span(trunc), 1 << 30)
    except:
        raised2 = True
    check(raised and raised2, "ZLIB-006 garbage/truncated rejected")
    print("ZLIB-006 ok")
