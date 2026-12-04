"""Fake OTLP/HTTP receiver that logs every request's path and headers.
usage: otlp_hdr_server.py PORT LOGFILE [CERT KEY]
Appends one JSON line per POST: {"path", "headers" (lowercase names), "len",
"plain_len" (after gunzip)}; answers 200 `{}`."""
import gzip, http.server, json, ssl, sys

port, logf = int(sys.argv[1]), sys.argv[2]
cert, key = (sys.argv[3], sys.argv[4]) if len(sys.argv) > 4 else (None, None)

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        plain = gzip.decompress(body) if self.headers.get("Content-Encoding") == "gzip" else body
        rec = {"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()},
               "len": len(body), "plain_len": len(plain)}
        with open(logf, "a") as f:
            f.write(json.dumps(rec) + "\n")
        out = b"{}"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers(); self.wfile.write(out)
    def log_message(self, *a): pass

srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
if cert:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("ready", flush=True)
srv.serve_forever()
