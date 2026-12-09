"""OTAP-TRACE-EXP-001: exporter streams spans over gRPC; a real server decodes
every payload with pyarrow (multi-batch stream, schema once per payload type).
OTAP-TRACE-EXP-002: retryable nack reconnects with a schema reset and delivers.
OTAP-TRACE-EXP-003: same over TLS."""

from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.trace import Span, SpanEvent, SpanLink
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.pyref.harness import check, sh, sleep_ms, stop_server, ca_path


def start(name: String, extra: String) raises -> Int:
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -rf " + prefix + ".port " + prefix + ".pid " + prefix + "_out")
    _ = sh(
        "python3 tests/pyref/otap_trace_server.py --name "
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


def ident(n: Int, seed: Int) -> List[UInt8]:
    var b = List[UInt8]()
    for i in range(n):
        b.append(UInt8((seed + i) & 255))
    return b^


def fill(mut ex: OtapTraceExporter, n: Int) raises:
    for i in range(n):
        var s = Span("span-" + String(i), ident(16, i), ident(8, i))
        s.start_time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        s.end_time_unix_nano = s.start_time_unix_nano + 100
        s.attributes.append(KeyValue("n", AnyValue(i)))
        var ev = SpanEvent("ev", s.start_time_unix_nano + 1)
        ev.attributes.append(KeyValue("e", AnyValue(i)))
        s.events.append(ev^)
        var lk = SpanLink(ident(16, 99), ident(8, 99))
        lk.attributes.append(KeyValue("l", AnyValue(i)))
        s.links.append(lk^)
        ex.emit(s^)


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))

    var port = start("otrace1", "")
    var ex = OtapTraceExporter("127.0.0.1", port, res, batch_size=4)
    fill(ex, 10)
    ex.shutdown()
    check(
        ex.exported == 10 and ex.dropped == 0, "EXP-001 exported " + String(ex.exported)
    )
    stop_server("otrace1")
    check(
        sh(
            "python3 -I tests/pyref/check_otap_trace_out.py /tmp/mojo_otel_otrace1_out"
            " 0 10"
        )
        == 0,
        "EXP-001 decode",
    )
    print("OTAP-TRACE-EXP-001 ok")

    port = start("otrace2", "--fail-first 2")
    var ex2 = OtapTraceExporter("127.0.0.1", port, res, batch_size=100)
    fill(ex2, 5)
    ex2.shutdown()
    check(
        ex2.exported == 5 and ex2.dropped == 0,
        "EXP-002 exported " + String(ex2.exported),
    )
    check(ex2.reconnects == 2, "EXP-002 reconnects " + String(ex2.reconnects))
    stop_server("otrace2")
    check(
        sh(
            "python3 -I tests/pyref/check_otap_trace_out.py"
            " /tmp/mojo_otel_otrace2_out 2 5"
        )
        == 0,
        "EXP-002 decode",
    )
    print("OTAP-TRACE-EXP-002 ok")

    port = start("otrace3", "--tls")
    var ex3 = OtapTraceExporter(
        "127.0.0.1", port, res, use_tls=True, ca_file=ca_path("otrace3"), batch_size=3
    )
    fill(ex3, 7)
    ex3.shutdown()
    check(ex3.exported == 7, "EXP-003 exported " + String(ex3.exported))
    stop_server("otrace3")
    check(
        sh(
            "python3 -I tests/pyref/check_otap_trace_out.py"
            " /tmp/mojo_otel_otrace3_out 0 7"
        )
        == 0,
        "EXP-003 decode",
    )
    print("OTAP-TRACE-EXP-003 ok")
