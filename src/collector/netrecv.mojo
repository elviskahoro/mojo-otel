"""Network receivers (COL-090..COL-099): `otlp` (gRPC + HTTP) and `otelarrow`
(gRPC: OTAP Arrow streams plus plain OTLP unary), on the shared poll loop.

The servers (src/server) call synchronous handlers; a handler reaches the
`Engine` through its address (set by `Collector.start` via `bind`) and answers
from `Engine.dispatch`: accepted -> OK / 200, refused by a pipeline ->
UNAVAILABLE / 503 + Retry-After (retryable), undecodable -> INVALID_ARGUMENT /
400. Config (real collector shape):

    otlp:      protocols: {grpc: {endpoint, tls: {cert_file, key_file}, max_recv_msg_size_mib},
                           http: {endpoint, tls: {cert_file, key_file}}}
    otelarrow: protocols: {grpc: {endpoint, tls: {...}, max_recv_msg_size_mib}}

HTTP: POST /v1/logs|traces|metrics, `application/x-protobuf` or
`application/json`, gzip request bodies. gRPC: the three `Export` unary methods
and the three OTAP Arrow* bidi streams (otelarrow only). An OTAP stream gets
one decoder state (OtapDecodeState) and each batch is acked with a BatchStatus.
"""

from mojo_otel.collector.auth import AuthSpec
from mojo_otel.collector.batch import Batch
from mojo_otel.collector.config import ComponentDef
from mojo_otel.collector.engine import Engine
from mojo_otel.collector.otlp_json_in import (
    decode_logs_json,
    decode_metrics_json,
    decode_traces_json,
)
from mojo_otel.collector.receivers import Inbound, Receiver
from mojo_otel.collector.util import (
    find_at,
    from_bytes,
    lower,
    mono_ms,
    starts_with,
    sub,
)
from mojo_otel.collector.yaml import Node
from mojo_otel.otap.decode.logs import decode_logs
from mojo_otel.otap.decode.metrics import decode_metrics
from mojo_otel.otap.decode.state import OtapDecodeState, status_invalid, status_ok
from mojo_otel.otap.decode.traces import decode_traces
from mojo_otel.otlp.proto_logs import decode_logs_request, encode_logs_response
from mojo_otel.otlp.proto_metrics import decode_metrics_request, encode_metrics_response
from mojo_otel.otlp.proto_traces import decode_traces_request, encode_traces_response
from mojo_otel.proto.arrow import BatchArrowRecords, BatchStatus, STATUS_UNAVAILABLE
from mojo_otel.server.grpc import GrpcConfig, GrpcHandler, GrpcServer
from mojo_otel.server.http1 import (
    HttpConfig,
    HttpHandler,
    HttpRequest,
    HttpResponse,
    HttpServer,
)
from mojo_otel.server.sock import PollFd
from mojo_otel.server.tls import ALPN_H2, ALPN_HTTP1, TlsCtx

comptime LOGS_EXPORT = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
comptime TRACES_EXPORT = "/opentelemetry.proto.collector.trace.v1.TraceService/Export"
comptime METRICS_EXPORT = (
    "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export"
)
comptime ARROW_LOGS = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs"
)
comptime ARROW_TRACES = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowTracesService/ArrowTraces"
)
comptime ARROW_METRICS = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowMetricsService/ArrowMetrics"
)


def _engine(addr: Int) -> Pointer[Engine, MutAnyOrigin]:
    return Pointer[Engine, MutAnyOrigin](unsafe_from_address=addr)


struct RxGrpcHandler(GrpcHandler):
    var engine_addr: Int
    var rx_index: Int
    var otlp: Bool
    var budget_addr: Int  # SEC-100
    var arrow: Bool
    var stream_ids: List[Int]
    var states: List[OtapDecodeState]
    var auth: AuthSpec

    def __init__(out self, otlp: Bool, arrow: Bool):
        self.auth = AuthSpec()
        self.engine_addr = 0
        self.rx_index = 0
        self.otlp = otlp
        self.budget_addr = 0
        self.arrow = arrow
        self.stream_ids = List[Int]()
        self.states = List[OtapDecodeState]()

    def authorize(mut self, authorization: String) raises -> Bool:
        return not self.auth.enabled() or self.auth.check(authorization)

    def _state(mut self, stream_id: Int) -> Int:
        for i in range(len(self.stream_ids)):
            if self.stream_ids[i] == stream_id:
                return i
        self.stream_ids.append(stream_id)
        var st = OtapDecodeState()
        st.budget_addr = self.budget_addr
        self.states.append(st^)
        return len(self.stream_ids) - 1

    def on_message(
        mut self,
        path: String,
        stream_id: Int,
        msg: Span[UInt8, _],
        mut replies: List[List[UInt8]],
    ) raises -> Int:
        var now = mono_ms()
        var b = Batch()
        if self.otlp and (
            path == LOGS_EXPORT or path == TRACES_EXPORT or path == METRICS_EXPORT
        ):
            try:
                if path == LOGS_EXPORT:
                    b.logs = decode_logs_request(msg)
                elif path == TRACES_EXPORT:
                    b.spans = decode_traces_request(msg)
                else:
                    b.metrics = decode_metrics_request(msg)
            except e:
                raise Error("grpc:3:cannot decode request: " + String(e))
            var r = _engine(self.engine_addr)[].dispatch(self.rx_index, b^, now, 1)
            if not r[0]:
                raise Error("grpc:14:" + r[1])
            if path == LOGS_EXPORT:
                replies.append(encode_logs_response())
            elif path == TRACES_EXPORT:
                replies.append(encode_traces_response())
            else:
                replies.append(encode_metrics_response())
            return 0
        if self.arrow and (
            path == ARROW_LOGS or path == ARROW_TRACES or path == ARROW_METRICS
        ):
            var bar: BatchArrowRecords
            try:
                bar = BatchArrowRecords.decode(msg)
            except e:
                raise Error("grpc:3:cannot decode BatchArrowRecords: " + String(e))
            var si = self._state(stream_id)
            try:
                if path == ARROW_LOGS:
                    b.logs = decode_logs(bar, self.states[si])
                elif path == ARROW_TRACES:
                    b.spans = decode_traces(bar, self.states[si])
                else:
                    b.metrics = decode_metrics(bar, self.states[si])
            except e:
                replies.append(status_invalid(bar, String(e)).encode())
                return -1
            var r = _engine(self.engine_addr)[].dispatch(self.rx_index, b^, now, 1)
            if r[0]:
                replies.append(status_ok(bar).encode())
            else:
                var st = BatchStatus()
                st.batch_id = bar.batch_id
                st.status_code = STATUS_UNAVAILABLE
                st.status_message = r[1]
                replies.append(st.encode())
            return -1
        raise Error("grpc:12:unknown method " + path)

    def on_stream_end(
        mut self,
        path: String,
        stream_id: Int,
        mut replies: List[List[UInt8]],
        cancelled: Bool,
    ) raises -> Int:
        for i in range(len(self.stream_ids)):
            if self.stream_ids[i] == stream_id:
                _ = self.stream_ids.pop(i)
                _ = self.states.pop(i)
                break
        return 0


struct RxHttpHandler(HttpHandler):
    var engine_addr: Int
    var rx_index: Int
    var auth: AuthSpec

    def __init__(out self):
        self.auth = AuthSpec()
        self.engine_addr = 0
        self.rx_index = 0

    def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        if self.auth.enabled() and not self.auth.check(req.header("authorization")):
            resp.status = 401
            resp.set_header("www-authenticate", self.auth.challenge())
            resp.set_text("authentication failed")
            return
        var sig = -1
        if req.path == "/v1/logs":
            sig = 0
        elif req.path == "/v1/traces":
            sig = 1
        elif req.path == "/v1/metrics":
            sig = 2
        if sig < 0:
            resp.status = 404
            resp.set_text("not found")
            return
        if req.method != "POST":
            resp.status = 405
            resp.set_header("allow", "POST")
            resp.set_text("method not allowed")
            return
        var ct = lower(req.header("content-type"))
        var is_json = starts_with(ct, "application/json")
        if not is_json and not starts_with(ct, "application/x-protobuf"):
            resp.status = 415
            resp.set_text("unsupported content type '" + ct + "'")
            return
        var b = Batch()
        try:
            if is_json:
                var text = from_bytes(req.body)
                if sig == 0:
                    b.logs = decode_logs_json(text)
                elif sig == 1:
                    b.spans = decode_traces_json(text)
                else:
                    b.metrics = decode_metrics_json(text)
            else:
                if sig == 0:
                    b.logs = decode_logs_request(Span(req.body))
                elif sig == 1:
                    b.spans = decode_traces_request(Span(req.body))
                else:
                    b.metrics = decode_metrics_request(Span(req.body))
        except e:
            resp.status = 400
            resp.set_text("cannot decode request: " + String(e))
            return
        var r = _engine(self.engine_addr)[].dispatch(self.rx_index, b^, mono_ms(), 2)
        if not r[0]:
            resp.status = 503
            resp.set_header("retry-after", "1")
            resp.set_text(r[1])
            return
        resp.status = 200
        if is_json:
            resp.set_header("content-type", "application/json")
            resp.set_text("{}")
        else:
            resp.set_header("content-type", "application/x-protobuf")
            if sig == 0:
                resp.body = encode_logs_response()
            elif sig == 1:
                resp.body = encode_traces_response()
            else:
                resp.body = encode_metrics_response()


def split_endpoint(
    ep: String, default_host: String, default_port: Int
) raises -> Tuple[String, Int]:
    """`host:port`, `:port` (all interfaces) or `port`-less host."""
    var e = ep
    if e == "":
        return (default_host, default_port)
    var c = find_at(e, ":")
    var host = e
    var port = default_port
    if c >= 0:
        host = sub(e, 0, c)
        var ps = sub(e, c + 1, e.byte_length())
        if ps.byte_length() == 0:
            raise Error("endpoint '" + ep + "' has an empty port")
        port = Int(atol(ps))
    if host == "" or host == "0.0.0.0":
        host = "0.0.0.0"
    elif host == "localhost":
        host = "127.0.0.1"
    return (host, port)


struct NetReceiver(Receiver):
    var kind: String  # "otlp" | "otelarrow"
    var grpc_on: Bool
    var grpc_host: String
    var grpc_port: Int
    var grpc_cert: String
    var grpc_key: String
    var grpc_max_mib: Int
    var http_on: Bool
    var http_host: String
    var http_port: Int
    var http_cert: String
    var http_key: String
    var engine_addr: Int
    var rx_index: Int
    var grpc: List[GrpcServer[RxGrpcHandler]]
    var http: List[HttpServer[RxHttpHandler]]
    var grpc_auth: AuthSpec
    var http_auth: AuthSpec

    def __init__(out self, kind: String):
        self.grpc_auth = AuthSpec()
        self.http_auth = AuthSpec()
        self.kind = kind
        self.grpc_on = False
        self.grpc_host = "127.0.0.1"
        self.grpc_port = 4317
        self.grpc_cert = ""
        self.grpc_key = ""
        self.grpc_max_mib = 4
        self.http_on = False
        self.http_host = "127.0.0.1"
        self.http_port = 4318
        self.http_cert = ""
        self.http_key = ""
        self.engine_addr = 0
        self.rx_index = 0
        self.grpc = List[GrpcServer[RxGrpcHandler]]()
        self.http = List[HttpServer[RxHttpHandler]]()

    @staticmethod
    def from_config(kind: String, n: Node) raises -> NetReceiver:
        var r = NetReceiver(kind)
        var protos = n.get("protocols")
        if not protos.is_map() or len(protos.keys) == 0:
            raise Error(
                "'protocols' must enable at least one of grpc"
                + (", http" if kind == "otlp" else "")
                + " (e.g. protocols: {grpc: {endpoint: 0.0.0.0:4317}})"
            )
        for i in range(len(protos.keys)):
            var k = protos.keys[i]
            if k == "grpc":
                r.grpc_on = True
                var g = protos.at(i)
                var hp = split_endpoint(g.str_("endpoint"), "127.0.0.1", 4317)
                r.grpc_host = hp[0]
                r.grpc_port = hp[1]
                var tls = g.get("tls")
                r.grpc_cert = tls.str_("cert_file")
                r.grpc_key = tls.str_("key_file")
                if (r.grpc_cert == "") != (r.grpc_key == ""):
                    raise Error("grpc tls needs both cert_file and key_file")
                r.grpc_max_mib = g.int_("max_recv_msg_size_mib", 4)
            elif k == "http" and kind == "otlp":
                r.http_on = True
                var h = protos.at(i)
                var hp = split_endpoint(h.str_("endpoint"), "127.0.0.1", 4318)
                r.http_host = hp[0]
                r.http_port = hp[1]
                var tls = h.get("tls")
                r.http_cert = tls.str_("cert_file")
                r.http_key = tls.str_("key_file")
                if (r.http_cert == "") != (r.http_key == ""):
                    raise Error("http tls needs both cert_file and key_file")
            else:
                raise Error(
                    "unknown protocol '"
                    + k
                    + "' (supported: grpc"
                    + (", http" if kind == "otlp" else "")
                    + ")"
                )
        return r^

    def bind(mut self, engine_addr: Int, index: Int):
        self.engine_addr = engine_addr
        self.rx_index = index

    def start(mut self) raises:
        if self.grpc_on:
            var h = RxGrpcHandler(True, self.kind == "otelarrow")
            h.auth = self.grpc_auth.copy()
            h.engine_addr = self.engine_addr
            h.rx_index = self.rx_index
            var cfg = GrpcConfig()
            var ba = _engine(self.engine_addr)[].budget.addr()
            h.budget_addr = ba
            cfg.budget_addr = ba
            cfg.max_recv_msg_bytes = self.grpc_max_mib * 1048576
            try:
                if self.grpc_cert != "":
                    self.grpc.append(
                        GrpcServer[RxGrpcHandler](
                            h^,
                            self.grpc_host,
                            self.grpc_port,
                            TlsCtx(self.grpc_cert, self.grpc_key, ALPN_H2),
                            cfg,
                        )
                    )
                else:
                    self.grpc.append(
                        GrpcServer[RxGrpcHandler](
                            h^, self.grpc_host, self.grpc_port, cfg
                        )
                    )
            except e:
                raise Error(
                    "cannot start grpc listener on "
                    + self.grpc_host
                    + ":"
                    + String(self.grpc_port)
                    + ": "
                    + String(e)
                )
        if self.http_on:
            var h = RxHttpHandler()
            h.auth = self.http_auth.copy()
            h.engine_addr = self.engine_addr
            h.rx_index = self.rx_index
            var cfg = HttpConfig()
            cfg.budget_addr = _engine(self.engine_addr)[].budget.addr()
            cfg.max_body_bytes = 16 * 1048576
            try:
                if self.http_cert != "":
                    self.http.append(
                        HttpServer[RxHttpHandler](
                            h^,
                            self.http_host,
                            self.http_port,
                            TlsCtx(self.http_cert, self.http_key, ALPN_HTTP1),
                            cfg,
                        )
                    )
                else:
                    self.http.append(
                        HttpServer[RxHttpHandler](
                            h^, self.http_host, self.http_port, cfg
                        )
                    )
            except e:
                raise Error(
                    "cannot start http listener on "
                    + self.http_host
                    + ":"
                    + String(self.http_port)
                    + ": "
                    + String(e)
                )

    def fds(self, mut out: List[PollFd]):
        for i in range(len(self.grpc)):
            self.grpc[i].fds(out)
        for i in range(len(self.http)):
            self.http[i].fds(out)

    def service(mut self, ready: List[PollFd], mut inbox: List[Inbound]) raises:
        for i in range(len(self.grpc)):
            self.grpc[i].service(ready)
        for i in range(len(self.http)):
            self.http[i].service(ready)

    def complete(mut self, token: Int, accepted: Bool, message: String) raises:
        pass

    def tick(mut self, now_ms: Int, mut inbox: List[Inbound]):
        pass

    def next_deadline_ms(self) -> Int:
        var t = -1
        for i in range(len(self.grpc)):
            var x = self.grpc[i].next_timeout_ms()
            if x >= 0 and (t < 0 or x < t):
                t = x
        for i in range(len(self.http)):
            var x = self.http[i].next_timeout_ms()
            if x >= 0 and (t < 0 or x < t):
                t = x
        return -1 if t < 0 else mono_ms() + t

    def finished(self) -> Bool:
        return False

    def shutdown(mut self):
        for i in range(len(self.grpc)):
            self.grpc[i].shutdown()
            self.grpc[i].close()
        for i in range(len(self.http)):
            self.http[i].close()
        self.grpc = List[GrpcServer[RxGrpcHandler]]()
        self.http = List[HttpServer[RxHttpHandler]]()

    def grpc_bound_port(self) -> Int:
        return self.grpc[0].port() if len(self.grpc) > 0 else -1

    def http_bound_port(self) -> Int:
        return self.http[0].port() if len(self.http) > 0 else -1
