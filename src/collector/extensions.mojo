"""Extensions (COL-100..COL-109): `health_check`.

Served by src/server's HttpServer on the shared poll loop: `GET <path>`
answers 200 with {"status":"Server available","upSince_ms":..,"uptime_ms":..}.
Settings: endpoint (default 0.0.0.0:13133), path (default /), tls cert/key."""

from std.utils import Variant

from mojo_otel.collector.config import ComponentDef
from mojo_otel.collector.netrecv import split_endpoint
from mojo_otel.collector.util import mono_ms
from mojo_otel.collector.yaml import Node
from mojo_otel.server.http1 import HttpConfig, HttpHandler, HttpRequest, HttpResponse, HttpServer
from mojo_otel.server.sock import PollFd


struct HealthHandler(HttpHandler):
    var path: String
    var started_ms: Int

    def __init__(out self, path: String):
        self.path = path
        self.started_ms = mono_ms()

    def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        if req.path != self.path:
            resp.status = 404
            resp.set_text("not found")
            return
        resp.status = 200
        resp.set_header("content-type", "application/json")
        resp.set_text('{"status":"Server available","uptime_ms":' + String(mono_ms() - self.started_ms) + "}")


struct HealthCheck(Movable):
    var host: String
    var port: Int
    var path: String
    var srv: List[HttpServer[HealthHandler]]

    def __init__(out self, host: String, port: Int, path: String):
        self.host = host
        self.port = port
        self.path = path
        self.srv = List[HttpServer[HealthHandler]]()

    @staticmethod
    def from_config(n: Node) raises -> HealthCheck:
        var hp = split_endpoint(n.str_("endpoint", "0.0.0.0:13133"), "0.0.0.0", 13133)
        return HealthCheck(hp[0], hp[1], n.str_("path", "/"))

    def start(mut self, now_ms: Int) raises:
        try:
            self.srv.append(HttpServer[HealthHandler](HealthHandler(self.path), self.host, self.port))
        except e:
            raise Error("health_check: cannot listen on " + self.host + ":" + String(self.port) + ": " + String(e))

    def fds(self, mut out: List[PollFd]):
        for i in range(len(self.srv)):
            self.srv[i].fds(out)

    def service(mut self, ready: List[PollFd]) raises:
        for i in range(len(self.srv)):
            self.srv[i].service(ready)

    def shutdown(mut self):
        for i in range(len(self.srv)):
            self.srv[i].close()
        self.srv = List[HttpServer[HealthHandler]]()


comptime ExtensionVariant = Variant[HealthCheck]


def build_extension(d: ComponentDef) raises -> ExtensionVariant:
    try:
        if d.type_name == "health_check":
            return ExtensionVariant(HealthCheck.from_config(d.settings))
    except e:
        raise Error("extension '" + d.id + "': " + String(e))
    raise Error("extension '" + d.id + "': unknown type '" + d.type_name + "'")
