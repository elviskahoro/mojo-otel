from mojo_otel.http.client import HttpClient
from tests.pyref.harness import sh, sleep_ms


def main() raises:
    _ = sh("bash scripts/fetch_otelcol.sh")
    _ = sh("CS_PORT=14631 CS_OUT=/tmp/probe_out build/otelcol/otelcol-contrib --config tests/pyref/otelcol_jsonin.yaml > /tmp/probe_real.log 2>&1 & echo $! > /tmp/probe_real.pid")
    sleep_ms(3000)
    _ = sh("curl -s -i --noproxy '*' -X POST -d '{}' -H 'content-type: application/json' http://127.0.0.1:14631/v1/logs | head -20")
    var c = HttpClient()
    var p = String("{}")
    try:
        var r = c.post("http://127.0.0.1:14631/v1/logs", p.as_bytes(), "application/json")
        print("PROBE status", r.status, len(r.body))
    except e:
        print("PROBE error:", String(e))
    try:
        var r = c.post("http://127.0.0.1:14631/v1/logs", p.as_bytes(), "application/json", compression="gzip")
        print("PROBE gzip status", r.status, len(r.body))
    except e:
        print("PROBE gzip error:", String(e))
    _ = sh("kill $(cat /tmp/probe_real.pid)")
