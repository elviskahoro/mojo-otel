"""OTAP capture server on our own GrpcServer (accepts gzip/zstd/zstdarrowN).

Replaces tests/pyref/otapdec_server.py where the sender uses the Go default
`grpc-encoding: zstdarrow5` (grpcio cannot accept zstd). Same on-disk format:
OUTDIR/<signal>/<stream>_<seq>.bar holds each BatchArrowRecords verbatim (after
gRPC decompression); "<stream> <path>" is appended to OUTDIR/<signal>.idx in
arrival order. Every message is acked OK. OUTDIR/encodings lists the distinct
request grpc-encoding values seen; OUTDIR/ready is written once listening and
the server exits when OUTDIR/stop exists (or after --max-secs).

usage: mojo run -I build -I . zstd_capture.mojo OUTDIR PORT [MAX_SECS]
"""

from std.sys import argv

from mojo_otel.proto.arrow import BatchArrowRecords, BatchStatus
from mojo_otel.server.grpc import GrpcHandler, GrpcServer
from mojo_otel.server.sock import PollFd, poll_fds, file_exists, now_ms


struct Capture(GrpcHandler):
    var out: String
    var ids: List[Int]
    var seqs: List[Int]
    var nstreams: Int

    def __init__(out self, out_dir: String):
        self.out = out_dir
        self.ids = List[Int]()
        self.seqs = List[Int]()
        self.nstreams = 0

    def on_message(
        mut self,
        path: String,
        stream_id: Int,
        msg: Span[UInt8, _],
        mut replies: List[List[UInt8]],
    ) raises -> Int:
        var sig = String("")
        if path.endswith("ArrowLogs"):
            sig = "logs"
        elif path.endswith("ArrowTraces"):
            sig = "traces"
        elif path.endswith("ArrowMetrics"):
            sig = "metrics"
        else:
            raise Error("grpc:12:unknown " + path)
        var key = stream_id
        var at = -1
        for i in range(len(self.ids)):
            if self.ids[i] == key:
                at = i
        if at < 0:
            self.ids.append(key)
            self.seqs.append(0)
            at = len(self.ids) - 1
        var bar = BatchArrowRecords.decode(msg)
        var sid = at
        var name = (
            self.out
            + "/"
            + sig
            + "/"
            + String(sid)
            + "_"
            + String(self.seqs[at])
            + ".bar"
        )
        self.seqs[at] += 1
        with open(name, "w") as f:
            f.write_bytes(msg)
        with open(self.out + "/" + sig + ".idx", "a") as f:
            f.write(String(sid) + " " + name + "\n")
        var st = BatchStatus()
        st.batch_id = bar.batch_id
        st.status_code = 0
        replies.append(st.encode())
        return -1

    def on_stream_end(
        mut self,
        path: String,
        stream_id: Int,
        mut replies: List[List[UInt8]],
        cancelled: Bool,
    ) raises -> Int:
        return 0


def main() raises:
    var a = argv()
    var out = String(a[1])
    var port = Int(atol(String(a[2])))
    var max_secs = 280
    if len(a) > 3:
        max_secs = Int(atol(String(a[3])))
    var g = GrpcServer[Capture](Capture(out), "127.0.0.1", port)
    with open(out + "/ready", "w") as f:
        f.write(String(g.port()))
    var t0 = now_ms()
    var nenc = 0
    while not file_exists(out + "/stop") and now_ms() - t0 < max_secs * 1000:
        var fds = List[PollFd]()
        g.fds(fds)
        _ = poll_fds(fds, 50)
        g.service(fds)
        if len(g.req_encodings) != nenc:
            nenc = len(g.req_encodings)
            var t = String("")
            for i in range(nenc):
                t += g.req_encodings[i] + "\n"
            with open(out + "/encodings", "w") as f:
                f.write(t)
    g.close()
