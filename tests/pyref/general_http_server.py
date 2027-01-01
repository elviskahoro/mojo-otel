"""Raw HTTP/1.1 test server for the general client (issue #99).

Usage: general_http_server.py PORT PREFIX [--tls CERT KEY]

Endpoints (body is echoed as "<method>|<body>|auth=<value|->" unless noted):
  /echo            200 echo
  /echochunked     200, replies with the dechunked request body
  /r301 /r302 /r303 /r307 /r308   redirect to /echo
  /loop            302 to /loop
  /chunked         200 chunked ("hello", " ", "world") + X-Trailer: done
  /drip            200 chunked SSE-shaped events, flushed with delays
  /big             200, 68 MiB body (above the legacy 64 MiB cap)
  /info            100-continue head, then 200 echo
  /flaky           503 first hit, 200 echo after
  /toportPORT      302 to http://127.0.0.1:PORT/echo (cross-origin)
Counts hits per path in PREFIX.<path>.count files; appends one line per
request ("METHOD path te=<0|1>") to PREFIX.requests.
_keep-alive: multiple requests per connection are handled in a loop.
"""
import gzip
import socket
import ssl
import sys
import threading
import time

PORT = int(sys.argv[1])
PREFIX = sys.argv[2]
counts = {}
lock = threading.Lock()


def _zstd_decompress(data):
    try:
        from compression import zstd
        return zstd.decompress(data)
    except ImportError:
        pass
    import ctypes
    import glob
    import os
    lib = None
    for cand in sorted(glob.glob(os.path.join(os.environ.get("CONDA_PREFIX", ""), "lib", "libzstd.so*"))
                       + glob.glob("/usr/lib/*/libzstd.so*") + ["libzstd.so.1"]):
        try:
            lib = ctypes.CDLL(cand)
            break
        except OSError:
            continue
    assert lib is not None, "libzstd not found"
    size = lib.ZSTD_getFrameContentSize(data, len(data))
    assert size != (1 << 64) - 1 and size != (1 << 64) - 2, "zstd frame size unknown"
    out = ctypes.create_string_buffer(size)
    n = lib.ZSTD_decompress(out, size, data, len(data))
    assert not lib.ZSTD_isError(n), "zstd decompress failed"
    return out.raw[:n]


def bump(path):
    with lock:
        counts[path] = counts.get(path, 0) + 1
        n = counts[path]
    with open("%s.%s.count" % (PREFIX, path.strip("/").replace("/", "_") or "root"), "w") as f:
        f.write(str(n))
    return n


def read_request(f):
    line = f.readline()
    if not line:
        return None
    parts = line.decode("latin1").strip().split(" ")
    method, path = parts[0], parts[1]
    headers = {}
    while True:
        l = f.readline()
        if l in (b"\r\n", b"\n", b""):
            break
        k, _, v = l.decode("latin1").partition(":")
        headers[k.strip().lower()] = v.strip()
    body = b""
    if headers.get("transfer-encoding") == "chunked":
        while True:
            size = int(f.readline().strip() or b"0", 16)
            if size == 0:
                while f.readline() not in (b"\r\n", b"\n", b""):
                    pass
                break
            body += f.read(size)
            f.read(2)
    elif "content-length" in headers:
        body = f.read(int(headers["content-length"]))
    return method, path, headers, body


def handle(conn):
    f = conn.makefile("rb")
    try:
        while True:
            req = read_request(f)
            if req is None:
                return
            method, path, headers, body = req
            clean = path.split("?")[0]
            n = bump(clean)
            with open(PREFIX + ".requests", "a") as rf:
                rf.write("%s %s te=%d\n" % (method, clean,
                         1 if headers.get("transfer-encoding") == "chunked" else 0))
            auth = headers.get("authorization") or "-"
            plain = body
            enc = headers.get("content-encoding", "")
            if enc == "gzip" and plain:
                plain = gzip.decompress(plain)
            elif enc == "zstd" and plain:
                plain = _zstd_decompress(plain)
            echo = ("%s|%s|auth=%s" % (method, plain.decode("latin1"), auth)).encode()

            def send(status, payload, ctype="text/plain", extra=""):
                conn.sendall(("HTTP/1.1 %d X\r\nContent-Type: %s\r\n"
                              "Content-Length: %d\r\n%s\r\n"
                              % (status, ctype, len(payload), extra)).encode()
                             + payload)

            if clean in ("/r301", "/r302", "/r303", "/r307", "/r308"):
                send(int(clean[2:]), b"", extra="Location: /echo\r\n")
            elif clean == "/loop":
                send(302, b"", extra="Location: /loop\r\n")
            elif clean.startswith("/toport"):
                port = clean[len("/toport"):]
                send(302, b"", extra="Location: http://127.0.0.1:%s/echo\r\n" % port)
            elif clean == "/chunked":
                conn.sendall(b"HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n")
                for c in (b"hello", b" ", b"world"):
                    conn.sendall(("%x\r\n" % len(c)).encode() + c + b"\r\n")
                    time.sleep(0.02)
                conn.sendall(b"0\r\nX-Trailer: done\r\n\r\n")
            elif clean == "/drip":
                conn.sendall(b"HTTP/1.1 200 X\r\nContent-Type: text/event-stream\r\n"
                             b"Transfer-Encoding: chunked\r\n\r\n")
                for i in range(3):
                    c = ("data: %d\n\n" % i).encode()
                    conn.sendall(("%x\r\n" % len(c)).encode() + c + b"\r\n")
                    time.sleep(0.05)
                conn.sendall(b"0\r\n\r\n")
            elif clean == "/big":
                total = 68 * 1024 * 1024
                conn.sendall(("HTTP/1.1 200 X\r\nContent-Length: %d\r\n\r\n" % total).encode())
                block = b"x" * 65536
                for _ in range(total // len(block)):
                    conn.sendall(block)
            elif clean == "/info":
                conn.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")
                send(200, echo)
            elif clean in ("/flaky", "/flaky2") and n == 1:
                send(503, b"busy", extra="Retry-After: 0\r\n")
            elif clean == "/echochunked":
                send(200, body)
            else:
                send(200, echo)
            if headers.get("connection", "").lower() == "close":
                return
    except (BrokenPipeError, ConnectionResetError):
        return
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", PORT))
    ls.listen(16)
    if len(sys.argv) > 3 and sys.argv[3] == "--tls":
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(sys.argv[4], sys.argv[5])
        ctx.set_alpn_protocols(["http/1.1"])
        ls = ctx.wrap_socket(ls, server_side=True)
    while True:
        conn, _ = ls.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
