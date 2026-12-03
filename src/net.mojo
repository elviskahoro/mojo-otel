"""Blocking TCP and TLS client connection (OTEL-NET-*).

Sockets come from libc through `external_call`. TLS comes from the OpenSSL
that ships in the Mojo conda environment, loaded at runtime with
`OwnedDLHandle`; there is no dependency on any Mojo TLS package.

Design follows `tamnd/mojo.httpx` (Apache-2.0): verification and hostname
checks are on by default and SNI is sent for names but not IP literals.
"""

from std.ffi import external_call, OwnedDLHandle
from std.memory import UnsafePointer, alloc
from std.os import getenv
from std.sys import CompilationTarget


comptime AF_INET = Int32(2)
comptime SOCK_STREAM = Int32(1)
comptime SOL_SOCKET_LINUX = Int32(1)
comptime SO_RCVTIMEO_LINUX = Int32(20)
comptime SO_SNDTIMEO_LINUX = Int32(21)
comptime SOL_SOCKET_MAC = Int32(0xFFFF)
comptime SO_RCVTIMEO_MAC = Int32(0x1006)
comptime SO_SNDTIMEO_MAC = Int32(0x1005)

comptime SSL_FILETYPE_PEM = Int32(1)
comptime SSL_VERIFY_PEER = Int32(1)
comptime SSL_CTRL_SET_TLSEXT_HOSTNAME = Int32(55)
comptime SSL_CTRL_SET_MIN_PROTO_VERSION = Int32(123)
comptime TLS1_2_VERSION = Int(0x0303)
comptime TLSEXT_NAMETYPE_host_name = Int(0)


struct NetError(Writable):
    var message: String

    def __init__(out self, message: String):
        self.message = message

    def write_to[W: Writer](self, mut writer: W):
        writer.write("NetError: ", self.message)


def _is_ip_literal(host: String) -> Bool:
    """True for dotted-quad IPv4 or anything containing ':' (IPv6)."""
    if host.find(":") >= 0:
        return True
    var parts = 0
    var digits = 0
    for b in host.as_bytes():
        if b == UInt8(ord(".")):
            if digits == 0:
                return False
            parts += 1
            digits = 0
        elif b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            digits += 1
        else:
            return False
    return parts == 3 and digits > 0


def _resolve_ipv4(host: String, port: Int) raises -> List[UInt8]:
    """Resolve `host` to a sockaddr_in via getaddrinfo (IPv4 only for now)."""
    var sa = List[UInt8](length=16, fill=0)
    # hints: ai_family = AF_INET, ai_socktype = SOCK_STREAM
    var hints = alloc[UInt8](48)
    for i in range(48):
        hints[i] = 0
    hints.bitcast[Int32]()[1] = AF_INET
    hints.bitcast[Int32]()[2] = SOCK_STREAM
    var res = alloc[Int](1)
    res[0] = 0
    var h = host
    var rc = external_call["getaddrinfo", Int32](
        h.as_c_string_slice().unsafe_ptr(),
        Int(0),
        hints,
        res,
    )
    if rc != 0 or res[0] == 0:
        hints.free()
        res.free()
        raise Error("dns: cannot resolve " + host)
    var ai = UnsafePointer[UInt8, MutAnyOrigin](unsafe_from_address=res[0])
    # struct addrinfo: addr pointer is at offset 24 on Linux x86_64/aarch64,
    # offset 32 on macOS (canonname and addr are swapped).
    comptime addr_off = 32 if CompilationTarget.is_macos() else 24
    var addr = UnsafePointer[UInt8, MutAnyOrigin](
        unsafe_from_address=ai.bitcast[Int]()[addr_off // 8]
    )
    for i in range(16):
        sa[i] = addr[i]
    sa[2] = UInt8((port >> 8) & 0xFF)
    sa[3] = UInt8(port & 0xFF)
    _ = external_call["freeaddrinfo", Int32](ai)
    hints.free()
    res.free()
    return sa^


def _parse_ipv4(host: String, port: Int) raises -> List[UInt8]:
    var sa = List[UInt8](length=16, fill=0)
    sa[0] = 2  # sin_family (Linux: u16 little endian, macOS: len, family)
    comptime if CompilationTarget.is_macos():
        sa[0] = 16
        sa[1] = 2
    sa[2] = UInt8((port >> 8) & 0xFF)
    sa[3] = UInt8(port & 0xFF)
    var idx = 0
    var cur = 0
    for b in host.as_bytes():
        if b == UInt8(ord(".")):
            sa[4 + idx] = UInt8(cur)
            idx += 1
            cur = 0
        else:
            cur = cur * 10 + Int(b - UInt8(ord("0")))
    sa[4 + idx] = UInt8(cur)
    return sa^


struct Conn(Movable):
    """One blocking connection, plain TCP or TLS."""

    var fd: Int32
    var tls: Bool
    var ssl: Int
    var ctx: Int
    var lib: OwnedDLHandle
    var crypto: OwnedDLHandle

    def __init__(
        out self,
        host: String,
        port: Int,
        use_tls: Bool = False,
        verify: Bool = True,
        ca_file: String = "",
        timeout_secs: Int = 10,
        alpn: String = "",
    ) raises:
        self.tls = use_tls
        self.ssl = 0
        self.ctx = 0
        var prefix = getenv("CONDA_PREFIX")
        var libdir = prefix + "/lib"
        var ext = ".dylib" if CompilationTarget.is_macos() else ".so"
        var sslname = libdir + "/libssl.3.dylib" if CompilationTarget.is_macos() else libdir + "/libssl.so.3"
        var cryptoname = libdir + "/libcrypto.3.dylib" if CompilationTarget.is_macos() else libdir + "/libcrypto.so.3"
        if use_tls:
            self.lib = OwnedDLHandle(sslname)
            self.crypto = OwnedDLHandle(cryptoname)
        else:
            # No TLS: keep a handle to libc so the field is always valid.
            self.lib = OwnedDLHandle()
            self.crypto = OwnedDLHandle()
        var sa = _parse_ipv4(host, port) if _is_ip_literal(host) else _resolve_ipv4(host, port)
        self.fd = external_call["socket", Int32](AF_INET, SOCK_STREAM, Int32(0))
        if self.fd < 0:
            raise Error("socket() failed")
        # Timeouts (struct timeval: tv_sec, tv_usec as two 64-bit ints).
        var tv = alloc[Int](2)
        tv[0] = timeout_secs
        tv[1] = 0
        comptime sol = SOL_SOCKET_MAC if CompilationTarget.is_macos() else SOL_SOCKET_LINUX
        comptime rcv = SO_RCVTIMEO_MAC if CompilationTarget.is_macos() else SO_RCVTIMEO_LINUX
        comptime snd = SO_SNDTIMEO_MAC if CompilationTarget.is_macos() else SO_SNDTIMEO_LINUX
        _ = external_call["setsockopt", Int32](self.fd, sol, rcv, tv, Int32(16))
        _ = external_call["setsockopt", Int32](self.fd, sol, snd, tv, Int32(16))
        tv.free()
        var rc = external_call["connect", Int32](
            self.fd, sa.unsafe_ptr(), Int32(16)
        )
        if rc != 0:
            _ = external_call["close", Int32](self.fd)
            raise Error("connect to " + host + ":" + String(port) + " failed")
        if use_tls:
            self._handshake(host, verify, ca_file, prefix, alpn)

    def _handshake(
        mut self,
        host: String,
        verify: Bool,
        ca_file: String,
        prefix: String,
        alpn: String = "",
    ) raises:
        var method = self.lib.call["TLS_client_method", Int]()
        self.ctx = self.lib.call["SSL_CTX_new", Int](method)
        if self.ctx == 0:
            raise Error("tls: SSL_CTX_new failed")
        _ = self.lib.call["SSL_CTX_ctrl", Int](
            self.ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, Int(0)
        )
        if verify:
            var loaded = False
            if ca_file.byte_length() > 0:
                var f = ca_file
                loaded = (
                    self.lib.call["SSL_CTX_load_verify_locations", Int32](
                        self.ctx, f.as_c_string_slice().unsafe_ptr(), Int(0)
                    )
                    == 1
                )
                if not loaded:
                    raise Error("tls: cannot load CA file " + ca_file)
            else:
                var env_file = getenv("SSL_CERT_FILE")
                var candidates = List[String]()
                if env_file.byte_length() > 0:
                    candidates.append(env_file)
                candidates.append(prefix + "/ssl/cacert.pem")
                candidates.append("/etc/ssl/certs/ca-certificates.crt")
                candidates.append("/etc/pki/tls/certs/ca-bundle.crt")
                candidates.append("/etc/ssl/cert.pem")
                for c in candidates:
                    var cc = c
                    if (
                        self.lib.call["SSL_CTX_load_verify_locations", Int32](
                            self.ctx, cc.as_c_string_slice().unsafe_ptr(), Int(0)
                        )
                        == 1
                    ):
                        loaded = True
                        break
                if not loaded:
                    _ = self.lib.call["SSL_CTX_set_default_verify_paths", Int32](
                        self.ctx
                    )
            self.lib.call["SSL_CTX_set_verify", NoneType](
                self.ctx, SSL_VERIFY_PEER, Int(0)
            )
        if alpn.byte_length() > 0:
            # ALPN wire format: one length-prefixed protocol name.
            var proto = List[UInt8]()
            proto.append(UInt8(alpn.byte_length()))
            for b in alpn.as_bytes():
                proto.append(b)
            var arc = self.lib.call["SSL_CTX_set_alpn_protos", Int32](
                self.ctx, proto.unsafe_ptr(), Int32(len(proto))
            )
            if arc != 0:
                raise Error("tls: SSL_CTX_set_alpn_protos failed")
        self.ssl = self.lib.call["SSL_new", Int](self.ctx)
        if self.ssl == 0:
            raise Error("tls: SSL_new failed")
        _ = self.lib.call["SSL_set_fd", Int32](self.ssl, self.fd)
        var h = host
        if not _is_ip_literal(host):
            _ = self.lib.call["SSL_ctrl", Int](
                self.ssl,
                SSL_CTRL_SET_TLSEXT_HOSTNAME,
                TLSEXT_NAMETYPE_host_name,
                h.as_c_string_slice().unsafe_ptr(),
            )
        if verify:
            if _is_ip_literal(host):
                _ = self.lib.call["X509_VERIFY_PARAM_set1_ip_asc", Int32](
                    self.lib.call["SSL_get0_param", Int](self.ssl),
                    h.as_c_string_slice().unsafe_ptr(),
                )
            else:
                _ = self.lib.call["SSL_set1_host", Int32](
                    self.ssl, h.as_c_string_slice().unsafe_ptr()
                )
        var rc = self.lib.call["SSL_connect", Int32](self.ssl)
        if rc != 1:
            var verr = self.lib.call["SSL_get_verify_result", Int](self.ssl)
            raise Error(
                "tls: handshake with " + host + " failed (verify result "
                + String(verr) + ")"
            )
        if alpn.byte_length() > 0:
            var sel = alloc[Int](2)  # [0] = pointer, [1] = length
            sel[0] = 0
            sel[1] = 0
            self.lib.call["SSL_get0_alpn_selected", NoneType](
                self.ssl, sel, sel + 1
            )
            var ok = sel[0] != 0 and sel[1] == alpn.byte_length()
            if ok:
                var p = UnsafePointer[UInt8, MutAnyOrigin](unsafe_from_address=sel[0])
                var ab = alpn.as_bytes()
                for i in range(len(ab)):
                    if p[i] != ab[i]:
                        ok = False
            sel.free()
            if not ok:
                raise Error("tls: peer did not negotiate ALPN " + alpn)

    def send_all(mut self, data: Span[UInt8, _]) raises:
        var off = 0
        var n = len(data)
        while off < n:
            var w: Int
            if self.tls:
                w = Int(
                    self.lib.call["SSL_write", Int32](
                        self.ssl, data.unsafe_ptr() + off, Int32(n - off)
                    )
                )
            else:
                w = external_call["send", Int](
                    self.fd, data.unsafe_ptr() + off, n - off, Int32(0)
                )
            if w <= 0:
                raise Error("send failed")
            off += w

    def recv_some[o: MutOrigin](mut self, buf: UnsafePointer[UInt8, o], cap: Int) raises -> Int:
        """Read up to `cap` bytes. Returns 0 at end of stream."""
        if self.tls:
            var r = Int(
                self.lib.call["SSL_read", Int32](self.ssl, buf, Int32(cap))
            )
            if r <= 0:
                # 0 = closed, <0 = error or timeout; treat clean close as EOF.
                var err = Int(self.lib.call["SSL_get_error", Int32](self.ssl, Int32(r)))
                if err == 6 or err == 5:  # ZERO_RETURN / SYSCALL (peer closed)
                    return 0
                raise Error("tls: read failed (error " + String(err) + ")")
            return r
        var r = external_call["recv", Int](self.fd, buf, cap, Int32(0))
        if r < 0:
            raise Error("recv failed or timed out")
        return r

    def close(mut self):
        if self.fd >= 0:
            if self.tls and self.ssl != 0:
                try:
                    _ = self.lib.call["SSL_shutdown", Int32](self.ssl)
                    self.lib.call["SSL_free", NoneType](self.ssl)
                    self.lib.call["SSL_CTX_free", NoneType](self.ctx)
                except:
                    pass
                self.ssl = 0
            _ = external_call["close", Int32](self.fd)
            self.fd = -1
