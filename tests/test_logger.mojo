"""SDK-LOG-001: Logger stamps time/severity, filters below min severity and
delivers through the OTLP/HTTP exporter to a real server."""

from std.ffi import external_call
from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.sdk.logger import Logger
from mojo_otel.sdk.types import Resource, Severity
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    _ = sh("rm -rf /tmp/mo_logger && mkdir -p /tmp/mo_logger")
    _ = sh(
        "python3 tests/pyref/otlp_http_server.py 18104 /tmp/mo_logger/out"
        " >/tmp/mo_logger/s.log 2>&1 & echo $! > /tmp/mo_logger/s.pid"
    )
    sleep_ms(1500)
    var lg = Logger(
        HttpLogExporter("http://127.0.0.1:18104", Resource()), Severity.INFO
    )
    lg.debug("dropped")
    lg.info("kept info")
    lg.error("kept error")
    lg.flush()
    _ = sh("kill $(cat /tmp/mo_logger/s.pid)")
    check(
        sh(
            """python3 -I -c "
import json
d=json.load(open('/tmp/mo_logger/out/0.body'))
r=d['resourceLogs'][0]['scopeLogs'][0]['logRecords']
assert [x['body']['stringValue'] for x in r]==['kept info','kept error'], r
assert [x['severityText'] for x in r]==['INFO','ERROR']
assert all(int(x['timeUnixNano'])>1.7e18 for x in r)
" """
        )
        == 0,
        "logger output",
    )
    print("SDK-LOG-001 ok")
