"""Receiver registry: config type name -> concrete struct (tagged union)."""

from std.utils import Variant

from mojo_otel.collector.config import ComponentDef
from mojo_otel.collector.netrecv import NetReceiver
from mojo_otel.collector.receivers import Inbound, TestdataReceiver
from mojo_otel.server.sock import PollFd

comptime ReceiverVariant = Variant[TestdataReceiver, NetReceiver]


def build_receiver(d: ComponentDef) raises -> ReceiverVariant:
    try:
        if d.type_name == "testdata":
            return ReceiverVariant(TestdataReceiver.from_config(d.settings))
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
    else:
        v[NetReceiver].start()


def rx_fds(v: ReceiverVariant, mut out: List[PollFd]):
    if v.isa[NetReceiver]():
        v[NetReceiver].fds(out)


def rx_service(mut v: ReceiverVariant, ready: List[PollFd], mut inbox: List[Inbound]) raises:
    if v.isa[NetReceiver]():
        v[NetReceiver].service(ready, inbox)


def rx_complete(mut v: ReceiverVariant, token: Int, accepted: Bool, message: String) raises:
    if v.isa[TestdataReceiver]():
        v[TestdataReceiver].complete(token, accepted, message)


def rx_tick(mut v: ReceiverVariant, now_ms: Int, mut inbox: List[Inbound]):
    if v.isa[TestdataReceiver]():
        v[TestdataReceiver].tick(now_ms, inbox)


def rx_deadline(v: ReceiverVariant) -> Int:
    if v.isa[TestdataReceiver]():
        return v[TestdataReceiver].next_deadline_ms()
    return v[NetReceiver].next_deadline_ms()


def rx_finished(v: ReceiverVariant) -> Bool:
    if v.isa[TestdataReceiver]():
        return v[TestdataReceiver].finished()
    return False


def rx_shutdown(mut v: ReceiverVariant):
    if v.isa[NetReceiver]():
        v[NetReceiver].shutdown()
