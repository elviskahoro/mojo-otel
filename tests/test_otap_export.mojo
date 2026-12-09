"""OTAP-EXP-001: exporter streams logs over gRPC; a real server decodes them
with pyarrow (multi-batch stream, schema once). OTAP-EXP-002: retryable nack
reconnects with a schema reset and delivers. OTAP-EXP-003: same over TLS."""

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
        r.attributes.append(KeyValue("n", AnyValue(i)))
        ex.emit(r^)


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))

    var port = start("otap1", "")
    var ex = OtapLogExporter("127.0.0.1", port, res, batch_size=4)
    fill(ex, 10)
    ex.shutdown()
    check(
        ex.exported == 10 and ex.dropped == 0, "EXP-001 exported " + String(ex.exported)
    )
    stop_server("otap1")
    check(
        sh("python3 -I tests/pyref/check_otap_out.py /tmp/mojo_otel_otap1_out 0 10")
        == 0,
        "EXP-001 decode",
    )
    print("OTAP-EXP-001 ok")

    port = start("otap2", "--fail-first 2")
    var ex2 = OtapLogExporter("127.0.0.1", port, res, batch_size=100)
    fill(ex2, 5)
    ex2.shutdown()
    check(
        ex2.exported == 5 and ex2.dropped == 0,
        "EXP-002 exported " + String(ex2.exported),
    )
    check(ex2.reconnects == 2, "EXP-002 reconnects " + String(ex2.reconnects))
    stop_server("otap2")
    check(
        sh("python3 -I tests/pyref/check_otap_out.py /tmp/mojo_otel_otap2_out 2 5")
        == 0,
        "EXP-002 decode",
    )
    print("OTAP-EXP-002 ok")

    port = start("otap3", "--tls")
    var ex3 = OtapLogExporter(
        "127.0.0.1", port, res, use_tls=True, ca_file=ca_path("otap3"), batch_size=3
    )
    fill(ex3, 7)
    ex3.shutdown()
    check(ex3.exported == 7, "EXP-003 exported " + String(ex3.exported))
    stop_server("otap3")
    check(
        sh("python3 -I tests/pyref/check_otap_out.py /tmp/mojo_otel_otap3_out 0 7")
        == 0,
        "EXP-003 decode",
    )
    print("OTAP-EXP-003 ok")
