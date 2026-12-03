"""Fake OTLP/HTTP receiver with a response script. usage:
  otlp_http_retry_server.py PORT OUTDIR SCRIPT   e.g. "429:1,503:,200"
Each request consumes the next STATUS[:RETRY_AFTER] entry (last one repeats);
accepted (2xx) bodies are written to OUTDIR/<n>.body."""
import http.server, os, re, sys
port, outdir = int(sys.argv[1]), sys.argv[2]
script = [e.split(":", 1) + [""] for e in re.split(r",(?=\d{3}\b)", sys.argv[3])]  # HTTP-dates contain commas
os.makedirs(outdir, exist_ok=True)
st = {"req": 0, "ok": 0}
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        e = script[min(st["req"], len(script) - 1)]; st["req"] += 1
        code = int(e[0])
        if code < 300:
            open(f"{outdir}/{st['ok']}.body", "wb").write(body); st["ok"] += 1
        open(f"{outdir}/requests", "w").write(str(st["req"]))
        self.send_response(code)
        if e[1]: self.send_header("Retry-After", e[1])
        self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
print("ready", flush=True)
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
