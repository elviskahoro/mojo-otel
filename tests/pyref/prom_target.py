"""Scrape target for COL-5xx. usage: prom_target.py PORT [mode]
modes: full (default), big, auth (basic admin:pw / bearer tok), slow (sleeps 3s), stale (second scrape drops series)."""
import sys, time, base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FULL = r'''# HELP http_requests_total The total number of requests.
# TYPE http_requests_total counter
http_requests_total{method="post",code="200"} 1027 1395066363000
http_requests_total{method="post",code="400"} 3
# HELP temperature_celsius Temp "quoted" \\ back
# TYPE temperature_celsius gauge
temperature_celsius{place="a\"b\\c\nd"} -3.5
temperature_celsius{place="x"} NaN
temperature_celsius{place="y"} +Inf
# HELP rpc_duration_seconds RPC latency
# TYPE rpc_duration_seconds histogram
rpc_duration_seconds_bucket{svc="a",le="0.1"} 5
rpc_duration_seconds_bucket{svc="a",le="0.5"} 9
rpc_duration_seconds_bucket{svc="a",le="+Inf"} 12
rpc_duration_seconds_sum{svc="a"} 4.25
rpc_duration_seconds_count{svc="a"} 12
# TYPE req_latency summary
req_latency{quantile="0.5"} 0.2
req_latency{quantile="0.99"} 0.9
req_latency_sum 17.5
req_latency_count 40
# TYPE untyped_thing untyped
untyped_thing{a="b"} 7
no_type_metric 42
# TYPE scoped_total counter
scoped_total{otel_scope_name="myscope",otel_scope_version="1.2",x="1"} 4
target_info{env="prod"} 1
'''

def big():
    out = ["# TYPE big_gauge gauge"]
    for i in range(20000):
        out.append('big_gauge{i="%d",grp="g%d"} %d' % (i, i % 7, i))
    return "\n".join(out) + "\n"

n = {"c": 0}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        mode = self.server.mode
        n["c"] += 1
        if mode == "auth":
            a = self.headers.get("Authorization", "")
            ok = a == "Basic " + base64.b64encode(b"admin:pw").decode() or a == "Bearer tok"
            if not ok:
                self.send_response(401); self.end_headers(); return
        if mode == "slow":
            time.sleep(3)
        if self.path.startswith("/m500"):
            self.send_response(500); self.end_headers(); return
        if mode == "big": body = big()
        elif mode == "stale":
            body = FULL if n["c"] == 1 else "# TYPE only_gauge gauge\nonly_gauge 1\n"
        else: body = FULL
        b = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers(); self.wfile.write(b)

if __name__ == "__main__":
    s = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
    s.mode = sys.argv[2] if len(sys.argv) > 2 else "full"
    s.serve_forever()
