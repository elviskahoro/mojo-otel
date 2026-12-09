"""Handlers shared by the src/server tests (and `srv_main.mojo`)."""

from mojo_otel.server.http1 import HttpHandler, HttpRequest, HttpResponse
from mojo_otel.server.grpc import GrpcHandler


def append_str(mut o: List[UInt8], s: String):
    for b in s.as_bytes():
        o.append(b)


struct TestHttp(HttpHandler):
    var n: Int
    var save_prefix: String
    var saved: Int

    def __init__(out self, save_prefix: String = ""):
        self.n = 0
        self.save_prefix = save_prefix
        self.saved = 0

    def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        self.n += 1
        var p = req.path
        if p == "/hello":
            resp.set_text("hello")
            resp.set_header("content-type", "text/plain")
        elif p == "/echo":
            resp.body = req.body.copy()
            resp.set_header("content-type", req.header("content-type"))
            resp.set_header("x-method", req.method)
            resp.set_header("x-query", req.query)
            resp.set_header("x-gzip", "1" if req.was_gzip else "0")
        elif p == "/count":
            resp.set_text(String(self.n))
        elif p == "/headers":
            var t = String("")
            for i in range(len(req.headers)):
                t += req.headers[i].name + "=" + req.headers[i].value + "\n"
            resp.set_text(t)
        elif p == "/big":
            var o = List[UInt8]()
            for i in range(300000):
                o.append(UInt8(97 + (i % 7)))
            resp.body = o^
            resp.gzip = True
        elif p == "/close":
            resp.set_text("bye")
            resp.close = True
        elif p == "/raise":
            raise Error("boom")
        elif p.startswith("/status/"):
            var code = 0
            for b in p[byte=8:].as_bytes():
                code = code * 10 + Int(b) - 48
            resp.status = code
            resp.set_text("status " + String(code))
        elif p.startswith("/v1/"):
            # OTLP/HTTP sink: keep the body bytes verbatim for the e2e test
            if self.save_prefix.byte_length() > 0:
                with open(self.save_prefix + String(self.saved) + ".bin", "w") as f:
                    f.write_bytes(Span(req.body))
                with open(self.save_prefix + String(self.saved) + ".meta", "w") as f:
                    f.write(
                        p
                        + " "
                        + req.header("content-type")
                        + " gz="
                        + ("1" if req.was_gzip else "0")
                        + " n="
                        + String(len(req.body))
                        + "\n"
                    )
            self.saved += 1
            resp.set_header("content-type", req.header("content-type"))
        else:
            resp.status = 404
            resp.set_text("not found")


struct TestGrpc(GrpcHandler):
    var ids: List[Int]
    var totals: List[Int]
    var cancelled: Int
    var save_prefix: String
    var saved: Int

    def __init__(out self, save_prefix: String = ""):
        self.ids = List[Int]()
        self.totals = List[Int]()
        self.cancelled = 0
        self.save_prefix = save_prefix
        self.saved = 0

    def _slot(mut self, id: Int) -> Int:
        for i in range(len(self.ids)):
            if self.ids[i] == id:
                return i
        self.ids.append(id)
        self.totals.append(0)
        return len(self.ids) - 1

    def on_message(
        mut self,
        path: String,
        stream_id: Int,
        msg: Span[UInt8, _],
        mut replies: List[List[UInt8]],
    ) raises -> Int:
        if path == "/t.E/Unary":
            replies.append(List[UInt8](msg))
            return 0
        if path == "/t.E/Bidi":
            replies.append(List[UInt8](msg))
            return -1
        if path == "/t.E/ClientStream":
            var s = self._slot(stream_id)
            self.totals[s] += len(msg)
            return -1
        if path == "/t.E/ServerStream":
            var n = 0
            for b in msg:
                n = n * 10 + Int(b) - 48
            for k in range(n):
                var r = List[UInt8](length=1000, fill=UInt8(k & 0xFF))
                replies.append(r^)
            return 0
        if path == "/t.E/Fail":
            raise Error("grpc:5:missing thing 100%")
        if path == "/t.E/Slow":
            return -1
        if path == "/t.E/Big":
            var r = List[UInt8](length=3000000, fill=7)
            replies.append(r^)
            return 0
        if path.startswith("/opentelemetry.proto.collector."):
            if self.save_prefix.byte_length() > 0:
                with open(self.save_prefix + String(self.saved) + ".bin", "w") as f:
                    f.write_bytes(msg)
                with open(self.save_prefix + String(self.saved) + ".meta", "w") as f:
                    f.write(path + " n=" + String(len(msg)) + "\n")
            self.saved += 1
            replies.append(List[UInt8]())  # empty Export*ServiceResponse
            return 0
        raise Error("grpc:12:unknown " + path)

    def on_stream_end(
        mut self,
        path: String,
        stream_id: Int,
        mut replies: List[List[UInt8]],
        cancelled: Bool,
    ) raises -> Int:
        if cancelled:
            self.cancelled += 1
            return 0
        if path == "/t.E/ClientStream":
            var s = self._slot(stream_id)
            var t = String(self.totals[s])
            var r = List[UInt8]()
            append_str(r, t)
            replies.append(r^)
        return 0
