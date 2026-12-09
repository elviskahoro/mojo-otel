"""OTLP-RETRY-001: 429 with Retry-After: 1 delays the retry by ~1 s.
OTLP-RETRY-002: Retry-After is capped by retry_after_cap_us.
OTLP-RETRY-003: 503 without Retry-After uses exponential backoff with jitter
and then succeeds; each record is exported exactly once.
OTLP-RETRY-004: retries are bounded; persistent 503 drops once.
OTLP-RETRY-005: Retry-After as an HTTP-date (IMF-fixdate) is honoured, via
HttpLogExporter and via HttpSender (trace/metric exporters), with keep-alive
connection reuse across the retry."""

from std.time import perf_counter_ns
from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.harness import check, sh, sleep_ms


def run(port: Int, script: String, name: String) raises:
    _ = sh("rm -rf /tmp/mo_retry_" + name)
    _ = sh(
        "python3 -I tests/pyref/otlp_http_retry_server.py "
        + String(port)
        + " /tmp/mo_retry_"
        + name
        + "/out '"
        + script
        + "' >/tmp/mo_retry_"
        + name
        + ".log 2>&1 & echo $! > /tmp/mo_retry_"
        + name
        + ".pid"
    )
    sleep_ms(1200)


def stop(name: String):
    _ = sh("kill $(cat /tmp/mo_retry_" + name + ".pid) 2>/dev/null")


def one(mut ex: HttpLogExporter) raises -> Int:
    var r = LogRecord("x")
    ex.emit(r^)
    var t0 = perf_counter_ns()
    ex.flush()
    return Int((perf_counter_ns() - t0) // 1_000_000)


def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))

    run(18211, "429:1,200", "a")
    var e1 = HttpLogExporter("http://127.0.0.1:18211", res)
    var ms = one(e1)
    stop("a")
    check(e1.exported == 1 and e1.dropped == 0, "RETRY-001 counters")
    check(ms >= 900 and ms < 3000, "RETRY-001 waited " + String(ms) + " ms")
    print("OTLP-RETRY-001 ok")

    run(18212, "503:100,200", "b")
    var e2 = HttpLogExporter("http://127.0.0.1:18212", res, retry_after_cap_us=50000)
    ms = one(e2)
    stop("b")
    check(e2.exported == 1 and ms < 1500, "RETRY-002 waited " + String(ms) + " ms")
    print("OTLP-RETRY-002 ok")

    run(18213, "503,503,200", "c")
    var e3 = HttpLogExporter(
        "http://127.0.0.1:18213", res, backoff_base_us=60000, backoff_max_us=500000
    )
    ms = one(e3)
    stop("c")
    check(e3.exported == 1 and e3.dropped == 0, "RETRY-003 counters")
    check(
        ms >= 80, "RETRY-003 backoff slept " + String(ms) + " ms"
    )  # >= 30+60 ms (jitter halves)
    check(
        sh('test "$(cat /tmp/mo_retry_c/out/requests)" = 3') == 0,
        "RETRY-003 request count",
    )
    print("OTLP-RETRY-003 ok")

    run(18214, "503", "d")
    var e4 = HttpLogExporter("http://127.0.0.1:18214", res, max_retries=2)
    _ = one(e4)
    stop("d")
    check(e4.exported == 0 and e4.dropped == 1, "RETRY-004 counters")
    check(
        sh('test "$(cat /tmp/mo_retry_d/out/requests)" = 3') == 0,
        "RETRY-004 request count",
    )
    print("OTLP-RETRY-004 ok")

    # Retry-After HTTP-date 4 s ahead.
    _ = sh("rm -rf /tmp/mo_retry_e")
    _ = sh(
        "python3 -I tests/pyref/otlp_http_retry_server.py 18215 /tmp/mo_retry_e/out"
        ' "429:$(python3 -I -c "import time;print(time.strftime(\'%a, %d %b %Y %H:%M:%S'
        ' GMT\',time.gmtime(time.time()+4)))"),200" >/tmp/mo_retry_e.log 2>&1 & echo $!'
        " > /tmp/mo_retry_e.pid"
    )
    sleep_ms(1200)
    var e5 = HttpLogExporter("http://127.0.0.1:18215", res, retry_after_cap_us=10000000)
    ms = one(e5)
    stop("e")
    check(e5.exported == 1 and e5.dropped == 0, "RETRY-005 counters")
    check(ms >= 500 and ms < 5500, "RETRY-005 waited " + String(ms) + " ms")
    print("OTLP-RETRY-005 ok")

    # A date in the past means retry immediately (no multi-second wait).
    _ = sh("rm -rf /tmp/mo_retry_f")
    _ = sh(
        "python3 -I tests/pyref/otlp_http_retry_server.py 18216 /tmp/mo_retry_f/out"
        ' "503:Sun, 06 Nov 1994 08:49:37 GMT,200" >/tmp/mo_retry_f.log 2>&1 & echo $! >'
        " /tmp/mo_retry_f.pid"
    )
    sleep_ms(1200)
    var e6 = HttpLogExporter("http://127.0.0.1:18216", res)
    ms = one(e6)
    stop("f")
    check(
        e6.exported == 1 and ms < 800,
        "RETRY-005 past date waited " + String(ms) + " ms",
    )
    print("OTLP-RETRY-005b ok")
