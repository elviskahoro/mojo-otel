"""Fake OTAP receiver (ArrowMetricsService). usage:
  otap_metric_server.py --name N [--tls] [--fail-first K] [--max-secs S]
Saves each stream's payload bytes to /tmp/mojo_otel_N_out/<stream>/<type>.bin
(batches concatenated, schema only in the first) and acks every batch OK,
except the first K batches (global count) which get UNAVAILABLE.
Options as otap_server.py: --ack-delay-ms, --nack-id, --drop-after. Nacked
batches are stored too; their byte ranges go to <stream>/nacked.txt."""
import argparse, os, sys, threading, time
from concurrent import futures
import grpc
sys.path.insert(0, os.path.dirname(__file__))
from arrow_pb import BatchArrowRecords, BatchStatus
from grpc_server import make_certs

lock = threading.Lock()
state = {"batches": 0, "streams": 0, "nacked": False, "dropped": False}
ap = argparse.ArgumentParser()
ap.add_argument("--name", required=True)
ap.add_argument("--tls", action="store_true")
ap.add_argument("--fail-first", type=int, default=0)
ap.add_argument("--ack-delay-ms", type=int, default=0)  # delay before every ack
ap.add_argument("--nack-id", type=int, default=-1)  # nack (UNAVAILABLE) this batch_id once
ap.add_argument("--drop-after", type=int, default=0)  # abort the stream once, on receiving the K-th batch (unprocessed)
ap.add_argument("--max-secs", type=int, default=120)
a = ap.parse_args()
prefix = "/tmp/mojo_otel_" + a.name
out = prefix + "_out"
os.makedirs(out, exist_ok=True)

def arrow_logs(req_iter, ctx):
    with lock:
        sid = state["streams"]; state["streams"] += 1
    d = f"{out}/{sid}"; os.makedirs(d, exist_ok=True)
    for m in req_iter:
        b = BatchArrowRecords(); b.ParseFromString(m)
        with lock:
            n = state["batches"]; state["batches"] += 1
        if a.drop_after and n + 1 == a.drop_after:
            with lock:
                first = not state["dropped"]; state["dropped"] = True
            if first:
                ctx.abort(grpc.StatusCode.UNAVAILABLE, "drop (test)")
        if a.ack_delay_ms: time.sleep(a.ack_delay_ms / 1000)
        st = BatchStatus(); st.batch_id = b.batch_id
        with lock:
            nack_now = b.batch_id == a.nack_id and not state["nacked"]
            if nack_now: state["nacked"] = True
        # Like the Go receiver, decode (= keep the IPC stream state) before
        # nacking: payload bytes are stored either way and a nacked batch's
        # byte ranges are listed in nacked.txt; its records are resent.
        nack = n < a.fail_first or nack_now
        for p in b.arrow_payloads:
            fp = f"{d}/{p.type}.bin"
            start = os.path.getsize(fp) if os.path.exists(fp) else 0
            with open(fp, "ab") as f: f.write(p.record)
            if nack:
                with open(f"{d}/nacked.txt", "a") as f: f.write(f"{p.type} {start} {start + len(p.record)}\n")
        if nack:
            st.status_code = 14; st.status_message = "unavailable (test)"
        else:
            st.status_code = 0; st.status_message = ""
        yield st.SerializeToString()

ident = lambda x: x
class H(grpc.GenericRpcHandler):
    def service(self, details):
        if details.method == "/opentelemetry.proto.experimental.arrow.v1.ArrowMetricsService/ArrowMetrics":
            return grpc.stream_stream_rpc_method_handler(arrow_logs, ident, ident)

server = grpc.server(futures.ThreadPoolExecutor(max_workers=8), handlers=[H()])
if a.tls:
    key, cert = make_certs(prefix)
    port = server.add_secure_port("127.0.0.1:0", grpc.ssl_server_credentials([(key, cert)]))
else:
    port = server.add_insecure_port("127.0.0.1:0")
server.start()
open(prefix + ".pid", "w").write(str(os.getpid()))
open(prefix + ".port.tmp", "w").write(str(port)); os.rename(prefix + ".port.tmp", prefix + ".port")
server.wait_for_termination(timeout=a.max_secs); os._exit(0)
