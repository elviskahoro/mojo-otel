"""TLS server side with the OpenSSL that ships in the Mojo conda env (SRV-020..).

`TlsCtx` owns an `SSL_CTX` (cert chain + key from PEM files) whose ALPN
selection callback picks `h2` and/or `http/1.1` from the client's list
according to `alpn_mask` (ALPN_H2 | ALPN_HTTP1). Handshake, read and write
are driven non-blocking by `ConnIO` (SSL_get_error WANT_READ/WANT_WRITE).
"""

from std.ffi import OwnedDLHandle
from std.os import getenv
from std.sys import CompilationTarget

from mojo_otel.mem import byte_at, cstr, poke_byte, poke_int

comptime ALPN_H2 = 1
comptime ALPN_HTTP1 = 2

comptime _SSL_FILETYPE_PEM = Int32(1)
comptime _SSL_CTRL_MODE = Int32(33)
comptime _SSL_CTRL_SET_MIN_PROTO_VERSION = Int32(123)


def ssl_lib_path() -> String:
    var libdir = getenv("CONDA_PREFIX") + "/lib"
    comptime if CompilationTarget.is_macos():
        return libdir + "/libssl.3.dylib"
    else:
        return libdir + "/libssl.so.3"


def _alpn_select(
    ssl: Int, outp: Int, outlen: Int, inp: Int, inlen: Int, arg: Int
) -> Int32:
    """ALPN callback: prefer h2, then http/1.1, among those allowed by `arg`."""
    var h2_at = -1
    var h1_at = -1
    var i = 0
    while i < inlen:
        var l = Int(byte_at(inp, i))
        if i + 1 + l > inlen:
            break
        if l == 2 and byte_at(inp, i + 1) == 104 and byte_at(inp, i + 2) == 50:
            h2_at = i
        elif l == 8:
            var same = True
            var want = "http/1.1".as_bytes()
            for k in range(8):
                if byte_at(inp, i + 1 + k) != want[k]:
                    same = False
            if same:
                h1_at = i
        i += 1 + l
    var at = -1
    if (arg & ALPN_H2) != 0 and h2_at >= 0:
        at = h2_at
    elif (arg & ALPN_HTTP1) != 0 and h1_at >= 0:
        at = h1_at
    if at < 0:
        return Int32(3)  # SSL_TLSEXT_ERR_NOACK: continue without ALPN
    poke_int(outp, inp + at + 1)  # points into the client's list (stays valid)
    poke_byte(outlen, 0, byte_at(inp, at))
    return Int32(0)


struct TlsCtx(Movable):
    var enabled: Bool
    var lib: OwnedDLHandle
    var ctx: Int

    def __init__(out self) raises:
        self.enabled = False
        self.lib = OwnedDLHandle()
        self.ctx = 0

    def __init__(
        out self,
        cert_file: String,
        key_file: String,
        alpn_mask: Int = ALPN_H2 | ALPN_HTTP1,
    ) raises:
        self.enabled = True
        self.lib = OwnedDLHandle(ssl_lib_path())
        var method = self.lib.call["TLS_server_method", Int]()
        self.ctx = self.lib.call["SSL_CTX_new", Int](method)
        if self.ctx == 0:
            raise Error("tls: SSL_CTX_new failed")
        _ = self.lib.call["SSL_CTX_ctrl", Int](
            self.ctx, _SSL_CTRL_SET_MIN_PROTO_VERSION, Int(0x0303), Int(0)
        )
        # SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER
        _ = self.lib.call["SSL_CTX_ctrl", Int](self.ctx, _SSL_CTRL_MODE, Int(3), Int(0))
        var cf = cert_file
        var kf = key_file
        var r1 = self.lib.call["SSL_CTX_use_certificate_chain_file", Int32](
            self.ctx, cstr(cf)
        )
        var r2 = self.lib.call["SSL_CTX_use_PrivateKey_file", Int32](
            self.ctx, cstr(kf), _SSL_FILETYPE_PEM
        )
        _ = cf.byte_length()  # keepalive
        _ = kf.byte_length()
        if r1 != 1:
            raise Error("tls: cannot load certificate " + cert_file)
        if r2 != 1:
            raise Error("tls: cannot load private key " + key_file)
        if self.lib.call["SSL_CTX_check_private_key", Int32](self.ctx) != 1:
            raise Error("tls: key does not match certificate")
        self.lib.call["SSL_CTX_set_alpn_select_cb", NoneType](
            self.ctx, _alpn_select, alpn_mask
        )

    def close(mut self):
        if self.enabled and self.ctx != 0:
            self.lib.call["SSL_CTX_free", NoneType](self.ctx)
            self.ctx = 0
