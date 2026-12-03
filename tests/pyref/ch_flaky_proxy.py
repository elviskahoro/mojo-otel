"""HTTP proxy in front of ClickHouse that fails scripted requests.
usage: ch_flaky_proxy.py PORT UPSTREAM_PORT SCRIPT   e.g. "503,500:159,pass"
Each INSERT request (query containing INSERT) consumes the next entry (last
repeats): `pass`, `STATUS` or `STATUS:CODE` (ClickHouse exception body)."""
import http.client, http.server, sys, urllib.parse
port, up, script = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3].split(",")
st = {"n": 0}
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        q = urllib.parse.unquote(self.path)
        if "INSERT" in q:
            e = script[min(st["n"], len(script) - 1)]; st["n"] += 1
            if e != "pass":
                status, _, code = e.partition(":")
                msg = (f"Code: {code or 0}. DB::Exception: scripted failure. (X)\n").encode()
                self.send_response(int(status)); self.send_header("Content-Length", str(len(msg)))
                self.end_headers(); self.wfile.write(msg); return
        c = http.client.HTTPConnection("127.0.0.1", up)
        h = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "connection")}
        c.request("POST", self.path, body, h); r = c.getresponse(); data = r.read()
        self.send_response(r.status); self.send_header("Content-Length", str(len(data)))
        self.end_headers(); self.wfile.write(data)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
