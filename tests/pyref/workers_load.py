#!/usr/bin/env python3
"""COL-6xx helper: multi-connection OTLP gRPC sender with unique record bodies and
a counter over the file exporter's output.

  workers_load.py send --port P --procs N --reqs R --batch B --prefix X [--delay-ms D]
      N processes (one connection each) send R requests of B log records whose body
      is `X-<proc>-<req>-<i>`; a failed request is retried until it succeeds.
      Prints {"sent": ..., "retries": ...}.
  workers_load.py count FILE...
      Prints {"total": lines' records, "unique": distinct bodies, "files": {file: n}}."""
import json, multiprocessing as mp, sys, time

SVC = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"


def sender(a, p, q):
    import grpc
    from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
    ch = grpc.insecure_channel("127.0.0.1:%d" % a["port"])
    call = ch.unary_unary(SVC, request_serializer=None, response_deserializer=None)
    retries = 0
    for r in range(a["reqs"]):
        req = ls.ExportLogsServiceRequest()
        sl = req.resource_logs.add().scope_logs.add()
        for i in range(a["batch"]):
            rec = sl.log_records.add()
            rec.time_unix_nano = 1700000000000000000 + i
            rec.severity_text = "INFO"
            rec.body.string_value = "%s-%d-%d-%d" % (a["prefix"], p, r, i)
        payload = req.SerializeToString()
        deadline = time.time() + 120
        while True:
            try:
                call(payload, timeout=30)
                break
            except Exception:
                retries += 1
                if time.time() > deadline:
                    q.put((0, retries))
                    return
                time.sleep(0.05)
                ch = grpc.insecure_channel("127.0.0.1:%d" % a["port"])
                call = ch.unary_unary(SVC, request_serializer=None, response_deserializer=None)
        if a["delay_ms"]:
            time.sleep(a["delay_ms"] / 1000.0)
    q.put((a["reqs"] * a["batch"], retries))


def send(argv):
    a = {"port": 0, "procs": 1, "reqs": 1, "batch": 1, "prefix": "x", "delay_ms": 0}
    for k, v in zip(argv[0::2], argv[1::2]):
        k = k.lstrip("-").replace("-", "_")
        a[k] = type(a[k])(v)
    q = mp.Queue()
    ps = [mp.Process(target=sender, args=(a, p, q)) for p in range(a["procs"])]
    for p in ps:
        p.start()
    res = [q.get() for _ in ps]
    for p in ps:
        p.join()
    print(json.dumps({"sent": sum(r[0] for r in res), "retries": sum(r[1] for r in res)}))


def count(files):
    seen = set()
    total = 0
    per = {}
    for f in files:
        n = 0
        try:
            fh = open(f)
        except OSError:
            continue
        for line in fh:
            req = json.loads(line)
            for rl in req.get("resourceLogs", []):
                for sl in rl.get("scopeLogs", []):
                    for rec in sl.get("logRecords", []):
                        seen.add(rec["body"]["stringValue"])
                        n += 1
        per[f] = n
        total += n
    print(json.dumps({"total": total, "unique": len(seen), "files": per}))


if __name__ == "__main__":
    if sys.argv[1] == "send":
        send(sys.argv[2:])
    else:
        count(sys.argv[2:])
