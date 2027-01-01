"""Blocking TCP and TLS client connection (OTEL-NET-*).

Sockets come from libc through `external_call`. TLS comes from the OpenSSL
that ships in the Mojo conda environment, loaded at runtime with
`OwnedDLHandle`; there is no dependency on any Mojo TLS package.

Design follows `tamnd/mojo.httpx` (Apache-2.0): verification and hostname
checks are on by default and SNI is sent for names but not IP literals.
"""

from std.ffi import external_call, OwnedDLHandle
from std.os import getenv
from std.sys import CompilationTarget

from mojo_otel.mem import Buf, cstr, byte_at, peek_int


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
    if Bool(host.find(":")):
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
    # hints: ai_family = AF_INET (offset 4), ai_socktype = SOCK_STREAM (offset 8)
    var hints = Buf(48)
    hints.set_i32(4, Int(AF_INET))
    hints.set_i32(8, Int(SOCK_STREAM))
    var res = Buf(8)
    var h = host
    var rc = external_call["getaddrinfo", Int32](
        cstr(h), Int(0), hints.addr(), res.addr()
    )
    _ = hints.get(0)  # keepalive: C reads hints during the call
    _ = h.byte_length()  # keepalive: C reads the host string
    var ai = res.get_int(0)
    if rc != 0 or ai == 0:
        raise Error("dns: cannot resolve " + host)
    # struct addrinfo: addr pointer is at offset 24 on Linux x86_64/aarch64,
    # offset 32 on macOS (canonname and addr are swapped).
    comptime addr_off = 32 if CompilationTarget.is_macos() else 24
    var addr = peek_int(ai + addr_off)
    for i in range(16):
        sa[i] = byte_at(addr, i)
    sa[2] = UInt8((port >> 8) & 0xFF)
    sa[3] = UInt8(port & 0xFF)
    _ = external_call["freeaddrinfo", Int32](ai)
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
    """One blocking connection, plain TCP or TLS.

    `negotiated_alpn` is the protocol the peer selected when an ALPN
    preference list was offered (`alpn_list`, issue #99); "" when no ALPN
    list was offered, the connection is plaintext, or the peer selected
    none. The legacy single `alpn` remains strict: the peer must
    negotiate exactly it or the handshake fails.
    """

    var fd: Int32
    var tls: Bool
    var ssl: Int
    var ctx: Int
    var lib: OwnedDLHandle
    var crypto: OwnedDLHandle
    var negotiated_alpn: String

    def __init__(
        out self,
        host: String,
        port: Int,
        use_tls: Bool = False,
        verify: Bool = True,
        ca_file: String = "",
        timeout_secs: Int = 10,
        alpn: String = "",
        alpn_list: String = "",
    ) raises:
        self.tls = use_tls
        self.ssl = 0
        self.ctx = 0
        self.negotiated_alpn = ""
        # Writing to a connection the peer closed (stale keep-alive) must
        # fail with EPIPE, not kill the process with SIGPIPE.
        _ = external_call["signal", Int](Int(13), Int(1))  # SIGPIPE, SIG_IGN
        var prefix = getenv("CONDA_PREFIX")
        var libdir = prefix + "/lib"
        var sslname = (
            libdir
            + "/libssl.3.dylib" if CompilationTarget.is_macos() else libdir
            + "/libssl.so.3"
        )
        var cryptoname = (
            libdir
            + "/libcrypto.3.dylib" if CompilationTarget.is_macos() else libdir
            + "/libcrypto.so.3"
        )
        if use_tls:
            self.lib = OwnedDLHandle(sslname)
            self.crypto = OwnedDLHandle(cryptoname)
        else:
            # No TLS: keep a handle to libc so the field is always valid.
            self.lib = OwnedDLHandle()
            self.crypto = OwnedDLHandle()
        var sa = _parse_ipv4(host, port) if _is_ip_literal(host) else _resolve_ipv4(
            host, port
        )
        self.fd = external_call["socket", Int32](AF_INET, SOCK_STREAM, Int32(0))
        if self.fd < 0:
            raise Error("socket() failed")
        # Timeouts (struct timeval: tv_sec, tv_usec as two 64-bit ints).
        var tv = Buf(16)
        tv.set_int(0, timeout_secs)
        comptime sol = SOL_SOCKET_MAC if CompilationTarget.is_macos() else SOL_SOCKET_LINUX
        comptime rcv = SO_RCVTIMEO_MAC if CompilationTarget.is_macos() else SO_RCVTIMEO_LINUX
        comptime snd = SO_SNDTIMEO_MAC if CompilationTarget.is_macos() else SO_SNDTIMEO_LINUX
        _ = external_call["setsockopt", Int32](self.fd, sol, rcv, tv.addr(), Int32(16))
        _ = external_call["setsockopt", Int32](self.fd, sol, snd, tv.addr(), Int32(16))
        _ = tv.get(0)  # keepalive
        var rc = external_call["connect", Int32](
            self.fd, Int(sa.unsafe_ptr()), Int32(16)
        )
        _ = sa[0]  # keepalive: C reads the sockaddr during the call
        if rc != 0:
            _ = external_call["close", Int32](self.fd)
            raise Error("connect to " + host + ":" + String(port) + " failed")
        if use_tls:
            self._handshake(host, verify, ca_file, prefix, alpn, alpn_list)

    def _handshake(
        mut self,
        host: String,
        verify: Bool,
        ca_file: String,
        prefix: String,
        alpn: String = "",
        alpn_list: String = "",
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
                        self.ctx, cstr(f), Int(0)
                    )
                    == 1
                )
                _ = f.byte_length()  # keepalive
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
                    var okc = (
                        self.lib.call["SSL_CTX_load_verify_locations", Int32](
                            self.ctx, cstr(cc), Int(0)
                        )
                        == 1
                    )
                    _ = cc.byte_length()  # keepalive
                    if okc:
                        loaded = True
                        break
                if not loaded:
                    _ = self.lib.call["SSL_CTX_set_default_verify_paths", Int32](
                        self.ctx
                    )
            self.lib.call["SSL_CTX_set_verify", NoneType](
                self.ctx, SSL_VERIFY_PEER, Int(0)
            )
        var offer = alpn_list if alpn_list.byte_length() > 0 else alpn
        if offer.byte_length() > 0:
            # ALPN wire format: length-prefixed protocol names in
            # preference order (`alpn_list` is comma-separated).
            var proto = List[UInt8]()
            for part in offer.split(","):
                var name = String(part.strip())
                if name.byte_length() == 0:
                    continue
                proto.append(UInt8(name.byte_length()))
                for b in name.as_bytes():
                    proto.append(b)
            var arc = self.lib.call["SSL_CTX_set_alpn_protos", Int32](
                self.ctx, Int(proto.unsafe_ptr()), Int32(len(proto))
            )
            _ = proto[0]  # keepalive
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
                cstr(h),
            )
        if verify:
            if _is_ip_literal(host):
                _ = self.lib.call["X509_VERIFY_PARAM_set1_ip_asc", Int32](
                    self.lib.call["SSL_get0_param", Int](self.ssl),
                    cstr(h),
                )
            else:
                _ = self.lib.call["SSL_set1_host", Int32](self.ssl, cstr(h))
        _ = h.byte_length()  # keepalive: C copies the host during the calls above
        var rc = self.lib.call["SSL_connect", Int32](self.ssl)
        if rc != 1:
            var verr = self.lib.call["SSL_get_verify_result", Int](self.ssl)
            raise Error(
                "tls: handshake with "
                + host
                + " failed (verify result "
                + String(verr)
                + ")"
            )
        if offer.byte_length() > 0:
            var sel = Buf(16)  # [0..8) = pointer, [8..16) = length
            self.lib.call["SSL_get0_alpn_selected", NoneType](
                self.ssl, sel.addr(), sel.addr() + 8
            )
            var sp = sel.get_int(0)
            var nsel = sel.get_int(8)
            var negotiated = String()
            if sp != 0 and nsel > 0:
                var nb = List[UInt8](capacity=nsel)
                for i in range(nsel):
                    nb.append(byte_at(sp, i))
                negotiated = String(from_utf8_lossy=Span(nb))
            self.negotiated_alpn = negotiated
            if alpn_list.byte_length() == 0:
                # Legacy single-protocol mode: exact match or fail.
                if negotiated != alpn:
                    raise Error("tls: peer did not negotiate ALPN " + alpn)
            # List mode never raises here: "" means the peer selected no
            # ALPN protocol (callers fall back to HTTP/1.1 semantics).

    def upgrade_tls(
        mut self,
        host: String,
        verify: Bool = True,
        ca_file: String = "",
        alpn: String = "",
        alpn_list: String = "",
    ) raises:
        """Start TLS on an already connected plain socket (CONNECT tunnel)."""
        if self.tls:
            return
        var prefix = getenv("CONDA_PREFIX")
        var libdir = prefix + "/lib"
        var sslname = (
            libdir
            + "/libssl.3.dylib" if CompilationTarget.is_macos() else libdir
            + "/libssl.so.3"
        )
        var cryptoname = (
            libdir
            + "/libcrypto.3.dylib" if CompilationTarget.is_macos() else libdir
            + "/libcrypto.so.3"
        )
        self.lib = OwnedDLHandle(sslname)
        self.crypto = OwnedDLHandle(cryptoname)
        self.tls = True
        self._handshake(host, verify, ca_file, prefix, alpn, alpn_list)

    def send_all(mut self, data: Span[UInt8, _]) raises:
        var off = 0
        var n = len(data)
        while off < n:
            var w: Int
            if self.tls:
                w = Int(
                    self.lib.call["SSL_write", Int32](
                        self.ssl, Int(data.unsafe_ptr()) + off, Int32(n - off)
                    )
                )
            else:
                w = external_call["send", Int](
                    self.fd, Int(data.unsafe_ptr()) + off, n - off, Int32(0)
                )
            if w <= 0:
                raise Error("send failed")
            off += w

    def recv_some(mut self, buf: Int, cap: Int) raises -> Int:
        """Read up to `cap` bytes. Returns 0 at end of stream."""
        if self.tls:
            var r = Int(self.lib.call["SSL_read", Int32](self.ssl, buf, Int32(cap)))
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
                _ = self.lib.call["SSL_shutdown", Int32](self.ssl)
                self.lib.call["SSL_free", NoneType](self.ssl)
                self.lib.call["SSL_CTX_free", NoneType](self.ctx)
                self.ssl = 0
            _ = external_call["close", Int32](self.fd)
            self.fd = -1
