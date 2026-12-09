"""GRPC-030..GRPC-031: OTAP-shaped ArrowLogs stream: Mojo BatchArrowRecords
encoded by src/proto, decoded by protobuf in a grpcio server, which answers
with BatchStatus acks decoded by src/proto."""

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    BatchStatus,
    PAYLOAD_LOGS,
    PAYLOAD_LOG_ATTRS,
    STATUS_OK,
)
from tests.pyref.harness import check, payload, start_grpc_server, stop_server

comptime PATH = "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs"


def batch(id: Int, record_bytes: Int) -> BatchArrowRecords:
    var b = BatchArrowRecords()
    b.batch_id = Int64(id)
    b.arrow_payloads.append(
        ArrowPayload("logs-schema", PAYLOAD_LOGS, payload(record_bytes, id))
    )
    b.arrow_payloads.append(
        ArrowPayload("attrs-schema", PAYLOAD_LOG_ATTRS, payload(50, id))
    )
    return b^


def test_030_send_recv_acks(port: Int) raises:
    """GRPC-030: lock-step batches get matching BatchStatus acks (incl. 200KB)."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call(PATH)
    var sizes = [100, 200000, 5000]
    for i in range(len(sizes)):
        var b = batch(i + 1, sizes[i])
        var enc = b.encode()
        ch.send_message(Span(enc))
        var r = List[UInt8]()
        check(ch.recv_message(r), "ack " + String(i))
        var st = BatchStatus.decode(Span(r))
        check(Int(st.batch_id) == i + 1, "batch id echoed")
        check(st.status_code == STATUS_OK, "status OK")
        check(
            st.status_message == "ok:2:" + String(sizes[i] + 50),
            "msg " + st.status_message,
        )
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "grpc ok")
    ch.close()


def test_031_pipelined(port: Int) raises:
    """GRPC-031: 40 batches sent back-to-back, acks arrive in order."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call(PATH)
    for i in range(40):
        var b = batch(100 + i, 3000)
        var enc = b.encode()
        ch.send_message(Span(enc))
    for i in range(40):
        var r = List[UInt8]()
        check(ch.recv_message(r), "ack")
        var st = BatchStatus.decode(Span(r))
        check(Int(st.batch_id) == 100 + i, "ordered ack")
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r) and ch.status_code == 0, "clean end")
    ch.close()


def main() raises:
    var port = start_grpc_server("ga")
    try:
        test_030_send_recv_acks(port)
        test_031_pipelined(port)
    except e:
        stop_server("ga")
        raise e^
    stop_server("ga")
    print("test_grpc_arrow: all passed")
