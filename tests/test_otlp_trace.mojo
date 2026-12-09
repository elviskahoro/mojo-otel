"""OTLP-TRACE-001: spans (ids as hex, int64/uint64 as strings, kind, status,
events, links, trace_state, attributes) encode to JSON that a Python parse of the
server-received body matches; request goes to /v1/traces.
OTLP-TRACE-002: batching flushes at batch_size, counters.
OTLP-TRACE-003: permanent 4xx drops the batch.
OTLP-TRACE-004: 429 Retry-After and 503 backoff retry, each span exported once.
OTLP-TRACE-005: multiple resource/scope groups become multiple ResourceSpans.
OTLP-TRACE-006: the exporter works as a SpanExporter behind a TracerProvider."""

from mojo_otel.otlp.http_trace_exporter import HttpTraceExporter
from mojo_otel.sdk.trace import Span, SpanEvent, SpanKind, SpanLink, Status, StatusCode
from mojo_otel.sdk.tracer import TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from tests.pyref.harness import check, sh, sleep_ms


def ids(n: Int, v: UInt8) -> List[UInt8]:
    var l = List[UInt8]()
    for _ in range(n):
        l.append(v)
    return l^


def seq(start: Int, n: Int) -> List[UInt8]:
    var l = List[UInt8]()
    for i in range(n):
        l.append(UInt8(start + i))
    return l^


def main() raises:
    _ = sh("rm -rf /tmp/mo_otr && mkdir -p /tmp/mo_otr")
    _ = sh(
        "python3 -I tests/pyref/otlp_http_server.py 18301 /tmp/mo_otr/out"
        " >/tmp/mo_otr/s.log 2>&1 & echo $! > /tmp/mo_otr/s.pid"
    )
    sleep_ms(1500)
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("tr")))
    var ex = HttpTraceExporter("http://127.0.0.1:18301", res, batch_size=2)
    var r = Span("root", seq(1, 16), seq(0x11, 8), SpanKind.SERVER)
    r.trace_state = "a=b"
    r.start_time_unix_nano = 1700000000000000001
    r.end_time_unix_nano = UInt64.MAX
    r.attributes.append(KeyValue("s", AnyValue('q"\né')))
    r.attributes.append(KeyValue("i", AnyValue(Int.MIN)))
    r.attributes.append(KeyValue("b", AnyValue(True)))
    r.attributes.append(KeyValue("d", AnyValue(0.5)))
    var e = SpanEvent("ev", 1700000000000000002)
    e.attributes.append(KeyValue("k", AnyValue(7)))
    r.events.append(e^)
    var l = SpanLink(ids(16, 0xAA), ids(8, 0xBB))
    l.trace_state = "x=y"
    l.attributes.append(KeyValue("l", AnyValue(False)))
    r.links.append(l^)
    r.status = Status(StatusCode.ERROR, "boom")
    var c = Span("child", seq(1, 16), seq(0x21, 8), SpanKind.CLIENT)
    c.parent_span_id = seq(0x11, 8)
    ex.emit(r^)
    check(ex.exported == 0, "TRACE-002 buffered")
    ex.emit(c^)
    check(ex.exported == 2 and ex.dropped == 0, "TRACE-002 flushed at batch_size")
    print("OTLP-TRACE-002 ok")
    check(
        sh("python3 -I tests/pyref/check_otlp_trace.py /tmp/mo_otr/out") == 0,
        "TRACE-001 body mismatch",
    )
    print("OTLP-TRACE-001 ok")

    var bad = HttpTraceExporter("http://127.0.0.1:18301/nope", res, batch_size=1)
    bad.emit(Span("x", ids(16, 1), ids(8, 1)))
    check(bad.dropped == 1 and bad.exported == 0, "TRACE-003 dropped")
    print("OTLP-TRACE-003 ok")

    _ = sh(
        "python3 -I tests/pyref/otlp_http_retry_server.py 18302 /tmp/mo_otr/rt"
        " '429:1,503,200' >/tmp/mo_otr/r.log 2>&1 & echo $! > /tmp/mo_otr/r.pid"
    )
    sleep_ms(1500)
    var rt = HttpTraceExporter(
        "http://127.0.0.1:18302", res, batch_size=10, retry_after_cap_us=50000
    )
    rt.emit(Span("x", ids(16, 1), ids(8, 1)))
    rt.flush()
    check(rt.exported == 1 and rt.dropped == 0, "TRACE-004 exported once")
    check(
        sh('test "$(cat /tmp/mo_otr/rt/requests)" = 3') == 0, "TRACE-004 three requests"
    )
    check(
        sh("test -f /tmp/mo_otr/rt/0.body && ! test -f /tmp/mo_otr/rt/1.body") == 0,
        "TRACE-004 one accepted body",
    )
    print("OTLP-TRACE-004 ok")

    var g = HttpTraceExporter("http://127.0.0.1:18301", res, batch_size=100)
    var res2 = Resource()
    res2.attributes.append(KeyValue("service.name", AnyValue("other")))
    var gi = g.add_group(res2, Scope("lib2", "9"))
    g.emit(Span("a", ids(16, 1), ids(8, 1)))
    g.emit_to(gi, Span("b", ids(16, 2), ids(8, 2)))
    g.flush()
    check(g.exported == 2, "TRACE-005 exported")
    check(
        sh(
            'python3 -I -c "import'
            " json;r=json.load(open('/tmp/mo_otr/out/2.body'))['resourceSpans'];assert"
            " [x['scopeSpans'][0]['scope']['name'] for x in"
            " r]==['mojo-otel','lib2'];assert"
            " r[1]['scopeSpans'][0]['spans'][0]['name']=='b'\""
        )
        == 0,
        "TRACE-005 body",
    )
    print("OTLP-TRACE-005 ok")

    var tp = TracerProvider(
        HttpTraceExporter("http://127.0.0.1:18301", res), batch_size=2
    )
    var tr = tp.tracer("t")
    var s1 = tr.start_span("one", SpanKind.SERVER)
    s1.end()
    with tr.start_span("two", SpanKind.CLIENT) as s2:
        s2.set_attribute("n", 1)
    tp.shutdown()
    check(
        sh(
            'python3 -I -c "import'
            " json;r=json.load(open('/tmp/mo_otr/out/3.body'));assert [s['name'] for s"
            " in r['resourceSpans'][0]['scopeSpans'][0]['spans']]==['one','two']\""
        )
        == 0,
        "TRACE-006 body",
    )
    print("OTLP-TRACE-006 ok")
    _ = sh("kill $(cat /tmp/mo_otr/s.pid /tmp/mo_otr/r.pid) 2>/dev/null")
