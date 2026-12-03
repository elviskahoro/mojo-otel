"""Tiny HTTP proxy for tests. usage: connect_proxy.py PORT UPSTREAM_PORT LOGFILE [USER:PASS]

Handles `CONNECT host:port` (tunnels to 127.0.0.1:UPSTREAM_PORT regardless of
the requested host) and absolute-URI plain requests (`POST http://h:p/path`,
forwarded to 127.0.0.1:UPSTREAM_PORT with an origin-form request line).
Appends one line per request to LOGFILE: "CONNECT host:port" or
"POST http://... ". With USER:PASS, requests without a matching
Proxy-Authorization get 407."""
import base64, socket, sys, threading

port, upstream, logfile = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
cred = sys.argv[4] if len(sys.argv) > 4 else None
want = "Basic " + base64.b64encode(cred.encode()).decode() if cred else None
lk = threading.Lock()

def log(s):
    with lk:
        open(logfile, "a").write(s + "\n")

def pipe(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                break
            b.sendall(d)
    except OSError:
        pass
    for s in (a, b):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass

def read_head(c):
    buf = b""
    while b"\r\n\r\n" not in buf:
        d = c.recv(65536)
        if not d:
            return None, b""
        buf += d
    h, _, rest = buf.partition(b"\r\n\r\n")
    return h.decode("latin1"), rest

def handle(c):
    try:
        head, rest = read_head(c)
        if head is None:
            return
        lines = head.split("\r\n")
        method, target, ver = lines[0].split(" ", 2)
        hdrs = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
        if want and hdrs.get("proxy-authorization") != want:
            log("407 " + method + " " + target)
            c.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\nProxy-Authenticate: Basic\r\nConnection: close\r\n\r\n")
            return
        u = socket.create_connection(("127.0.0.1", upstream))
        if method == "CONNECT":
            log("CONNECT " + target)
            c.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
            u.sendall(rest)
        else:
            log(method + " " + target)
            path = "/" + target.split("://", 1)[1].split("/", 1)[1]
            out = [f"{method} {path} {ver}"] + [l for l in lines[1:] if not l.lower().startswith("proxy-")]
            u.sendall(("\r\n".join(out) + "\r\n\r\n").encode("latin1") + rest)
        t = threading.Thread(target=pipe, args=(u, c), daemon=True); t.start()
        pipe(c, u)
    except Exception:
        pass
    finally:
        c.close()

ls = socket.socket()
ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
ls.bind(("127.0.0.1", port))
ls.listen(16)
print("ready", flush=True)
while True:
    c, _ = ls.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
