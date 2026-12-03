"""Capture server for OTAP-DEC-030 (tests/test_e2e_otapdec.mojo): a grpcio
server for opentelemetry.proto.experimental.arrow.v1.Arrow{Logs,Traces,Metrics}Service
that stores every received BatchArrowRecords message verbatim and acks it OK.

usage: otapdec_server.py OUTDIR [--port 14497] [--max-secs 300]
Writes OUTDIR/<signal>/<stream>_<seq>.bar and appends "<stream> <path>" to
OUTDIR/<signal>.idx (arrival order); writes OUTDIR/ready when listening."""
import argparse, os, sys, threading
from concurrent import futures
import grpc
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from arrow_pb import BatchArrowRecords, BatchStatus

ap = argparse.ArgumentParser()
ap.add_argument("out")
ap.add_argument("--port", type=int, default=14497)
ap.add_argument("--max-secs", type=int, default=300)
a = ap.parse_args()
lock = threading.Lock()
streams = {"logs": 0, "traces": 0, "metrics": 0}
SVC = "/opentelemetry.proto.experimental.arrow.v1.Arrow%sService/Arrow%s"
for s in streams:
    os.makedirs(f"{a.out}/{s}", exist_ok=True)
    open(f"{a.out}/{s}.idx", "w").close()


def make(sig):
    def handler(req_iter, ctx):
        with lock:
            sid = streams[sig]; streams[sig] += 1
        seq = 0
        for m in req_iter:
            b = BatchArrowRecords(); b.ParseFromString(m)
            path = f"{a.out}/{sig}/{sid}_{seq}.bar"
            with open(path, "wb") as f:
                f.write(m)
            with lock:
                with open(f"{a.out}/{sig}.idx", "a") as f:
                    f.write(f"{sid} {path}\n")
            seq += 1
            st = BatchStatus(); st.batch_id = b.batch_id; st.status_code = 0
            yield st.SerializeToString()
    return handler


ident = lambda x: x
methods = {SVC % (n, n): grpc.stream_stream_rpc_method_handler(make(s), ident, ident)
           for n, s in (("Logs", "logs"), ("Traces", "traces"), ("Metrics", "metrics"))}


class H(grpc.GenericRpcHandler):
    def service(self, details):
        return methods.get(details.method)


server = grpc.server(futures.ThreadPoolExecutor(max_workers=8), handlers=[H()])
server.add_insecure_port(f"127.0.0.1:{a.port}")
server.start()
open(f"{a.out}/ready", "w").write(str(os.getpid()))
server.wait_for_termination(timeout=a.max_secs); os._exit(0)
