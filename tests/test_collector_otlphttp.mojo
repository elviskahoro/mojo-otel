"""COL-300..COL-304: OTLP/JSON request decoding of every signal and metric kind
(gauge, sum, histogram, exponential histogram, summary, exemplars, flags,
min/max, metadata) and the `otlphttp` exporter (proto|json encoding, headers,
gzip, endpoint overrides, TLS), all checked against the REAL collector.

COL-300: JSON POSTed to mojo-otelcol and to the real collector gives the same
file exporter output. COL-301: mojo-otelcol's otlphttp exporters (proto, json,
gzip) into the real collector's otlp receiver give the same output as our
file exporter. COL-302: custom headers, endpoint paths, gzip as seen by a
header-logging server. COL-303: tls.ca_file / insecure_skip_verify.
COL-304: config validation."""

from mojo_otel.collector.exporters import HttpExporter
from mojo_otel.collector.yaml import parse_yaml
from tests.pyref.colproc import collector_cmd, signal_collector
from tests.pyref.harness import check, sh, sleep_ms


def wait_port(port: Int) -> Bool:
    for _i in range(600):
        if (
            sh(
                "curl -s -o /dev/null --noproxy '*' -X POST -d '{}' -H 'content-type:"
                " application/json' http://127.0.0.1:"
                + String(port)
                + "/v1/logs"
            )
            == 0
        ):
            return True
        sleep_ms(200)
    return False


def start_real(cfg: String, env: String, tag: String) raises:
    check(
        sh(
            env
            + " build/otelcol/otelcol-contrib --config "
            + cfg
            + " > /tmp/col_oh_"
            + tag
            + ".log 2>&1 & echo $! > /tmp/col_oh_"
            + tag
            + ".pid"
        )
        == 0,
        "start real " + tag,
    )


def stop_real(tag: String):
    _ = sh("kill $(cat /tmp/col_oh_" + tag + ".pid) 2>/dev/null")


def start_mojo(cfg: String, env: String, tag: String) raises:
    check(
        sh(
            env
            + " "
            + collector_cmd(
                cfg, "/tmp/col_oh_" + tag + ".log", "/tmp/col_oh_" + tag + ".pid"
            )
        )
        == 0,
        "start mojo " + tag,
    )


def stop_mojo(cfg: String, tag: String):
    _ = signal_collector(cfg, "/tmp/col_oh_" + tag + ".pid", "TERM")


def cfg_of(text: String) raises -> HttpExporter:
    return HttpExporter.from_config(parse_yaml(text))


def rejects(text: String) -> Bool:
    try:
        _ = HttpExporter.from_config(parse_yaml(text))
    except:
        return True
    return False


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    # ---- COL-304 config validation (no network) ----
    var d = cfg_of("endpoint: 127.0.0.1:4318/\n")
    check(
        d.proto
        and d.logs_url == "http://127.0.0.1:4318/v1/logs"
        and d.metrics_url == "http://127.0.0.1:4318/v1/metrics",
        (
            "COL-304 default proto, scheme added, trailing slash dropped, /v1/<signal>"
            " appended"
        ),
    )
    d = cfg_of(
        "endpoint: https://h:1/base\nencoding: json\nlogs_endpoint:"
        " https://other/x/y\nheaders:\n  A: b\n  C: d e\n"
    )
    check(
        not d.proto
        and d.logs_url == "https://other/x/y"
        and d.traces_url == "https://h:1/base/v1/traces"
        and len(d.headers) == 2
        and d.headers[1] == "C: d e",
        "COL-304 json, per-signal endpoint override, headers",
    )
    d = cfg_of("traces_endpoint: http://t:1/tr\n")
    check(
        d.logs_url == "" and d.traces_url == "http://t:1/tr" and d.metrics_url == "",
        "COL-304 only the signals with an endpoint are exported",
    )
    check(
        rejects("encoding: json\n")
        and rejects("endpoint: h:1\nencoding: xml\n")
        and rejects("endpoint: h:1\ncompression: brotli\n")
        and rejects("endpoint: h:1\nheaders: [a]\n")
        and rejects('endpoint: h:1\nheaders:\n  "bad name": x\n'),
        "COL-304 invalid options are config errors",
    )
    print("COL-304 ok")

    # ---- COL-300 JSON in: real vs mojo-otelcol ----
    var jcfg = "tests/pyref/otelcol_jsonin.yaml"
    _ = sh("rm -f /tmp/col_oh_in_*.jsonl")
    start_real(jcfg, "CS_PORT=14620 CS_OUT=/tmp/col_oh_in_real", "inreal")
    start_mojo(jcfg, "CS_PORT=14621 CS_OUT=/tmp/col_oh_in_mojo", "inmojo")
    var err = String("")
    var rc = 1
    try:
        check(wait_port(14620), "real collector did not start")
        check(wait_port(14621), "mojo-otelcol did not start")
        check(
            sh(
                "python3 -I tests/pyref/col_json_diff.py send 14620 /tmp/col_oh_in_real"
                " /tmp/col_oh_in_real.json"
            )
            == 0,
            "send real",
        )
        check(
            sh(
                "python3 -I tests/pyref/col_json_diff.py send 14621 /tmp/col_oh_in_mojo"
                " /tmp/col_oh_in_mojo.json"
            )
            == 0,
            "send mojo",
        )
        rc = sh(
            "python3 -I tests/pyref/col_json_diff.py cmp /tmp/col_oh_in_real.json"
            " /tmp/col_oh_in_mojo.json"
        )
    except e:
        err = String(e)
    stop_real("inreal")
    stop_mojo(jcfg, "inmojo")
    check(err == "", err)
    check(rc == 0, "COL-300 JSON decoding differs from the real collector")
    print("COL-300 ok")

    # ---- COL-301/302: otlphttp exporters into the real collector and a header logger ----
    var ocfg = "tests/pyref/mojo_otlphttp.yaml"
    _ = sh(
        "rm -f /tmp/col_oh_out_*.jsonl /tmp/col_oh_hdr.log; python3 -I"
        " tests/pyref/otlp_hdr_server.py 14633 /tmp/col_oh_hdr.log > /dev/null 2>&1 &"
        " echo $! > /tmp/col_oh_hdr.pid"
    )
    start_real(jcfg, "CS_PORT=14631 CS_OUT=/tmp/col_oh_out_real", "outreal")
    start_mojo(
        ocfg,
        "CS_IN=14630 CS_REAL=14631 HDR_PORT=14633 CS_OUT=/tmp/col_oh_out_mojo",
        "outmojo",
    )
    err = ""
    var rc2 = 1
    var rc3 = 1
    try:
        check(wait_port(14630), "mojo-otelcol (otlphttp) did not start")
        check(wait_port(14631), "real collector did not start")
        _ = sh("rm -f /tmp/col_oh_hdr.log")
        check(
            sh(
                "python3 -I tests/pyref/col_json_diff.py send 14630"
                " /tmp/col_oh_out_mojo /tmp/col_oh_out_mojo.json"
            )
            == 0,
            "send",
        )
        sleep_ms(2000)
        check(
            sh(
                "python3 -I tests/pyref/col_json_diff.py norm /tmp/col_oh_out_real"
                " /tmp/col_oh_out_real.json"
            )
            == 0,
            "norm real",
        )
        rc2 = sh(
            "python3 -I tests/pyref/col_json_diff.py cmpx /tmp/col_oh_out_real.json"
            " /tmp/col_oh_out_mojo.json 4"
        )
        rc3 = sh("python3 -I tests/pyref/check_hdr_log.py /tmp/col_oh_hdr.log")
    except e:
        err = String(e)
    stop_real("outreal")
    stop_mojo(ocfg, "outmojo")
    _ = sh("kill $(cat /tmp/col_oh_hdr.pid) 2>/dev/null")
    check(err == "", err)
    check(
        rc2 == 0,
        "COL-301 otlphttp output differs from the real collector's file exporter",
    )
    print("COL-301 ok")
    check(rc3 == 0, "COL-302 header/path/gzip check failed")
    print("COL-302 ok")

    # ---- COL-303 TLS ----
    var tcfg = "tests/pyref/mojo_otlphttp_tls.yaml"
    _ = sh(
        "rm -rf /tmp/col_oh_tls /tmp/col_oh_tls.log && mkdir -p /tmp/col_oh_tls &&"
        " python3 -I tests/pyref/mkcert.py /tmp/col_oh_tls"
    )
    _ = sh(
        "python3 -I tests/pyref/otlp_hdr_server.py 14634 /tmp/col_oh_tls.log"
        " /tmp/col_oh_tls/server.pem /tmp/col_oh_tls/server.key > /dev/null 2>&1 & echo"
        " $! > /tmp/col_oh_tlssrv.pid"
    )
    start_mojo(tcfg, "CS_IN=14635 TLS_PORT=14634 CA_FILE=/tmp/col_oh_tls/ca.pem", "tls")
    err = ""
    var seen = String("")
    try:
        check(wait_port(14635), "mojo-otelcol (tls) did not start")
        _ = sh("rm -f /tmp/col_oh_tls.log")
        check(
            sh(
                "curl -s --noproxy '*' -X POST -H 'content-type: application/json'"
                ' -d \'{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"x"}}]}]}]}\''
                " http://127.0.0.1:14635/v1/logs > /dev/null"
            )
            == 0,
            "post",
        )
        sleep_ms(3000)
        check(
            sh(
                "python3 -I -c \"import json; print('"
                " '.join(sorted(json.loads(l)['headers'].get('x-case', '?') for l in"
                " open('/tmp/col_oh_tls.log'))))\" > /tmp/col_oh_tls.seen"
            )
            == 0,
            "read tls log",
        )
        with open("/tmp/col_oh_tls.seen", "r") as f:
            seen = String(f.read().strip())
    except e:
        err = String(e)
    stop_mojo(tcfg, "tls")
    _ = sh("kill $(cat /tmp/col_oh_tlssrv.pid) 2>/dev/null")
    check(err == "", err)
    check(
        seen == "ca skip",
        "COL-303 ca_file and insecure_skip_verify connect, an untrusted CA does not:"
        " saw ["
        + seen
        + "]",
    )
    print("COL-303 ok")
