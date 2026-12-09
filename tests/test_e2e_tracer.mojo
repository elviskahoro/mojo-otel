"""E2E-TRACER-001 (SDK-TRACE-020): spans created through the Tracer API (parent/
child, kinds, status, attributes of every type, events, links, remote parent
with tracestate, error recording, batching) travel over OTAP to the real
OpenTelemetry Collector; its decoded JSON must match."""

from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.tracer import now_unix_nano
from mojo_otel.sdk.propagation import parse_traceparent, to_hex
from mojo_otel.sdk.trace import SpanKind, StatusCode
from mojo_otel.sdk.tracer import TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/otelcol_tracer_out.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_tracer.yaml >"
        " /tmp/otelcol_tracer.log 2>&1 & echo $! > /tmp/otelcol_tracer.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_tracer.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otelcol_tracer.log")

    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("tracer-e2e")))
    var t0 = now_unix_nano()
    var ex = OtapTraceExporter("127.0.0.1", 14367, res)
    var provider = TracerProvider(ex^, batch_size=4)
    var tracer = provider.tracer("e2e")

    var remote_opt = parse_traceparent(
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", "congo=t61rcWkgMzE"
    )
    var remote = remote_opt.take()
    var manifest = String()

    var root = tracer.start_span("GET /orders", SpanKind.SERVER)
    root.set_attribute("http.method", "GET")
    root.set_attribute("http.status_code", 200)
    root.set_attribute("cache.hit", False)
    root.set_attribute("ratio", 0.75)
    var ea = List[KeyValue]()
    ea.append(KeyValue("key", AnyValue("user:1")))
    root.add_event("cache.miss", ea^)
    var la = List[KeyValue]()
    la.append(KeyValue("link.reason", AnyValue("follows-from")))
    root.add_link(remote, la^)
    var rc = root.context()

    var db = tracer.start_span("db.query", SpanKind.CLIENT, rc)
    db.set_attribute("db.system", "postgres")
    db.record_error("connection reset", "IOError")
    var dc = db.context()

    var ser = tracer.start_span("serialize", SpanKind.INTERNAL, dc)
    ser.set_attribute("bytes", 1024)
    var sc = ser.context()
    ser.end()
    db.end()
    root.set_status(StatusCode.OK)
    root.end()

    with tracer.start_span("handle", SpanKind.CONSUMER, remote) as h:
        h.set_attribute("msg.id", 42)
        manifest += (
            "handle "
            + to_hex(h.context().trace_id)
            + " "
            + to_hex(h.context().span_id)
            + " 00f067aa0ba902b7\n"
        )

    try:
        with tracer.start_span("failing", SpanKind.PRODUCER) as f:
            manifest += (
                "failing "
                + to_hex(f.context().trace_id)
                + " "
                + to_hex(f.context().span_id)
                + " -\n"
            )
            raise Error("kaboom")
    except e:
        check(String(e) == "kaboom", "error propagates")

    manifest += "GET /orders " + to_hex(rc.trace_id) + " " + to_hex(rc.span_id) + " -\n"
    manifest += (
        "db.query "
        + to_hex(dc.trace_id)
        + " "
        + to_hex(dc.span_id)
        + " "
        + to_hex(rc.span_id)
        + "\n"
    )
    manifest += (
        "serialize "
        + to_hex(sc.trace_id)
        + " "
        + to_hex(sc.span_id)
        + " "
        + to_hex(dc.span_id)
        + "\n"
    )
    provider.shutdown()
    var t1 = now_unix_nano()
    check(provider.exported() == 5, "5 spans exported by processor")
    with open("/tmp/otelcol_tracer_manifest.txt", "w") as f:
        f.write(manifest + "WINDOW " + String(t0) + " " + String(t1) + "\n")
    sleep_ms(1500)
    var rcode = sh(
        "python3 -I tests/pyref/check_tracer_collector.py /tmp/otelcol_tracer_out.jsonl"
        " /tmp/otelcol_tracer_manifest.txt"
    )
    _ = sh("kill $(cat /tmp/otelcol_tracer.pid) 2>/dev/null")
    check(rcode == 0, "collector output mismatch; see /tmp/otelcol_tracer.log")
    print("E2E-TRACER-001 ok")
