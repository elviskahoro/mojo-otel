"""SEC-001..SEC-080: adversarial clients against our own mojo-otelcol on localhost
(HTTP/1.1 smuggling and limits, HTTP/2 Rapid Reset / CONTINUATION / PING and
SETTINGS floods / HPACK bombs, gzip + zstd decompression bombs, slowloris,
http_forwarder request injection, loopback-only default bind). The attacks live
in tests/pyref/sec_attack.py; this file starts the collector, runs them, and
checks the collector still answers afterwards. Ports 14601-14604, 13133."""

from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    use_binary,
    wait_health,
)
from tests.pyref.harness import check, file_exists, sh, sleep_ms

comptime CFG = """
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14602
      http:
        endpoint: 127.0.0.1:14601
exporters:
  file:
    path: /tmp/sec_srv_out.jsonl
extensions:
  health_check:
    endpoint: 127.0.0.1:14603
  health_check/default: {}
  http_forwarder:
    ingress:
      endpoint: 127.0.0.1:14604
    egress:
      endpoint: http://127.0.0.1:14603
service:
  extensions: [health_check, health_check/default, http_forwarder]
  pipelines:
    logs:
      receivers: [otlp]
      exporters: [file]
"""


def validate_cmd(cfg: String) -> String:
    if use_binary():
        return "$MOJO_OTELCOL_BIN validate --config " + cfg + " >/dev/null 2>&1"
    return (
        "pixi run mojo run -I build -I . cmd/mojo-otelcol/main.mojo validate --config "
        + cfg
        + " >/dev/null 2>&1"
    )


def main() raises:
    _ = sh("rm -f /tmp/sec_srv_out.jsonl")
    with open("/tmp/sec_srv.yaml", "w") as f:
        f.write(String(CFG))
    check(
        sh(
            "MOJO_OTELCOL_MAX_INFLIGHT_DECODED_MIB=2 "  # SEC-100: tiny budget
            + collector_cmd("/tmp/sec_srv.yaml", "/tmp/sec_srv.log", "/tmp/sec_srv.pid")
        )
        == 0,
        "start",
    )
    var ok = wait_health(14603)
    if not ok:
        _ = sh("tail -20 /tmp/sec_srv.log")
    check(ok, "collector never became healthy; see /tmp/sec_srv.log")
    var rc = sh(
        "python3 -I tests/pyref/sec_attack.py 14601 14602 14604 14603"
        " $(cat /tmp/sec_srv.pid)"
    )
    # SEC-050: files the collector writes are owner-only
    _ = sh(
        "curl -s --noproxy '*' -o /dev/null -X POST -H 'content-type:"
        " application/json' -d"
        ' \'{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"x"}}]}]}]}\''
        " http://127.0.0.1:14601/v1/logs"
    )
    var wrote = False
    for _i in range(100):
        if file_exists("/tmp/sec_srv_out.jsonl"):
            wrote = True
            break
        sleep_ms(100)
    var mode_ok = (
        wrote
        and sh(
            'test "$(stat -c %a /tmp/sec_srv_out.jsonl 2>/dev/null || stat -f %Lp'
            ' /tmp/sec_srv_out.jsonl)" = 600'
        )
        == 0
    )
    # SEC-110: a SIGHUP storm while the config file flips between valid, empty
    # and garbage must neither kill the collector nor leave it without listeners
    for i in range(40):
        if i % 3 == 1:
            _ = sh("printf '' > /tmp/sec_srv.yaml")
        elif i % 3 == 2:
            _ = sh("printf 'receivers: [[[ garbage' > /tmp/sec_srv.yaml")
        else:
            with open("/tmp/sec_srv.yaml", "w") as f:
                f.write(String(CFG))
        _ = signal_collector("/tmp/sec_srv.yaml", "/tmp/sec_srv.pid", "HUP")
        _ = signal_collector("/tmp/sec_srv.yaml", "/tmp/sec_srv.pid", "HUP")
    with open("/tmp/sec_srv.yaml", "w") as f:
        f.write(String(CFG))
    _ = signal_collector("/tmp/sec_srv.yaml", "/tmp/sec_srv.pid", "HUP")
    var served = wait_health(14603)
    var posted = False
    for _i in range(50):
        if (
            sh(
                "curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -X POST -H"
                " 'content-type: application/json' -d '{\"resourceLogs\":[]}'"
                " http://127.0.0.1:14601/v1/logs | grep -q 200"
            )
            == 0
        ):
            posted = True
            break
        sleep_ms(200)
    check(served and posted, "SEC-110 collector serves after a SIGHUP storm")
    var alive = collector_alive("/tmp/sec_srv.yaml", "/tmp/sec_srv.pid")
    _ = signal_collector("/tmp/sec_srv.yaml", "/tmp/sec_srv.pid", "TERM")
    check(mode_ok, "SEC-050 file exporter output must exist with mode 0600")
    check(alive, "SEC-009 the collector process died during the attacks")
    check(rc == 0, "attack driver reported failures (see FAIL lines above)")
    # SEC-042: the ClickHouse TTL is spliced into DDL: only durations / INTERVALs
    with open("/tmp/sec_ttl_bad.yaml", "w") as f:
        f.write(
            String(
                "receivers:\n  otlp:\n    protocols:\n      http:\n        endpoint:"
                " 127.0.0.1:14609\nexporters:\n  clickhouse:\n    endpoint:"
                ' http://127.0.0.1:1\n    ttl: "INTERVAL 1 DAY; DROP TABLE'
                ' x"\nservice:\n  pipelines:\n    logs:\n      receivers: [otlp]\n     '
                " exporters: [clickhouse]\n"
            )
        )
    check(
        sh(validate_cmd("/tmp/sec_ttl_bad.yaml")) != 0,
        "SEC-042 an injected ClickHouse ttl must fail validation",
    )
    print("test_sec_server ok")
