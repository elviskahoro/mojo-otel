"""Fake OTLP/HTTP receiver. usage: otlp_http_server.py PORT OUTDIR [CERT KEY]

Writes each request body to OUTDIR/<n>.body and its content-type to
OUTDIR/<n>.ctype; returns 200 with an empty JSON object."""
import http.server, ssl, sys, os

port, outdir = int(sys.argv[1]), sys.argv[2]
cert, key = (sys.argv[3], sys.argv[4]) if len(sys.argv) > 4 else (None, None)
os.makedirs(outdir, exist_ok=True)
count = [0]

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        i = count[0]; count[0] += 1
        open(f"{outdir}/{i}.body", "wb").write(body)
        open(f"{outdir}/{i}.ctype", "w").write(self.headers.get("Content-Type", ""))
        open(f"{outdir}/{i}.path", "w").write(self.path)
        out = b"{}"
        self.send_response(200 if self.path.startswith("/v1/") else 404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers(); self.wfile.write(out)
    def log_message(self, *a): pass

srv = http.server.HTTPServer(("127.0.0.1", port), H)
if cert:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("ready", flush=True)
srv.serve_forever()
