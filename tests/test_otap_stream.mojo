"""OTAP-STREAM-001: lock-step (max_inflight=1) delivers via the shared stream.
OTAP-STREAM-002: pipelined (max_inflight=8) delivers all records exactly once
and in order. OTAP-STREAM-003: a retryable nack of one in-flight batch resends
only that batch on a new stream (each record exactly once). OTAP-STREAM-004:
a mid-stream disconnect resends unacked batches in order, no double counting.
OTAP-STREAM-005: pipelined over TLS with delayed acks. OTAP-STREAM-006: backoff
with jitter sleeps between retries. OTAP-STREAM-007: non-retryable failure
(unreachable server) drops after max_retries without double counting."""

from std.time import perf_counter_ns

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.harness import check, sh, sleep_ms, stop_server, ca_path


def start(name: String, extra: String) raises -> Int:
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -rf " + prefix + ".port " + prefix + ".pid " + prefix + "_out")
    _ = sh(
        "python3 tests/pyref/otap_server.py --name "
        + name
        + " "
        + extra
        + " > "
        + prefix
        + ".log 2>&1 &"
    )
    for _i in range(300):
        if sh("test -f " + prefix + ".port") == 0:
            with open(prefix + ".port", "r") as f:
                return Int(atol(String(f.read().strip())))
        sleep_ms(50)
    raise Error("server did not start: " + name)


def fill(mut ex: OtapLogExporter, n: Int) raises:
    for i in range(n):
        var r = LogRecord("line " + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        ex.emit(r^)


def verify(name: String, n: Int, mode: String, tag: String) raises:
    stop_server(name)
    check(
        sh(
            "python3 -I tests/pyref/check_otap_stream.py /tmp/mojo_otel_"
            + name
            + "_out "
            + String(n)
            + " "
            + mode
        )
        == 0,
        tag + " decode",
    )
    print(tag + " ok")


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))

    var port = start("ostr1", "")
    var e1 = OtapLogExporter("127.0.0.1", port, res, batch_size=3, max_inflight=1)
    fill(e1, 20)
    e1.shutdown()
    check(
        e1.exported == 20 and e1.dropped == 0 and e1.reconnects == 0,
        "STREAM-001 counters",
    )
    verify("ostr1", 20, "ordered", "OTAP-STREAM-001")

    port = start("ostr2", "--ack-delay-ms 5")
    var e2 = OtapLogExporter("127.0.0.1", port, res, batch_size=2, max_inflight=8)
    fill(e2, 100)
    e2.shutdown()
    check(
        e2.exported == 100 and e2.dropped == 0 and e2.reconnects == 0,
        "STREAM-002 counters " + String(e2.exported),
    )
    verify("ostr2", 100, "ordered", "OTAP-STREAM-002")

    port = start("ostr3", "--nack-id 5 --ack-delay-ms 2")
    var e3 = OtapLogExporter("127.0.0.1", port, res, batch_size=2, max_inflight=8)
    fill(e3, 60)
    e3.shutdown()
    check(
        e3.exported == 60 and e3.dropped == 0 and e3.reconnects == 1,
        "STREAM-003 counters "
        + String(e3.exported)
        + "/"
        + String(e3.dropped)
        + "/"
        + String(e3.reconnects),
    )
    verify("ostr3", 60, "any", "OTAP-STREAM-003")

    port = start("ostr4", "--drop-after 7 --ack-delay-ms 2")
    var e4 = OtapLogExporter("127.0.0.1", port, res, batch_size=2, max_inflight=8)
    fill(e4, 60)
    e4.shutdown()
    check(
        e4.exported == 60 and e4.dropped == 0 and e4.reconnects >= 1,
        "STREAM-004 counters "
        + String(e4.exported)
        + "/"
        + String(e4.dropped)
        + "/"
        + String(e4.reconnects),
    )
    verify("ostr4", 60, "ordered", "OTAP-STREAM-004")

    port = start("ostr5", "--tls --ack-delay-ms 3 --drop-after 9")
    var e5 = OtapLogExporter(
        "127.0.0.1",
        port,
        res,
        use_tls=True,
        ca_file=ca_path("ostr5"),
        batch_size=3,
        max_inflight=8,
    )
    fill(e5, 90)
    e5.shutdown()
    check(
        e5.exported == 90 and e5.dropped == 0,
        "STREAM-005 counters " + String(e5.exported),
    )
    verify("ostr5", 90, "ordered", "OTAP-STREAM-005")

    # 006: two retries with base 20 ms backoff must take >= ~20 ms total.
    port = start("ostr6", "--fail-first 2")
    var e6 = OtapLogExporter(
        "127.0.0.1",
        port,
        res,
        batch_size=100,
        backoff_base_us=40000,
        backoff_max_us=200000,
    )
    fill(e6, 3)
    var t0 = perf_counter_ns()
    e6.shutdown()
    var ms = Int((perf_counter_ns() - t0) // 1_000_000)
    check(e6.exported == 3 and e6.reconnects == 2, "STREAM-006 counters")
    check(ms >= 30, "STREAM-006 backoff slept " + String(ms) + " ms")
    stop_server("ostr6")
    print("OTAP-STREAM-006 ok")

    # 007: unreachable server drops each batch exactly once.
    var e7 = OtapLogExporter(
        "127.0.0.1", 1, res, batch_size=2, max_retries=1, max_inflight=4
    )
    fill(e7, 8)
    e7.shutdown()
    check(
        e7.exported == 0 and e7.dropped == 8,
        "STREAM-007 counters " + String(e7.dropped),
    )
    print("OTAP-STREAM-007 ok")
