"""HTTP-001: POST over plain HTTP reaches a real server and body round-trips.
HTTP-002: POST over TLS verifies against a private CA (NET-TLS-001).
HTTP-003: TLS verification fails against an untrusted CA (NET-TLS-002).
"""

from mojo_otel.mem import cstr
from std.ffi import external_call
from std.os import getenv
from mojo_otel.http.client import post


def sh(cmd: String) raises:
    var c = cmd
    var rc = external_call["system", Int32](cstr(c))
    if rc != 0:
        raise Error("command failed: " + cmd)


def main() raises:
    sh("rm -rf /tmp/mo_http && mkdir -p /tmp/mo_http")
    sh("python3 -I tests/pyref/mkcert.py /tmp/mo_http")
    sh(
        "python3 -I tests/pyref/otlp_http_server.py 18101 /tmp/mo_http/plain"
        " >/tmp/mo_http/p.log 2>&1 & echo $! > /tmp/mo_http/p.pid"
    )
    sh(
        "python3 -I tests/pyref/otlp_http_server.py 18102 /tmp/mo_http/tls"
        " /tmp/mo_http/server.pem /tmp/mo_http/server.key >/tmp/mo_http/t.log 2>&1 &"
        " echo $! > /tmp/mo_http/t.pid"
    )
    sh("sleep 2")
    var payload = String('{"resourceLogs":[]}')
    var r = post(
        "http://127.0.0.1:18101/v1/logs", payload.as_bytes(), "application/json"
    )
    if r.status != 200:
        raise Error("HTTP-001: status " + String(r.status))
    sh('test "$(cat /tmp/mo_http/plain/0.body)" = \'{"resourceLogs":[]}\'')
    print("HTTP-001 ok")

    var r2 = post(
        "https://127.0.0.1:18102/v1/logs",
        payload.as_bytes(),
        "application/json",
        ca_file="/tmp/mo_http/ca.pem",
    )
    if r2.status != 200:
        raise Error("HTTP-002: status " + String(r2.status))
    sh('test "$(cat /tmp/mo_http/tls/0.body)" = \'{"resourceLogs":[]}\'')
    print("HTTP-002 ok")

    var failed = False
    try:
        _ = post(
            "https://127.0.0.1:18102/v1/logs", payload.as_bytes(), "application/json"
        )
    except:
        failed = True
    if not failed:
        raise Error("HTTP-003: untrusted server cert was accepted")
    print("HTTP-003 ok")
    sh(
        "kill $(cat /tmp/mo_http/*.pid /tmp/mo_otlp/*.pid 2>/dev/null) 2>/dev/null ||"
        " true"
    )
