"""OTAP-METRIC-EXP-001: metric exporter streams metrics over gRPC; a real
server decodes them with pyarrow (multi-batch stream, schema once).
OTAP-METRIC-EXP-002: retryable nack reconnects with a schema reset and
delivers. OTAP-METRIC-EXP-003: same over TLS."""

from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.pyref.harness import check, sh, sleep_ms, stop_server, ca_path
from tests.pyref.metrics_data import make_metrics


def start(name: String, extra: String) raises -> Int:
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -rf " + prefix + ".port " + prefix + ".pid " + prefix + "_out")
    _ = sh(
        "python3 tests/pyref/otap_metric_server.py --name "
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


def fill(mut ex: OtapMetricExporter, batches: Int) raises:
    """Each reference batch is 5 metrics; the exporter's batch_size = 5."""
    for b in range(batches):
        for m in make_metrics(b):
            ex.emit(m.copy())


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))

    var port = start("ometric1", "")
    var ex = OtapMetricExporter("127.0.0.1", port, res, batch_size=5)
    fill(ex, 3)
    ex.shutdown()
    check(
        ex.exported == 15 and ex.dropped == 0, "EXP-001 exported " + String(ex.exported)
    )
    stop_server("ometric1")
    check(
        sh(
            "python3 -I tests/pyref/check_otap_metric_out.py"
            " /tmp/mojo_otel_ometric1_out 0 0 3"
        )
        == 0,
        "EXP-001 decode",
    )
    print("OTAP-METRIC-EXP-001 ok")

    port = start("ometric2", "--fail-first 2")
    var ex2 = OtapMetricExporter("127.0.0.1", port, res, batch_size=100)
    fill(ex2, 1)
    ex2.shutdown()
    check(
        ex2.exported == 5 and ex2.dropped == 0,
        "EXP-002 exported " + String(ex2.exported),
    )
    check(ex2.reconnects == 2, "EXP-002 reconnects " + String(ex2.reconnects))
    stop_server("ometric2")
    check(
        sh(
            "python3 -I tests/pyref/check_otap_metric_out.py"
            " /tmp/mojo_otel_ometric2_out 2 0 1"
        )
        == 0,
        "EXP-002 decode",
    )
    print("OTAP-METRIC-EXP-002 ok")

    port = start("ometric3", "--tls")
    var ex3 = OtapMetricExporter(
        "127.0.0.1", port, res, use_tls=True, ca_file=ca_path("ometric3"), batch_size=5
    )
    fill(ex3, 2)
    ex3.shutdown()
    check(ex3.exported == 10, "EXP-003 exported " + String(ex3.exported))
    stop_server("ometric3")
    check(
        sh(
            "python3 -I tests/pyref/check_otap_metric_out.py"
            " /tmp/mojo_otel_ometric3_out 0 0 2"
        )
        == 0,
        "EXP-003 decode",
    )
    print("OTAP-METRIC-EXP-003 ok")
