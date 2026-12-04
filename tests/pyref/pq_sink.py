#!/usr/bin/env python3
"""COL-7xx fake OTLP/HTTP log receiver. usage: pq_sink.py PORT OUT FAILFILE [DELAY_MS]
Answers 503 while FAILFILE exists; otherwise appends one line per log record body
to OUT (flushed per request) and answers 200."""
import gzip, http.server, os, sys, time
from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
port, out, fail = int(sys.argv[1]), sys.argv[2], sys.argv[3]
delay = int(sys.argv[4]) / 1000.0 if len(sys.argv) > 4 else 0
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if os.path.exists(fail):
            code = 503
        else:
            code = 200
            if self.headers.get("Content-Encoding") == "gzip":
                body = gzip.decompress(body)
            req = ls.ExportLogsServiceRequest(); req.ParseFromString(body)
            with open(out, "a") as f:
                for rl in req.resource_logs:
                    for sl in rl.scope_logs:
                        for r in sl.log_records:
                            f.write(r.body.string_value + "\n")
            time.sleep(delay)
        self.send_response(code)
        self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
