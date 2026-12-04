"""ZSTD-001..ZSTD-006: libzstd codec against Python `zstandard` (both
directions), size cap, corrupt/truncated input, encoding-name helpers."""

from std.os import getenv
from std.testing import assert_true, assert_equal
from std.subprocess import run

from mojo_otel.zstd import (
    zstd_compress,
    zstd_decompress_capped,
    is_zstd_encoding,
    zstd_level_for_encoding,
)


def _pattern(n: Int, seed: Int, rnd: Bool) -> List[UInt8]:
    var o = List[UInt8](capacity=n)
    var s = seed
    for i in range(n):
        if rnd:
            s = (s * 1103515245 + 12345) & 0x7FFFFFFF
            o.append(UInt8((s >> 16) & 0xFF))
        else:
            o.append(UInt8((i // 7) & 0xFF))
    return o^


def _write(path: String, d: List[UInt8]) raises:
    with open(path, "w") as f:
        f.write_bytes(d)


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _py(script: String) raises -> String:
    return run("python3 -I -c '" + script + "'")


def check_sizes() raises:
    var sizes = List[Int]()
    sizes.append(0)
    sizes.append(1)
    sizes.append(100)
    sizes.append(70000)
    sizes.append(1100000)
    for k in range(len(sizes)):
        for r in range(2):
            var n = sizes[k]
            var d = _pattern(n, 7 + k, r == 1)
            var c = zstd_compress(Span(d), 5)
            var back = zstd_decompress_capped(Span(c), n + 1)
            assert_equal(len(back), n)
            for i in range(n):
                if back[i] != d[i]:
                    raise Error("roundtrip mismatch at " + String(i))
            # ZSTD-001/002: python decodes ours, ours decodes python's
            _write("/tmp/zstd_t_ours.zst", c)
            _write("/tmp/zstd_t_plain.bin", d)
            var res = _py(
                "import zstandard as z;"
                "d=open(\"/tmp/zstd_t_plain.bin\",\"rb\").read();"
                "c=open(\"/tmp/zstd_t_ours.zst\",\"rb\").read();"
                "assert z.ZstdDecompressor().decompressobj().decompress(c)==d;"
                "w=z.ZstdCompressor(level=3,write_content_size=False).compressobj();"
                "open(\"/tmp/zstd_t_py.zst\",\"wb\").write(w.compress(d)+w.flush());"
                "print(\"ok\")"
            )
            assert_true("ok" in res)
            var pyc = _read("/tmp/zstd_t_py.zst")
            if n == 0:
                continue
            var pb = zstd_decompress_capped(Span(pyc), n)
            assert_equal(len(pb), n)
            for i in range(n):
                if pb[i] != d[i]:
                    raise Error("python frame mismatch at " + String(i))


def check_cap() raises:
    # ZSTD-003: 64 MiB of zeros compresses tiny; the cap must stop it early.
    var big = List[UInt8](length=64 << 20, fill=0)
    var c = zstd_compress(Span(big), 3)
    assert_true(len(c) < 20000)
    var raised = False
    try:
        _ = zstd_decompress_capped(Span(c), 1 << 20)
    except e:
        raised = "exceeds limit" in String(e)
    assert_true(raised)
    var ok = zstd_decompress_capped(Span(c), 64 << 20)
    assert_equal(len(ok), 64 << 20)


def check_bad() raises:
    # ZSTD-004: corrupt and truncated frames raise
    var d = _pattern(5000, 3, False)
    var c = zstd_compress(Span(d), 3)
    var tr = List[UInt8]()
    for i in range(len(c) - 3):
        tr.append(c[i])
    var raised = False
    try:
        _ = zstd_decompress_capped(Span(tr), 1 << 20)
    except:
        raised = True
    assert_true(raised)
    var junk = _pattern(64, 9, True)
    raised = False
    try:
        _ = zstd_decompress_capped(Span(junk), 1 << 20)
    except:
        raised = True
    assert_true(raised)


def check_names() raises:
    # ZSTD-005
    assert_true(is_zstd_encoding("zstd"))
    for i in range(1, 11):
        assert_true(is_zstd_encoding("zstdarrow" + String(i)))
    assert_true(not is_zstd_encoding("zstdarrow0"))
    assert_true(not is_zstd_encoding("zstdarrow11"))
    assert_true(not is_zstd_encoding("zstdarrow"))
    assert_true(not is_zstd_encoding("gzip"))
    assert_equal(zstd_level_for_encoding("zstdarrow7"), 7)
    assert_equal(zstd_level_for_encoding("zstd"), 3)


def main() raises:
    check_sizes()
    check_cap()
    check_bad()
    check_names()
    print("ok")
