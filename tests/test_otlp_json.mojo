"""OTLP-JSON-001: escaping and UTF-8 pass-through; OTLP-JSON-002: structure
validated by a Python JSON parse of what the server received;
OTLP-EXP-001: batching flushes at batch_size; OTLP-EXP-002: permanent 4xx drops.
"""

from mojo_otel.mem import cstr
from std.ffi import external_call
from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.otlp.json import json_string
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource


def sh(cmd: String) raises:
    var c = cmd
    if external_call["system", Int32](cstr(c)) != 0:
        raise Error("command failed: " + cmd)


def main() raises:
    var s = json_string('a"b\\c\nd é€')
    if s != '"a\\"b\\\\c\\nd é€"':
        raise Error("OTLP-JSON-001: got " + s)
    print("OTLP-JSON-001 ok")

    sh("rm -rf /tmp/mo_otlp && mkdir -p /tmp/mo_otlp")
    sh(
        "python3 -I tests/pyref/otlp_http_server.py 18103 /tmp/mo_otlp/out"
        " >/tmp/mo_otlp/s.log 2>&1 & echo $! > /tmp/mo_otlp/s.pid"
    )
    sh("sleep 2")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    var ex = HttpLogExporter("http://127.0.0.1:18103", res, batch_size=3)
    for i in range(7):
        var r = LogRecord("line " + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        r.attributes.append(KeyValue("n", AnyValue(i)))
        ex.emit(r^)
    if ex.exported != 6:
        raise Error("OTLP-EXP-001: exported " + String(ex.exported))
    ex.flush()
    if ex.exported != 7:
        raise Error("OTLP-EXP-001: after flush " + String(ex.exported))
    print("OTLP-EXP-001 ok")
    sh("python3 -I tests/pyref/check_otlp_logs.py /tmp/mo_otlp/out 3 7")
    print("OTLP-JSON-002 ok")

    var bad = HttpLogExporter("http://127.0.0.1:18103/nope", res, batch_size=1)
    bad.emit(LogRecord("x"))
    if bad.dropped != 1:
        raise Error("OTLP-EXP-002: not dropped")
    print("OTLP-EXP-002 ok")
    sh(
        "kill $(cat /tmp/mo_http/*.pid /tmp/mo_otlp/*.pid 2>/dev/null) 2>/dev/null ||"
        " true"
    )
