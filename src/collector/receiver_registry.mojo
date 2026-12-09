"""Receiver registry: config type name -> concrete struct (tagged union)."""

from std.utils import Variant

from mojo_otel.collector.auth import resolve_auth
from mojo_otel.collector.config import CollectorConfig, ComponentDef
from mojo_otel.collector.filelog import FilelogReceiver
from mojo_otel.collector.netrecv import NetReceiver
from mojo_otel.collector.promrecv import PrometheusReceiver
from mojo_otel.collector.receivers import Inbound, TestdataReceiver
from mojo_otel.server.sock import PollFd

comptime ReceiverVariant = Variant[
    TestdataReceiver, NetReceiver, FilelogReceiver, PrometheusReceiver
]


def receiver_single_instance(type_name: String) -> Bool:
    """True for receivers that must run in one worker only (they own a
    non-shareable resource or generate data): `testdata`. Network receivers
    bind with SO_REUSEPORT and run in every worker."""
    return (
        type_name == "testdata" or type_name == "filelog" or type_name == "prometheus"
    )


def build_receiver(d: ComponentDef) raises -> ReceiverVariant:
    try:
        if d.type_name == "testdata":
            return ReceiverVariant(TestdataReceiver.from_config(d.settings))
        if d.type_name == "filelog":
            return ReceiverVariant(FilelogReceiver.from_config(d.settings))
        if d.type_name == "prometheus":
            return ReceiverVariant(PrometheusReceiver.from_config(d.settings))
        if d.type_name == "otlp" or d.type_name == "otelarrow":
            return ReceiverVariant(NetReceiver.from_config(d.type_name, d.settings))
    except e:
        raise Error("receiver '" + d.id + "': " + String(e))
    raise Error("receiver '" + d.id + "': unknown type '" + d.type_name + "'")


def rx_bind(mut v: ReceiverVariant, engine_addr: Int, index: Int):
    if v.isa[NetReceiver]():
        v[NetReceiver].bind(engine_addr, index)


def rx_start(mut v: ReceiverVariant) raises:
    if v.isa[TestdataReceiver]():
        v[TestdataReceiver].start()
    elif v.isa[FilelogReceiver]():
        v[FilelogReceiver].start()
    elif v.isa[PrometheusReceiver]():
        v[PrometheusReceiver].start()
    else:
        v[NetReceiver].start()


def rx_fds(v: ReceiverVariant, mut out: List[PollFd]):
    if v.isa[NetReceiver]():
        v[NetReceiver].fds(out)


def rx_service(
    mut v: ReceiverVariant, ready: List[PollFd], mut inbox: List[Inbound]
) raises:
    if v.isa[NetReceiver]():
        v[NetReceiver].service(ready, inbox)


def rx_complete(
    mut v: ReceiverVariant, token: Int, accepted: Bool, message: String
) raises:
    if v.isa[TestdataReceiver]():
        v[TestdataReceiver].complete(token, accepted, message)
    elif v.isa[FilelogReceiver]():
        v[FilelogReceiver].complete(token, accepted, message)
    elif v.isa[PrometheusReceiver]():
        v[PrometheusReceiver].complete(token, accepted, message)


def rx_tick(mut v: ReceiverVariant, now_ms: Int, mut inbox: List[Inbound]):
    if v.isa[TestdataReceiver]():
        v[TestdataReceiver].tick(now_ms, inbox)
    elif v.isa[FilelogReceiver]():
        v[FilelogReceiver].tick(now_ms, inbox)
    elif v.isa[PrometheusReceiver]():
        v[PrometheusReceiver].tick(now_ms, inbox)


def rx_deadline(v: ReceiverVariant) -> Int:
    if v.isa[TestdataReceiver]():
        return v[TestdataReceiver].next_deadline_ms()
    if v.isa[FilelogReceiver]():
        return v[FilelogReceiver].next_deadline_ms()
    if v.isa[PrometheusReceiver]():
        return v[PrometheusReceiver].next_deadline_ms()
    return v[NetReceiver].next_deadline_ms()


def rx_finished(v: ReceiverVariant) -> Bool:
    if v.isa[TestdataReceiver]():
        return v[TestdataReceiver].finished()
    if v.isa[FilelogReceiver]() or v.isa[PrometheusReceiver]():
        return False
    return False


def rx_shutdown(mut v: ReceiverVariant):
    if v.isa[NetReceiver]():
        v[NetReceiver].shutdown()
    elif v.isa[FilelogReceiver]():
        v[FilelogReceiver].shutdown()
    elif v.isa[PrometheusReceiver]():
        v[PrometheusReceiver].shutdown()


def attach_receiver_auth(
    cfg: CollectorConfig, d: ComponentDef, mut v: ReceiverVariant
) raises:
    """`protocols.http|grpc.auth.authenticator` of an otlp/otelarrow receiver."""
    if not v.isa[NetReceiver]():
        return
    try:
        var prot = d.settings.get("protocols")
        v[NetReceiver].grpc_auth = resolve_auth(cfg, prot.get("grpc"), "grpc", True)
        v[NetReceiver].http_auth = resolve_auth(cfg, prot.get("http"), "http", True)
    except e:
        raise Error("receiver '" + d.id + "': " + String(e))
