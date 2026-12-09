"""Zstandard decompression through the system libzstd (OTAP-DEC-*), loaded at
runtime from `$CONDA_PREFIX/lib`; used for ZSTD-compressed Arrow IPC bodies
(the Go otelarrow exporter compresses its record batches by default)."""

from std.ffi import OwnedDLHandle
from std.os import getenv
from std.sys import CompilationTarget

from mojo_otel.mem import Buf

# SEC-010: hard cap on one decompressed Arrow buffer (was 1 GiB: a ~32 KiB RLE
# zstd frame could demand that from a 4 MiB request). The reader also keeps a
# cumulative per-batch budget (MAX_BATCH_OUT).
comptime MAX_OUT = 64 << 20
comptime MAX_BATCH_OUT = 256 << 20


def zstd_decompress(
    src: List[UInt8], start: Int, n: Int, out_len: Int
) raises -> List[UInt8]:
    """Decompress src[start:start+n], which must expand to exactly `out_len`
    bytes."""
    if out_len < 0 or out_len > MAX_OUT or start < 0 or n < 0 or start + n > len(src):
        raise Error("zstd: bad sizes")
    var libdir = getenv("CONDA_PREFIX") + "/lib"
    var name = (
        libdir
        + "/libzstd.1.dylib" if CompilationTarget.is_macos() else libdir
        + "/libzstd.so.1"
    )
    var z = OwnedDLHandle(name)
    var inb = Buf(n if n > 0 else 1)
    for i in range(n):
        inb.set(i, src[start + i])
    var outb = Buf(out_len if out_len > 0 else 1)
    var rc = z.call["ZSTD_decompress", Int](outb.addr(), out_len, inb.addr(), n)
    _ = inb.n
    _ = outb.n
    var is_err = z.call["ZSTD_isError", Int32](rc)
    if is_err != 0 or rc != out_len:
        raise Error("zstd: corrupt compressed buffer")
    var out = List[UInt8](capacity=out_len)
    for i in range(out_len):
        out.append(outb.get(i))
    return out^
