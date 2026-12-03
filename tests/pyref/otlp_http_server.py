"""Fake OTLP/HTTP receiver. usage: otlp_http_server.py PORT OUTDIR [CERT KEY]

Writes each request body to OUTDIR/<n>.body and its content-type to
OUTDIR/<n>.ctype; returns 200 with an empty JSON object.

Optional behaviour via environment variables:
  OTLP_KEEPALIVE=1       speak HTTP/1.1 keep-alive (threaded); records the
                         client connection id in OUTDIR/<n>.conn
  OTLP_CLOSE_AFTER=N     with keep-alive, close each connection after N
                         requests (server-side idle close, tests reconnect)
  OTLP_SILENT_CLOSE=1    close after OTLP_CLOSE_AFTER requests WITHOUT sending
                         Connection: close (a stale idle connection)
  OTLP_GZIP_RESPONSE=1   gzip the response when the client sends
                         Accept-Encoding: gzip
For every request OUTDIR/<n>.enc holds Content-Encoding and OUTDIR/<n>.plain
the decoded (gunzipped when Content-Encoding is gzip) body."""
import gzip, http.server, ssl, sys, os, threading

port, outdir = int(sys.argv[1]), sys.argv[2]
cert, key = (sys.argv[3], sys.argv[4]) if len(sys.argv) > 4 else (None, None)
os.makedirs(outdir, exist_ok=True)
count = [0]
lock = threading.Lock()
KEEPALIVE = os.environ.get("OTLP_KEEPALIVE") == "1"
CLOSE_AFTER = int(os.environ.get("OTLP_CLOSE_AFTER", "0"))
SILENT = os.environ.get("OTLP_SILENT_CLOSE") == "1"
GZ_RESP = os.environ.get("OTLP_GZIP_RESPONSE") == "1"

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1" if KEEPALIVE else "HTTP/1.0"
    served = 0
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        with lock:
            i = count[0]; count[0] += 1
        enc = self.headers.get("Content-Encoding", "")
        open(f"{outdir}/{i}.body", "wb").write(body)
        open(f"{outdir}/{i}.ctype", "w").write(self.headers.get("Content-Type", ""))
        open(f"{outdir}/{i}.path", "w").write(self.path)
        open(f"{outdir}/{i}.enc", "w").write(enc)
        open(f"{outdir}/{i}.conn", "w").write(str(self.client_address[1]))
        open(f"{outdir}/{i}.plain", "wb").write(gzip.decompress(body) if enc == "gzip" else body)
        out = b"{}"
        extra = []
        if GZ_RESP and "gzip" in self.headers.get("Accept-Encoding", ""):
            out = gzip.compress(b'{"partialSuccess":{}}')
            extra.append(("Content-Encoding", "gzip"))
        self.served += 1
        close = CLOSE_AFTER and self.served >= CLOSE_AFTER
        self.send_response(200 if self.path.startswith("/v1/") else 404)
        self.send_header("Content-Type", "application/json")
        for k, v in extra:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(out)))
        if close:
            if not SILENT:
                self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers(); self.wfile.write(out)
    def log_message(self, *a): pass

cls = http.server.ThreadingHTTPServer if KEEPALIVE else http.server.HTTPServer
srv = cls(("127.0.0.1", port), H)
if cert:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("ready", flush=True)
srv.serve_forever()
