#!/usr/bin/env python3
"""COL-7xx: POST COUNT single-record OTLP/HTTP log requests (body msg-%03d from
START) to a collector. Prints "ok=<n> fail=<n>"."""
import sys, urllib.request, urllib.error
from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
port, start, count = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
ok = fail = 0
for i in range(start, start + count):
    req = ls.ExportLogsServiceRequest()
    r = req.resource_logs.add().scope_logs.add().log_records.add()
    r.time_unix_nano = 1700000000000000000 + i
    r.body.string_value = "msg-%03d" % i
    h = urllib.request.Request("http://127.0.0.1:%d/v1/logs" % port, data=req.SerializeToString(),
                               headers={"content-type": "application/x-protobuf"})
    try:
        urllib.request.urlopen(h, timeout=30).read(); ok += 1
    except Exception:
        fail += 1
print("ok=%d fail=%d" % (ok, fail))
