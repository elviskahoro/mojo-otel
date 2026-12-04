#!/usr/bin/env python3
"""BENCH-001: OTLP load generator (gRPC unary, HTTP protobuf + gzip).

    loadgen.py --proto grpc|http --signal logs|traces|metrics --host 127.0.0.1 \
        --port P --records N --batch B --procs W [--gzip] [--path /v1/logs]

N records are split over W worker processes, each with its own connection and
one request in flight. Payloads are pre-encoded (8 variants of B records with ~10
attributes and a ~200 B body) so the generator measures the receiver, not
Python's protobuf encoder. Prints one JSON line."""
import argparse, gzip, json, multiprocessing as mp, sys, time

from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
from opentelemetry.proto.collector.metrics.v1 import metrics_service_pb2 as ms
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2 as ts
from opentelemetry.proto.common.v1 import common_pb2 as cm
from opentelemetry.proto.metrics.v1 import metrics_pb2 as mt

BODY = ("GET /api/v1/orders/12345 200 18ms user=ada region=eu-west-1 cache=miss upstream=10.1.2.3:8080 "
        "request completed successfully; payload processed, items=17 total=129.50 currency=EUR "
        "note=lorem ipsum dolor sit amet consectetur adipiscing")
T0 = 1_700_000_000_000_000_000


def kv(k, v):
    x = cm.KeyValue(key=k)
    if isinstance(v, bool):
        x.value.bool_value = v
    elif isinstance(v, int):
        x.value.int_value = v
    elif isinstance(v, float):
        x.value.double_value = v
    else:
        x.value.string_value = v
    return x


def attrs(i):
    return [kv("http.method", "GET"), kv("http.route", "/api/v1/orders/{id}"),
            kv("http.status_code", 200 + i % 5), kv("user.id", "user-%d" % (i % 1000)),
            kv("region", "eu-west-%d" % (i % 3)), kv("cache.hit", i % 2 == 0),
            kv("duration_ms", (i % 97) * 0.37), kv("request.id", "req-%d" % i),
            kv("host.name", "node-%d" % (i % 16)), kv("k8s.pod", "pod-%d" % (i % 64))]


def build(signal, batch, variant):
    base = variant * batch
    if signal == "logs":
        req = ls.ExportLogsServiceRequest()
        rl = req.resource_logs.add()
        rl.resource.attributes.append(kv("service.name", "bench"))
        sl = rl.scope_logs.add()
        for i in range(batch):
            r = sl.log_records.add()
            r.time_unix_nano = T0 + (base + i) * 1000
            r.severity_number = 9
            r.severity_text = "INFO"
            r.body.string_value = BODY
            r.attributes.extend(attrs(base + i))
    elif signal == "traces":
        req = ts.ExportTraceServiceRequest()
        rs = req.resource_spans.add()
        rs.resource.attributes.append(kv("service.name", "bench"))
        ss = rs.scope_spans.add()
        for i in range(batch):
            s = ss.spans.add()
            s.trace_id = ((base + i) % 250 + 1).to_bytes(1, "big") * 16
            s.span_id = ((base + i) % 200 + 1).to_bytes(1, "big") * 8
            s.name = "GET /api/v1/orders"
            s.kind = 2
            s.start_time_unix_nano = T0 + (base + i) * 1000
            s.end_time_unix_nano = s.start_time_unix_nano + 5_000_000
            s.attributes.extend(attrs(base + i))
    else:
        req = ms.ExportMetricsServiceRequest()
        rm = req.resource_metrics.add()
        rm.resource.attributes.append(kv("service.name", "bench"))
        sm = rm.scope_metrics.add()
        m = sm.metrics.add()
        m.name = "http.server.duration"
        m.unit = "ms"
        m.description = "request duration"
        for i in range(batch):
            p = m.gauge.data_points.add()
            p.time_unix_nano = T0 + (base + i) * 1000
            p.as_double = (base + i) * 0.5
            p.attributes.extend(attrs(base + i))
    return req.SerializeToString()


def worker(a, n, q):
    payloads = [build(a.signal, a.batch, v) for v in range(8)]
    raw = sum(len(p) for p in payloads) / 8
    if a.gzip and a.proto == 'http':
        payloads = [gzip.compress(p, 1) for p in payloads]
    reqs = n // a.batch
    lat = []
    wire = 0
    errors = 0
    if a.proto == "grpc":
        import grpc
        ch = grpc.insecure_channel("%s:%d" % (a.host, a.port),
                                   options=[("grpc.max_send_message_length", 1 << 28)])
        svc = {"logs": "opentelemetry.proto.collector.logs.v1.LogsService",
               "traces": "opentelemetry.proto.collector.trace.v1.TraceService",
               "metrics": "opentelemetry.proto.collector.metrics.v1.MetricsService"}[a.signal]
        call = ch.unary_unary("/%s/Export" % svc, request_serializer=None, response_deserializer=None)
        t0 = time.perf_counter()
        for i in range(reqs):
            p = payloads[i % 8]
            s = time.perf_counter()
            try:
                call(p, timeout=60, compression=grpc.Compression.Gzip if a.gzip else grpc.Compression.NoCompression)
            except Exception as e:
                errors += 1
                if errors < 3:
                    print("grpc error", e, file=sys.stderr)
            lat.append(time.perf_counter() - s)
            wire += len(p)
        el = time.perf_counter() - t0
    else:
        import http.client
        c = http.client.HTTPConnection(a.host, a.port)
        path = a.path or "/v1/" + a.signal
        hd = {"Content-Type": "application/x-protobuf"}
        if a.gzip:
            hd["Content-Encoding"] = "gzip"
        t0 = time.perf_counter()
        for i in range(reqs):
            p = payloads[i % 8]
            s = time.perf_counter()
            try:
                c.request("POST", path, body=p, headers=hd)
                r = c.getresponse()
                r.read()
                if r.status != 200:
                    errors += 1
            except Exception as e:
                errors += 1
                if errors < 3:
                    print("http error", e, file=sys.stderr)
                c.close()
                c = http.client.HTTPConnection(a.host, a.port)
            lat.append(time.perf_counter() - s)
            wire += len(p)
        el = time.perf_counter() - t0
    q.put((reqs * a.batch, el, wire, raw * reqs, lat, errors))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--proto", default="grpc")
    ap.add_argument("--signal", default="logs")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--records", type=int, default=100000)
    ap.add_argument("--batch", type=int, default=1000)
    ap.add_argument("--procs", type=int, default=4)
    ap.add_argument("--gzip", action="store_true")
    ap.add_argument("--path", default="")
    a = ap.parse_args()
    q = mp.Queue()
    per = a.records // a.procs
    ps = [mp.Process(target=worker, args=(a, per, q)) for _ in range(a.procs)]
    t0 = time.perf_counter()
    for p in ps:
        p.start()
    res = [q.get() for _ in ps]
    for p in ps:
        p.join()
    wall = max(r[1] for r in res)
    recs = sum(r[0] for r in res)
    wire = sum(r[2] for r in res)
    raw = sum(r[3] for r in res)
    lat = sorted(x for r in res for x in r[4])
    errors = sum(r[5] for r in res)
    pct = lambda p: lat[min(len(lat) - 1, int(len(lat) * p))] * 1000 if lat else 0
    print(json.dumps({"records": recs, "seconds": wall, "records_per_s": recs / wall,
                      "wire_mb_per_s": wire / wall / 1e6, "raw_mb_per_s": raw / wall / 1e6,
                      "p50_ms": pct(0.5), "p99_ms": pct(0.99), "errors": errors}))


if __name__ == "__main__":
    main()
