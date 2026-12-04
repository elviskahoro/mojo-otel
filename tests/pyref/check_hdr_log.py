"""COL-302: check the requests logged by otlp_hdr_server.py for the
`otlphttp/hdr` (gzip, json, headers, logs_endpoint override, endpoint with a
path) and `otlphttp/hdrproto` (protobuf default, bare host:port endpoint)
exporters of mojo_otlphttp.yaml. usage: check_hdr_log.py LOGFILE"""
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
def find(path, ctype):
    return [r for r in reqs if r["path"] == path and r["headers"].get("content-type") == ctype]
ok = True
def need(cond, what):
    global ok
    if not cond:
        ok = False
        print("FAIL:", what)
for sig, path in (("logs", "/custom/logs-here"), ("traces", "/base/v1/traces"), ("metrics", "/base/v1/metrics")):
    r = find(path, "application/json")
    need(len(r) == 1, "%s: one JSON request to %s, got %d" % (sig, path, len(r)))
    if r:
        h = r[0]["headers"]
        need(h.get("x-api-key") == "secret-key", "%s: X-Api-Key header %r" % (sig, h.get("x-api-key")))
        need(h.get("x-multi") == "a b; c", "%s: X-Multi header %r" % (sig, h.get("x-multi")))
        need(h.get("content-encoding") == "gzip" and r[0]["plain_len"] > r[0]["len"], "%s: gzip body" % sig)
    r = find("/v1/" + sig, "application/x-protobuf")
    need(len(r) == 1, "%s: one protobuf request to /v1/%s, got %d" % (sig, sig, len(r)))
    if r:
        h = r[0]["headers"]
        need(h.get("authorization") == "Bearer abc", "%s: authorization header %r" % (sig, h.get("authorization")))
        need("content-encoding" not in h, "%s: protobuf default is uncompressed" % sig)
need(len(reqs) == 6, "6 requests expected, got %d" % len(reqs))
print("OK" if ok else "BAD")
sys.exit(0 if ok else 1)
