"""OPAMP-201..: OpAMP over TLS (wss:// and https://) against the Python reference
server with a test CA: verification with ca_file, rejection of an untrusted
server, insecure_skip_verify, remote config over TLS. Ports 15044-15045."""

from tests.pyref.harness import check, read_text, sh
from tests.pyref.opamp_harness import (
    col_log,
    col_start,
    col_stop,
    collector_cfg,
    qok,
    qshow,
    qwait,
    remote_rx,
    serves,
    srv_start,
    srv_stop,
    wait_log,
    wait_serves,
    write,
)

comptime APPLIED = "RemoteConfigStatuses_APPLIED"


def test_201_wss() raises:
    """OPAMP-201: wss:// with a CA file: reports and applies remote config."""
    var certs = "/tmp/opamp_certs"
    _ = sh(
        "rm -rf "
        + certs
        + " && mkdir -p "
        + certs
        + " && python3 tests/pyref/mkcert.py "
        + certs
    )
    var state = "/tmp/opamp_state_201"
    _ = sh("rm -rf " + state)
    var remote = "/tmp/opamp_201.remote.yaml"
    _ = sh("rm -f " + remote)
    var log = srv_start(
        "201", 15044, "--tls " + certs + " --fragment --config-file " + remote
    )
    var cfg = "/tmp/opamp_201.yaml"
    write(
        cfg,
        collector_cfg(
            "wss://localhost:15044/v1/opamp",
            15034,
            state,
            "        tls:\n          ca_file: " + certs + "/ca.pem\n",
        ),
    )
    col_start(cfg, "201")
    check(qwait(log, "len(msgs) >= 3"), "reports over wss: " + col_log("201"))
    check(
        qok(
            log,
            (
                'attr(msgs[0], "service.name") == "mojo-otelcol" and body(msgs[0]) is'
                " not None"
            ),
        ),
        "full report",
    )
    write(remote, remote_rx("tls", 15035))
    check(
        qwait(log, 'last_status.get("status") == "' + APPLIED + '"'),
        "remote config over wss: " + col_log("201"),
    )
    check(wait_serves(15035) and serves(15034), "both receivers")
    col_stop(cfg, "201")
    check(
        qwait(log, 'any("agent_disconnect" in m for m in msgs)'), "disconnect over TLS"
    )
    srv_stop(log)

    # untrusted server: no ca_file -> verification fails, nothing is sent, the collector keeps serving
    var log2 = srv_start("201b", 15044, "--tls " + certs)
    var cfg2 = "/tmp/opamp_201b.yaml"
    write(cfg2, collector_cfg("wss://localhost:15044/v1/opamp", 15034, state))
    col_start(cfg2, "201b")
    check(wait_serves(15034), "collector serves: " + col_log("201b"))
    check(
        wait_log("201b", "handshake"), "verification failure logged: " + col_log("201b")
    )
    check(
        qok(log2, "len(msgs) == 0"),
        "no message reaches a server that fails verification",
    )
    col_stop(cfg2, "201b")
    # insecure_skip_verify connects anyway
    var cfg3 = "/tmp/opamp_201c.yaml"
    write(
        cfg3,
        collector_cfg(
            "wss://127.0.0.1:15044/v1/opamp",
            15034,
            state,
            "        tls:\n          insecure_skip_verify: true\n",
        ),
    )
    col_start(cfg3, "201c")
    check(
        qwait(log2, "len(msgs) >= 1"),
        "insecure_skip_verify connects: " + col_log("201c"),
    )
    col_stop(cfg3, "201c")
    srv_stop(log2)


def test_202_https() raises:
    """OPAMP-202: https:// polling with a CA file; untrusted server rejected."""
    var certs = "/tmp/opamp_certs"
    var state = "/tmp/opamp_state_202"
    _ = sh("rm -rf " + state)
    var remote = "/tmp/opamp_202.remote.yaml"
    _ = sh("rm -f " + remote)
    var log = srv_start("202", 15045, "--tls " + certs + " --config-file " + remote)
    var cfg = "/tmp/opamp_202.yaml"
    write(
        cfg,
        collector_cfg(
            "https://localhost:15045/v1/opamp",
            15036,
            state,
            "        polling_interval: 1s\n        tls:\n          ca_file: "
            + certs
            + "/ca.pem\n",
        ),
    )
    col_start(cfg, "202")
    check(qwait(log, "len(msgs) >= 3", 40), "polls over https: " + col_log("202"))
    write(remote, remote_rx("tls", 15037, "otlp"))
    check(
        qwait(log, 'last_status.get("status") == "' + APPLIED + '"', 40),
        "remote config over https: " + col_log("202"),
    )
    check(wait_serves(15037), "new receiver")
    col_stop(cfg, "202")
    srv_stop(log)
    var log2 = srv_start("202b", 15045, "--tls " + certs)
    var cfg2 = "/tmp/opamp_202b.yaml"
    write(
        cfg2,
        collector_cfg(
            "https://localhost:15045/v1/opamp",
            15036,
            state,
            "        polling_interval: 1s\n",
        ),
    )
    col_start(cfg2, "202b")
    check(wait_serves(15036), "collector serves")
    check(
        wait_log("202b", "connection lost"),
        "verification failure logged: " + col_log("202b"),
    )
    check(qok(log2, "len(msgs) == 0"), "untrusted https server gets nothing")
    col_stop(cfg2, "202b")
    srv_stop(log2)


def main() raises:
    test_201_wss()
    test_202_https()
    print("test_opamp_tls: all passed")
