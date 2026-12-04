#!/usr/bin/env python3
"""COL-9xx fake OTLP/OTAP gRPC server. usage: col9_server.py PORT EVENTS MODE
MODE plain: only the unary OTLP Export services (Arrow services answer
UNIMPLEMENTED, so an otelarrow exporter must downgrade). MODE arrow: also the
Arrow streams (ack every batch OK). EVENTS gets one line per event:
  unary <signal> <n-items> md=<x-test>|<authorization>
  open <signal> md=<x-test>|<authorization>
  batch <signal>
  end <signal>            (client half-closed: a clean stream end)"""
import sys, time
from concurrent import futures
import grpc
from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2 as ts
from opentelemetry.proto.collector.metrics.v1 import metrics_service_pb2 as ms
sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from arrow_pb import BatchArrowRecords, BatchStatus
port, events, mode = int(sys.argv[1]), sys.argv[2], sys.argv[3]
IDENT = lambda b: b
def log(s):
    with open(events, "a") as f: f.write(s + "\n")
def md(ctx):
    d = dict(ctx.invocation_metadata())
    return "md=%s|%s" % (d.get("x-test", ""), d.get("authorization", ""))
def unary(sig, cls, resp):
    def h(req, ctx):
        r = cls(); r.ParseFromString(req)
        n = 0
        if sig == "logs":
            n = sum(len(sl.log_records) for rl in r.resource_logs for sl in rl.scope_logs)
        elif sig == "traces":
            n = sum(len(s.spans) for rs in r.resource_spans for s in rs.scope_spans)
        else:
            n = sum(len(m.metrics) for rm in r.resource_metrics for m in rm.scope_metrics)
        log("unary %s %d %s" % (sig, n, md(ctx)))
        return resp().SerializeToString()
    return h
def arrow(sig):
    def h(it, ctx):
        log("open %s %s" % (sig, md(ctx)))
        for m in it:
            b = BatchArrowRecords(); b.ParseFromString(m)
            log("batch %s" % sig)
            st = BatchStatus(); st.batch_id = b.batch_id; st.status_code = 0
            yield st.SerializeToString()
        log("end %s" % sig)
    return h
M = {
 "/opentelemetry.proto.collector.logs.v1.LogsService/Export": grpc.unary_unary_rpc_method_handler(unary("logs", ls.ExportLogsServiceRequest, ls.ExportLogsServiceResponse), IDENT, IDENT),
 "/opentelemetry.proto.collector.trace.v1.TraceService/Export": grpc.unary_unary_rpc_method_handler(unary("traces", ts.ExportTraceServiceRequest, ts.ExportTraceServiceResponse), IDENT, IDENT),
 "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export": grpc.unary_unary_rpc_method_handler(unary("metrics", ms.ExportMetricsServiceRequest, ms.ExportMetricsServiceResponse), IDENT, IDENT),
}
if mode == "arrow":
    for sig, name in (("logs", "ArrowLogsService/ArrowLogs"), ("traces", "ArrowTracesService/ArrowTraces"), ("metrics", "ArrowMetricsService/ArrowMetrics")):
        M["/opentelemetry.proto.experimental.arrow.v1." + name] = grpc.stream_stream_rpc_method_handler(arrow(sig), IDENT, IDENT)
class H(grpc.GenericRpcHandler):
    def service(self, d): return M.get(d.method)
s = grpc.server(futures.ThreadPoolExecutor(8)); s.add_generic_rpc_handlers((H(),))
s.add_insecure_port("127.0.0.1:%d" % port); s.start()
s.wait_for_termination()
