"""Zstandard frames for gRPC message compression (ZSTD-*), through the system
libzstd loaded at runtime from `$CONDA_PREFIX/lib`.

The Go otelarrow exporter/receiver (`internal/otelarrow/compression/zstd`,
klauspost) compresses every gRPC message as one self-contained zstd frame
(no dictionary, no stream state kept across messages) under the gRPC
encodings `zstd` and `zstdarrow1`..`zstdarrow10` (the digit is the encoder
level; a decoder does not care).

`zstd_compress` is one-shot (memory: input + `ZSTD_compressBound`).
`zstd_decompress` is streaming with a hard output cap, so a frame whose header
does not declare its size (Go's writer never does) or lies about it cannot
allocate more than `max_out` bytes (zip-bomb safe).
"""

from std.ffi import OwnedDLHandle
from std.os import getenv
from std.sys import CompilationTarget

from mojo_otel.mem import Buf

comptime _CHUNK = 65536
comptime ZSTD_MIN_LEVEL = 1
comptime ZSTD_MAX_LEVEL = 19


def _open_zstd() raises -> OwnedDLHandle:
    var libdir = getenv("CONDA_PREFIX") + "/lib"
    var name = (
        libdir
        + "/libzstd.1.dylib" if CompilationTarget.is_macos() else libdir
        + "/libzstd.so.1"
    )
    return OwnedDLHandle(name)


def zstd_level_for_encoding(enc: String) -> Int:
    """Level implied by a gRPC encoding name: `zstdarrowN` -> N (Go maps 1..10
    onto its four speed tiers; we pass N to libzstd), plain `zstd` -> 3."""
    if enc.startswith("zstdarrow"):
        try:
            return Int(enc[byte=9:])
        except:
            return 3
    return 3


def is_zstd_encoding(enc: String) -> Bool:
    """True for `zstd` and `zstdarrow1`..`zstdarrow10` (exact names)."""
    if enc == "zstd":
        return True
    if not enc.startswith("zstdarrow"):
        return False
    try:
        var n = Int(enc[byte=9:])
        return n >= 1 and n <= 10 and String(n) == String(enc[byte=9:])
    except:
        return False


def zstd_compress(data: Span[UInt8, _], level: Int = 3) raises -> List[UInt8]:
    """Compress to one standalone zstd frame (content size recorded)."""
    var lv = level
    if lv < ZSTD_MIN_LEVEL:
        lv = ZSTD_MIN_LEVEL
    if lv > ZSTD_MAX_LEVEL:
        lv = ZSTD_MAX_LEVEL
    var z = _open_zstd()
    var n = len(data)
    var bound = z.call["ZSTD_compressBound", Int](n)
    var outb = Buf(bound if bound > 0 else 1)
    var rc = z.call["ZSTD_compress", Int](
        outb.addr(), bound, Int(data.unsafe_ptr()), n, Int32(lv)
    )
    _ = data.unsafe_ptr()  # keepalive
    _ = outb.n
    if z.call["ZSTD_isError", Int32](rc) != 0:
        raise Error("zstd: compress failed")
    var out = List[UInt8](capacity=rc)
    for i in range(rc):
        out.append(outb.get(i))
    return out^


def zstd_decompress_capped(data: Span[UInt8, _], max_out: Int) raises -> List[UInt8]:
    """Decompress one frame (bytes after its end are ignored); raises if the output would
    exceed `max_out` (message starts with "zstd: decompressed size exceeds
    limit") or the input is truncated/corrupt. Empty input gives empty output
    (Go's compressor emits no bytes for an empty message)."""
    var out = List[UInt8]()
    var n = len(data)
    if n == 0:
        return out^
    var z = _open_zstd()
    var dctx = z.call["ZSTD_createDCtx", Int]()
    if dctx == 0:
        raise Error("zstd: cannot create context")
    var chunk = Buf(_CHUNK)
    var ob = Buf(24)  # ZSTD_outBuffer {dst,size,pos}
    var ib = Buf(24)  # ZSTD_inBuffer  {src,size,pos}
    ib.set_int(0, Int(data.unsafe_ptr()))
    ib.set_int(8, n)
    while True:
        ob.set_int(0, chunk.addr())
        ob.set_int(8, _CHUNK)
        ob.set_int(16, 0)
        var last = z.call["ZSTD_decompressStream", Int](dctx, ob.addr(), ib.addr())
        _ = data.unsafe_ptr()  # keepalive
        if z.call["ZSTD_isError", Int32](last) != 0:
            _ = z.call["ZSTD_freeDCtx", Int](dctx)
            raise Error("zstd: corrupt compressed buffer")
        var produced = ob.get_int(16)
        if len(out) + produced > max_out:
            _ = z.call["ZSTD_freeDCtx", Int](dctx)
            raise Error("zstd: decompressed size exceeds limit")
        for i in range(produced):
            out.append(chunk.get(i))
        if last == 0:
            break
        # No progress with all input consumed: the frame is cut short.
        if ib.get_int(16) == n and produced == 0:
            _ = z.call["ZSTD_freeDCtx", Int](dctx)
            raise Error("zstd: truncated frame")
    _ = z.call["ZSTD_freeDCtx", Int](dctx)
    return out^
