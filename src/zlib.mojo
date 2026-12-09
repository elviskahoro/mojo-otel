"""gzip via the system zlib (ZLIB-*), loaded at runtime from `$CONDA_PREFIX/lib`.

`z_stream` is 112 bytes on 64-bit Linux and macOS (LP64: uLong is 8 bytes):
next_in@0 avail_in@8 total_in@16 next_out@24 avail_out@32 total_out@40 msg@48
state@56 zalloc@64 zfree@72 opaque@80 data_type@88 adler@96 reserved@104.
"""

from std.ffi import OwnedDLHandle, external_call
from std.os import getenv
from std.sys import CompilationTarget

from mojo_otel.mem import Buf

comptime _STREAM_SIZE = 112
comptime _Z_OK = 0
comptime _Z_STREAM_END = 1
comptime _Z_BUF_ERROR = -5
comptime _Z_FINISH = 4
comptime _Z_NO_FLUSH = 0
comptime _CHUNK = 65536


def _append_mem(mut dst: List[UInt8], src: Int, n: Int):
    """Append `n` bytes at address `src` (one memcpy; BENCH-055: was a
    per-byte `append` loop, ~6% of the receive path with gzip bodies)."""
    if n <= 0:
        return
    var old = len(dst)
    dst.resize(old + n, 0)
    _ = external_call["memcpy", Int](Int(dst.unsafe_ptr()) + old, src, n)


def _open_zlib() raises -> OwnedDLHandle:
    var libdir = getenv("CONDA_PREFIX") + "/lib"
    var name = (
        libdir
        + "/libz.1.dylib" if CompilationTarget.is_macos() else libdir
        + "/libz.so.1"
    )
    # Mojo's own libLLVMSupport statically exports a different zlib; without
    # RTLD_DEEPBIND libz's internal calls (deflateInit_ -> deflateInit2_)
    # bind to it and the deflate state is corrupt (Z_STREAM_ERROR).
    comptime if CompilationTarget.is_linux():
        return OwnedDLHandle(name, 2 | 8)  # RTLD_NOW | RTLD_DEEPBIND
    return OwnedDLHandle(name)


def _crc32(z: OwnedDLHandle, data: Span[UInt8, _]) -> Int:
    var crc = 0
    var off = 0
    var n = len(data)
    while off < n:
        var m = n - off
        if m > (1 << 28):
            m = 1 << 28
        crc = z.call["crc32", Int](crc, Int(data.unsafe_ptr()) + off, Int32(m))
        _ = data.unsafe_ptr()  # keepalive
        off += m
    return crc


def gzip_compress(data: Span[UInt8, _], level: Int = 6) raises -> List[UInt8]:
    """Compress to a gzip stream (RFC 1952).

    We deflate with the 4-arg `deflateInit_` (zlib wrapper) because the 8-arg
    `deflateInit2_` call through `OwnedDLHandle.call` was not reliable, and
    re-wrap: gzip header + raw deflate
    body (zlib header and Adler-32 stripped) + CRC-32 + ISIZE. The result is
    byte-identical to zlib's own windowBits=31 output.
    """
    var z = _open_zlib()
    var strm = Buf(_STREAM_SIZE)
    var ver = String("1.2.11")
    var rc = z.call["deflateInit_", Int32](
        strm.addr(),
        Int32(level),
        Int(ver.as_c_string_span().ptr()),
        Int32(_STREAM_SIZE),
    )
    _ = ver.byte_length()
    if rc != _Z_OK:
        raise Error("zlib: deflateInit failed " + String(Int(rc)))
    var body = List[UInt8]()
    var chunk = Buf(_CHUNK)
    var n = len(data)
    strm.set_int(0, Int(data.unsafe_ptr()))
    strm.set_i32(8, n)
    while True:
        strm.set_int(24, chunk.addr())
        strm.set_i32(32, _CHUNK)
        var r = Int(z.call["deflate", Int32](strm.addr(), Int32(_Z_FINISH)))
        _ = data.unsafe_ptr()  # keepalive: zlib reads the input during the call
        var produced = _CHUNK - strm.get_i32(32)
        _append_mem(body, chunk.addr(), produced)
        if r == _Z_STREAM_END:
            break
        if r != _Z_OK and r != _Z_BUF_ERROR:
            _ = z.call["deflateEnd", Int32](strm.addr())
            raise Error("zlib: deflate failed " + String(r))
    _ = z.call["deflateEnd", Int32](strm.addr())
    if len(body) < 6:
        raise Error("zlib: short deflate output")
    var crc = _crc32(z, data)
    var out = List[UInt8](capacity=len(body) + 12)
    out.append(0x1F)
    out.append(0x8B)
    out.append(8)
    for _ in range(5):
        out.append(0)  # flags, mtime
    out.append(UInt8(2 if level == 9 else (4 if level == 1 else 0)))  # xfl
    out.append(3)  # OS = Unix
    _append_mem(out, Int(body.unsafe_ptr()) + 2, len(body) - 6)
    _ = body[0]  # keepalive: `body` must outlive the memcpy that reads it
    for k in range(4):
        out.append(UInt8((crc >> (8 * k)) & 0xFF))
    for k in range(4):
        out.append(UInt8((n >> (8 * k)) & 0xFF))
    return out^


def gzip_decompress(data: Span[UInt8, _], max_out: Int) raises -> List[UInt8]:
    """Decompress a gzip stream; raises if output would exceed `max_out`."""
    var z = _open_zlib()
    var strm = Buf(_STREAM_SIZE)
    var ver = String("1.2.11")
    var rc = z.call["inflateInit2_", Int32](
        strm.addr(), Int32(31), Int(ver.as_c_string_span().ptr()), Int32(_STREAM_SIZE)
    )
    _ = ver.byte_length()
    if rc != _Z_OK:
        raise Error("zlib: inflateInit2 failed " + String(Int(rc)))
    var out = List[UInt8]()
    var chunk = Buf(_CHUNK)
    strm.set_int(0, Int(data.unsafe_ptr()))
    strm.set_i32(8, len(data))
    while True:
        strm.set_int(24, chunk.addr())
        strm.set_i32(32, _CHUNK)
        var r = Int(z.call["inflate", Int32](strm.addr(), Int32(_Z_NO_FLUSH)))
        _ = data.unsafe_ptr()
        var produced = _CHUNK - strm.get_i32(32)
        if len(out) + produced > max_out:
            _ = z.call["inflateEnd", Int32](strm.addr())
            raise Error("zlib: decompressed size exceeds limit")
        _append_mem(out, chunk.addr(), produced)
        if r == _Z_STREAM_END:
            break
        if r == _Z_BUF_ERROR and produced == 0:
            _ = z.call["inflateEnd", Int32](strm.addr())
            raise Error("zlib: truncated gzip input")
        if r != _Z_OK and r != _Z_BUF_ERROR:
            _ = z.call["inflateEnd", Int32](strm.addr())
            raise Error("zlib: inflate failed " + String(r))
    _ = z.call["inflateEnd", Int32](strm.addr())
    return out^
