"""OPAMP-101..: mojo-otelcol against the Python reference OpAMP server
(tests/pyref/opamp_server.py, protobuf generated from the real opamp.proto):
reports over WebSocket and HTTP, remote config apply / reject / roll back,
SIGHUP reload, reconnect with backoff, large configs, server misbehaviour.
Ports 15001-15045."""

from std.sys import CompilationTarget
from std.os import getenv

from tests.pyref.harness import check, file_exists, read_text, sh
from tests.pyref.opamp_harness import (
    col_log,
    col_signal,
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
    wait_http,
    wait_http_gone,
    wait_log,
    wait_not_serves,
    wait_serves,
    write,
)

comptime APPLIED = "RemoteConfigStatuses_APPLIED"
comptime FAILED = "RemoteConfigStatuses_FAILED"
comptime APPLYING = "RemoteConfigStatuses_APPLYING"


def last_status_is(log: String, status: String, secs: Int = 30) -> Bool:
    return qwait(log, 'last_status.get("status") == "' + status + '"', secs)


def prep(tag: String) -> String:
    """Fresh state dir for a test; returns its path."""
    var d = "/tmp/opamp_state_" + tag
    _ = sh("rm -rf " + d)
    return d


def test_101_ws_reports() raises:
    """OPAMP-101: over WebSocket the collector reports description, capabilities, health, effective config.
    """
    var state = prep("101")
    var cfg = "/tmp/opamp_101.yaml"
    var text = collector_cfg("ws://127.0.0.1:15001/v1/opamp", 15010, state)
    write(cfg, text)
    var log = srv_start("101", 15001)
    col_start(cfg, "101")
    check(qwait(log, "len(msgs) >= 4"), "first messages: " + col_log("101"))
    check(wait_serves(15010), "collector serves")
    check(qok(log, 'attr(msgs[0], "service.name") == "mojo-otelcol"'), "service.name")
    check(qok(log, 'attr(msgs[0], "service.version") == "0.1.0"'), "service.version")
    comptime want_os = "darwin" if CompilationTarget.is_macos() else "linux"
    comptime want_arch = "amd64" if CompilationTarget.is_x86() else "arm64"
    check(
        qok(
            log,
            'attr(msgs[0], "os.type") == "'
            + want_os
            + '" and attr(msgs[0], "host.arch") == "'
            + want_arch
            + '"',
        ),
        "os attrs",
    )
    check(
        qok(log, 'attr(msgs[0], "service.instance.id") == uid_text(msgs[0])'),
        "service.instance.id is the instance uid",
    )
    check(
        qok(log, 'len(__import__("base64").b64decode(msgs[0]["instance_uid"])) == 16'),
        "16 byte uid",
    )
    check(
        qok(
            log,
            'int(msgs[0]["capabilities"]) == 0x1 | 0x2 | 0x4 | 0x800 | 0x1000 | 0x2000',
        ),
        "capabilities: " + qshow(log, 'msgs[0]["capabilities"]'),
    )
    check(
        qok(
            log,
            (
                'msgs[0]["health"]["healthy"] and "pipeline:logs" in'
                ' msgs[0]["health"]["component_health_map"]'
            ),
        ),
        "health with pipeline children",
    )
    check(
        qok(
            log,
            (
                '"receiver:otlp" in'
                ' msgs[0]["health"]["component_health_map"]["pipeline:logs"]["component_health_map"]'
            ),
        ),
        "component health",
    )
    check(
        qok(
            log,
            (
                '"extension:opamp" in'
                ' msgs[0]["health"]["component_health_map"]["extensions"]["component_health_map"]'
            ),
        ),
        "extension health",
    )
    check(
        qok(log, 'body(msgs[0]) == open("' + cfg + '").read()'),
        "effective config is the config file",
    )
    check(
        qok(
            log,
            (
                'msgs[0]["effective_config"]["config_map"]["config_map"][""]["content_type"]'
                ' == "text/yaml"'
            ),
        ),
        "content type",
    )
    check(
        qok(log, '"remote_config_status" in msgs[0]'),
        "full report carries the (empty) remote config status",
    )
    check(
        qok(
            log, 'all(int(m.get("sequence_num", "0")) == i for i, m in enumerate(msgs))'
        ),
        "sequence numbers count up from 0",
    )
    check(
        qok(log, 'all("agent_description" not in m for m in msgs[1:])'),
        "later messages are not full reports",
    )
    check(
        qok(
            log,
            'all(int(m["capabilities"]) == int(msgs[0]["capabilities"]) for m in msgs)',
        ),
        "capabilities on every message",
    )
    check(
        qok(log, 'len([e for e in ev if e["event"] == "connect"]) == 1'),
        "one connection",
    )
    # persisted uid: the same agent after a restart
    var uid_before = qshow(log, "uid_text(msgs[0])").strip()
    check(
        read_text(state + "/instance_uid").strip() == uid_before,
        "uid persisted in the state dir",
    )
    col_stop(cfg, "101")
    check(
        qwait(log, 'any("agent_disconnect" in m for m in msgs)'),
        "AgentDisconnect on SIGTERM",
    )
    check(
        qwait(log, 'any(e["event"] == "close_frame" for e in ev)'),
        "WebSocket close frame",
    )
    check(
        qok(log, '"health" in [m for m in msgs if "agent_disconnect" in m][0]'),
        "disconnect carries StatusStopping health",
    )
    check(not serves(15010), "collector stopped")
    col_start(cfg, "101")
    check(
        qwait(log, 'len([m for m in msgs if "agent_description" in m]) >= 2'),
        "second run reports",
    )
    check(
        qok(
            log,
            'uid_text([m for m in msgs if "agent_description" in m][1]) == "'
            + uid_before
            + '"',
        ),
        "same instance uid after restart",
    )
    col_stop(cfg, "101")
    srv_stop(log)
    # a configured instance_uid wins over the persisted one
    var cfg2 = "/tmp/opamp_101b.yaml"
    write(
        cfg2,
        collector_cfg(
            "ws://127.0.0.1:15001/v1/opamp",
            15010,
            state,
            "",
            "    instance_uid: 0102030405060708090a0b0c0d0e0f10\n",
        ),
    )
    var log2 = srv_start("101b", 15001)
    col_start(cfg2, "101b")
    check(qwait(log2, "len(msgs) >= 1"), "reports with the configured uid")
    check(
        qok(log2, 'uid_text(msgs[0]) == "01020304-0506-0708-090a-0b0c0d0e0f10"'),
        "configured instance_uid",
    )
    col_stop(cfg2, "101b")
    srv_stop(log2)


def test_102_http_reports() raises:
    """OPAMP-102: over HTTP polling: POST application/x-protobuf, polling interval, same content as WebSocket.
    """
    var state = prep("102")
    var cfg = "/tmp/opamp_102.yaml"
    write(
        cfg,
        collector_cfg(
            "http://127.0.0.1:15002/v1/opamp",
            15011,
            state,
            "        polling_interval: 1s\n        headers:\n          X-Test: abc\n",
        ),
    )
    var log = srv_start("102", 15002)
    col_start(cfg, "102")
    check(qwait(log, "len(msgs) >= 4", 40), "polls: " + col_log("102"))
    check(wait_serves(15011), "collector serves")
    check(
        qok(
            log,
            (
                'all(e["content_type"] == "application/x-protobuf" for e in ev if'
                ' e["event"] == "http_post")'
            ),
        ),
        "content type",
    )
    check(
        qok(
            log,
            (
                'all(e["headers"]["x-test"] == "abc" for e in ev if e["event"] =='
                ' "http_post")'
            ),
        ),
        "custom header",
    )
    check(
        qok(
            log,
            (
                'all(e["headers"]["opamp-instance-uid"] == uid_text(msgs[0]) for e in'
                ' ev if e["event"] == "http_post")'
            ),
        ),
        "Opamp-Instance-Uid header",
    )
    check(
        qok(
            log,
            (
                'attr(msgs[0], "service.name") == "mojo-otelcol" and "health" in'
                " msgs[0] and body(msgs[0]) is not None"
            ),
        ),
        "first POST is a full report",
    )
    check(
        qok(log, 'all(x["time"] - y["time"] > 0.7 for x, y in zip(a[1:], a[:-1]))'),
        "poll spacing >= polling_interval",
    )
    check(
        qok(
            log, 'all(int(m.get("sequence_num", "0")) == i for i, m in enumerate(msgs))'
        ),
        "sequence numbers",
    )
    col_stop(cfg, "102")
    check(
        qwait(log, 'any("agent_disconnect" in m for m in msgs)'),
        "AgentDisconnect POST on SIGTERM",
    )
    check(
        qok(log, 'len([m for m in msgs if "agent_disconnect" in m]) == 1'),
        "exactly one AgentDisconnect POST",
    )
    check(
        qok(log, 'len(set(m.get("sequence_num", "0") for m in msgs)) == len(msgs)'),
        "no sequence number is sent twice",
    )
    srv_stop(log)


def test_103_ws_remote_config() raises:
    """OPAMP-103: remote config over WebSocket: APPLYING then APPLIED, new receiver serves, effective config and health updated, persisted across restarts.
    """
    var state = prep("103")
    var cfg = "/tmp/opamp_103.yaml"
    var remote = "/tmp/opamp_103.remote.yaml"
    _ = sh("rm -f " + remote)
    write(cfg, collector_cfg("ws://127.0.0.1:15003/v1/opamp", 15012, state))
    var log = srv_start("103", 15003, "--config-file " + remote)
    col_start(cfg, "103")
    check(qwait(log, "len(msgs) >= 1"), "connected: " + col_log("103"))
    check(wait_serves(15012), "base receiver")
    check(not serves(15013), "new port not open yet")
    write(remote, remote_rx("2", 15013))
    check(
        last_status_is(log, APPLIED),
        "APPLIED: " + col_log("103") + qshow(log, "statuses"),
    )
    check(
        qok(
            log,
            '"'
            + APPLYING
            + '" in statuses and statuses.index("'
            + APPLYING
            + '") < len(statuses) - 1',
        ),
        "APPLYING reported first: " + qshow(log, "statuses"),
    )
    check(wait_serves(15013), "new receiver serves traffic")
    check(serves(15012), "old receiver keeps serving")
    check(
        qok(
            log,
            (
                '"otlp/2" in [body(m) for m in msgs if "effective_config" in m][-1] and'
                ' "15013" in [body(m) for m in msgs if "effective_config" in m][-1]'
            ),
        ),
        "effective config includes the remote receiver",
    )
    check(
        qok(
            log,
            (
                '"opamp" in [body(m) for m in msgs if "effective_config" in m][-1] and'
                ' "15012" in [body(m) for m in msgs if "effective_config" in m][-1]'
            ),
        ),
        "merged with the base config",
    )
    check(
        qok(
            log,
            (
                '"receiver:otlp/2" in [m for m in msgs if "health" in'
                ' m][-1]["health"]["component_health_map"]["pipeline:logs"]["component_health_map"]'
            ),
        ),
        "health lists the new receiver",
    )
    check(
        qok(
            log,
            'len(__import__("base64").b64decode(last_status["last_remote_config_hash"]))'
            " == 32 and"
            ' __import__("base64").b64decode(last_status["last_remote_config_hash"]).hex()'
            ' == open("'
            + state
            + '/remote_config.hash").read().strip()',
        ),
        "status carries the config hash; persisted",
    )
    check(file_exists(state + "/remote_config.yaml"), "remote config persisted")
    # replace: the first port goes away, a new one comes
    write(remote, remote_rx("3", 15014))
    check(wait_serves(15014), "second remote config applied")
    check(wait_not_serves(15013), "removed receiver is closed")
    check(serves(15012), "base receiver still serves")
    check(
        qok(
            log,
            'statuses[-1] == "'
            + APPLIED
            + '" and statuses.count("'
            + APPLIED
            + '") >= 2',
        ),
        "APPLIED twice",
    )
    # restart with the server down: the persisted remote config is applied at startup
    col_stop(cfg, "103")
    srv_stop(log)
    check(wait_not_serves(15014), "stopped")
    col_start(cfg, "103")
    check(
        wait_serves(15014),
        "persisted remote config restored at startup, server down: " + col_log("103"),
    )
    check(serves(15012), "base receiver")
    var applying_before = qshow(log, 'statuses.count("' + APPLYING + '")').strip()
    var log2 = srv_start("103", 15003, "--config-file " + remote, False)
    check(
        qwait(log, 'len([e for e in ev if e["event"] == "connect"]) >= 2'), "reconnects"
    )
    check(
        qwait(
            log,
            'any("agent_description" in m for m in msgs[-3:]) and'
            ' last_status.get("status") == "'
            + APPLIED
            + '"',
            30,
        ),
        "full report after reconnect carries APPLIED",
    )
    var seen = Int(atol(qshow(log, "len(msgs)").strip()))
    check(
        qwait(log, "len(msgs) >= " + String(seen + 2)),
        "heartbeats continue after the reconnect",
    )
    check(
        qshow(log, 'statuses.count("' + APPLYING + '")').strip() == applying_before,
        "same hash is not applied again",
    )
    col_stop(cfg, "103")
    srv_stop(log2)


def test_104_invalid_config() raises:
    """OPAMP-104: invalid remote configs are reported FAILED with the reason and the old config keeps serving.
    """
    var state = prep("104")
    var cfg = "/tmp/opamp_104.yaml"
    var remote = "/tmp/opamp_104.remote.yaml"
    _ = sh("rm -f " + remote)
    write(cfg, collector_cfg("ws://127.0.0.1:15004/v1/opamp", 15015, state))
    var log = srv_start("104", 15004, "--config-file " + remote)
    col_start(cfg, "104")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15015), "up: " + col_log("104"))
    var effective = String('[body(m) for m in msgs if "effective_config" in m][-1]')
    # 1. dangling reference
    write(remote, "service:\n  pipelines:\n    logs:\n      receivers: [otlp, nope]\n")
    check(last_status_is(log, FAILED), "FAILED for a dangling reference")
    check(
        qok(
            log,
            'last_status["status"] == "'
            + FAILED
            + '" and "nope" in last_status["error_message"]',
        ),
        "error names the problem: " + qshow(log, "last_status"),
    )
    check(serves(15015), "old config keeps serving")
    check(qok(log, '"nope" not in ' + effective), "effective config unchanged")
    # 2. unknown component type
    write(
        remote,
        (
            "receivers:\n  bogus:\nservice:\n  pipelines:\n    logs:\n      receivers:"
            " [otlp, bogus]\n"
        ),
    )
    check(
        qwait(
            log,
            'last_status.get("status") == "'
            + FAILED
            + '" and "bogus" in last_status.get("error_message", "")',
        ),
        "FAILED for an unknown type: " + qshow(log, "last_status"),
    )
    check(serves(15015), "still serving")
    # 3. YAML syntax error
    write(remote, "receivers:\n  otlp/2: [unclosed\n")
    check(
        qwait(
            log,
            'last_status.get("status") == "'
            + FAILED
            + '" and "remote config" in last_status.get("error_message", "")',
        ),
        "FAILED for a YAML error: " + qshow(log, "last_status"),
    )
    # 4. not a map
    write(remote, "- a\n- b\n")
    check(
        qwait(
            log,
            'last_status.get("status") == "'
            + FAILED
            + '" and "must be a YAML map" in last_status.get("error_message", "")',
        ),
        "FAILED for a non-map body: " + qshow(log, "last_status"),
    )
    # 5. component settings the build rejects
    write(
        remote,
        (
            "receivers:\n  otlp/2:\n    protocols:\n      grpc:\n        endpoint:"
            " not-an-endpoint\nservice:\n  pipelines:\n    logs:\n      receivers:"
            " [otlp, otlp/2]\n"
        ),
    )
    check(
        qwait(
            log,
            'last_status.get("status") == "'
            + FAILED
            + '" and "not-an-endpoint" in last_status.get("error_message", "")',
        ),
        "FAILED for bad settings: " + qshow(log, "last_status"),
    )
    check(serves(15015), "still serving after every rejection")
    check(
        qok(
            log,
            'statuses.count("'
            + FAILED
            + '") == 5 and "'
            + APPLIED
            + '" not in statuses',
        ),
        "five FAILED, none APPLIED: " + qshow(log, "statuses"),
    )
    check(
        not file_exists(state + "/remote_config.yaml"),
        "a failed config is not persisted",
    )
    # 6. recovery with a valid config
    write(remote, remote_rx("ok", 15016))
    check(last_status_is(log, APPLIED), "valid config applies after failures")
    check(wait_serves(15016) and serves(15015), "both ports serve")
    col_stop(cfg, "104")
    srv_stop(log)


def test_105_http_remote_config() raises:
    """OPAMP-105: remote config over HTTP polling, including a rejected one."""
    var state = prep("105")
    var cfg = "/tmp/opamp_105.yaml"
    var remote = "/tmp/opamp_105.remote.yaml"
    _ = sh("rm -f " + remote)
    write(
        cfg,
        collector_cfg(
            "http://127.0.0.1:15005/v1/opamp",
            15017,
            state,
            "        polling_interval: 1s\n",
        ),
    )
    var log = srv_start("105", 15005, "--config-file " + remote)
    col_start(cfg, "105")
    check(
        qwait(log, "len(msgs) >= 2", 40) and wait_serves(15017),
        "polling: " + col_log("105"),
    )
    write(remote, "service:\n  pipelines:\n    logs:\n      receivers: [missing]\n")
    check(
        last_status_is(log, FAILED, 40), "FAILED over HTTP: " + qshow(log, "statuses")
    )
    write(remote, remote_rx("h", 15018))
    check(last_status_is(log, APPLIED, 40), "APPLIED over HTTP: " + col_log("105"))
    check(wait_serves(15018) and serves(15017), "new and old ports serve")
    check(
        qok(
            log,
            'statuses[-3:] == ["'
            + APPLYING
            + '", "'
            + APPLIED
            + '"][-2:] or "'
            + APPLYING
            + '" in statuses',
        ),
        "APPLYING reported",
    )
    col_stop(cfg, "105")
    srv_stop(log)


def test_106_rollback_on_bind_failure() raises:
    """OPAMP-106: a config that validates but cannot start (port in use) is FAILED and the previous config is running again.
    """
    var state = prep("106")
    var cfg = "/tmp/opamp_106.yaml"
    var remote = "/tmp/opamp_106.remote.yaml"
    _ = sh("rm -f " + remote)
    write(cfg, collector_cfg("ws://127.0.0.1:15006/v1/opamp", 15019, state))
    _ = sh(
        "python3 -m http.server 15020 --bind 127.0.0.1 > /tmp/opamp_106.occupant.log"
        " 2>&1 & echo $! > /tmp/opamp_106.occupant.pid"
    )
    check(wait_http(15020), "occupant listening")
    var log = srv_start("106", 15006, "--config-file " + remote)
    col_start(cfg, "106")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15019), "up: " + col_log("106"))
    write(remote, remote_rx("busy", 15020))
    check(
        last_status_is(log, FAILED),
        "FAILED when the new receiver cannot bind: "
        + col_log("106")
        + qshow(log, "statuses"),
    )
    check(
        qok(log, '"15020" in last_status["error_message"]'),
        "error mentions the port: " + qshow(log, "last_status"),
    )
    check(wait_serves(15019), "previous configuration is serving again (rolled back)")
    check(not file_exists(state + "/remote_config.yaml"), "failed config not persisted")
    _ = sh("kill $(cat /tmp/opamp_106.occupant.pid) 2>/dev/null")
    check(wait_http_gone(15020), "occupant gone")
    write(remote, remote_rx("free", 15020) + "# retry\n")
    check(
        qwait(log, 'last_status.get("status") == "' + APPLIED + '"'),
        "applies once the port is free: " + qshow(log, "statuses"),
    )
    check(wait_serves(15020) and serves(15019), "both ports")
    col_stop(cfg, "106")
    srv_stop(log)


def test_107_reconnect() raises:
    """OPAMP-107: the agent keeps serving while the server is down and reconnects with backoff (WebSocket and HTTP).
    """
    var state = prep("107")
    var cfg = "/tmp/opamp_107.yaml"
    write(cfg, collector_cfg("ws://127.0.0.1:15007/v1/opamp", 15021, state))
    # collector first, server later
    col_start(cfg, "107")
    check(wait_serves(15021), "collector serves without a server: " + col_log("107"))
    check(
        wait_log("107", "cannot connect"),
        "connection failures logged: " + col_log("107"),
    )
    var log = srv_start("107", 15007)
    check(qwait(log, "len(msgs) >= 1", 20), "connects once the server appears")
    # server restart
    srv_stop(log)
    check(wait_log("107", "connection lost"), "loss detected: " + col_log("107"))
    check(serves(15021), "still serving while disconnected")
    var log2 = srv_start("107", 15007, "", False)
    check(
        qwait(log, 'len([e for e in ev if e["event"] == "connect"]) >= 2', 20),
        "reconnects after the server restart",
    )
    check(
        qwait(log, 'len([m for m in msgs if "agent_description" in m]) >= 2', 20),
        "sends a full report again",
    )
    check(("connection lost" in col_log("107")), "connection loss logged")
    col_stop(cfg, "107")
    srv_stop(log2)
    # HTTP: polling survives a server restart too
    var cfg2 = "/tmp/opamp_107h.yaml"
    write(
        cfg2,
        collector_cfg(
            "http://127.0.0.1:15007/v1/opamp",
            15021,
            state,
            "        polling_interval: 1s\n",
        ),
    )
    var logh = srv_start("107h", 15007)
    col_start(cfg2, "107h")
    check(qwait(logh, "len(msgs) >= 2", 20), "http polling")
    srv_stop(logh)
    check(
        wait_log("107h", "connection lost"), "http failure detected: " + col_log("107h")
    )
    check(serves(15021), "serving while the server is down")
    var logh2 = srv_start("107h", 15007, "", False)
    check(
        qwait(logh, 'len([m for m in msgs if "agent_description" in m]) >= 2', 30),
        "http: full report after the outage",
    )
    col_stop(cfg2, "107h")
    srv_stop(logh2)


def test_108_large_config() raises:
    """OPAMP-108: configs larger than 64 KiB (64-bit frame lengths, many TCP segments), also fragmented by the server.
    """
    var state = prep("108")
    var cfg = "/tmp/opamp_108.yaml"
    var remote = "/tmp/opamp_108.remote.yaml"
    _ = sh("rm -f " + remote)
    write(cfg, collector_cfg("ws://127.0.0.1:15008/v1/opamp", 15022, state))
    var log = srv_start("108", 15008, "--fragment --config-file " + remote)
    col_start(cfg, "108")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15022), "up")
    var body = remote_rx("big", 15023)
    body += "processors:\n  attributes/big:\n    actions:\n"
    for i in range(3000):
        body += (
            "      - key: big.attribute.number."
            + String(i)
            + "\n        action: insert\n        value: value-"
            + String(i)
            + "-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n"
        )
    body += "  # tail\n"
    check(body.byte_length() > 200000, "config is large: " + String(body.byte_length()))
    write(remote, body)
    check(
        last_status_is(log, APPLIED, 60),
        "large config applied: " + col_log("108") + qshow(log, "statuses"),
    )
    check(wait_serves(15023), "new receiver serves")
    check(
        qwait(log, 'any(x["size"] > 200000 for x in a)', 20),
        "effective config reported back in one message",
    )
    check(
        qok(
            log,
            (
                'len([body(m) for m in msgs if "effective_config" in m][-1]) > 200000'
                ' and "big.attribute.number.2999" in [body(m) for m in msgs if'
                ' "effective_config" in m][-1]'
            ),
        ),
        "effective config content intact",
    )
    col_stop(cfg, "108")
    srv_stop(log)


def test_109_sighup() raises:
    """OPAMP-109: SIGHUP re-reads the config file (keeps the remote config); a bad file keeps the old config.
    """
    var state = prep("109")
    var cfg = "/tmp/opamp_109.yaml"
    var remote = "/tmp/opamp_109.remote.yaml"
    _ = sh("rm -f " + remote)
    var base = collector_cfg("ws://127.0.0.1:15009/v1/opamp", 15024, state)
    write(cfg, base)
    var log = srv_start("109", 15009, "--config-file " + remote)
    col_start(cfg, "109")
    check(qwait(log, "len(msgs) >= 1") and wait_serves(15024), "up: " + col_log("109"))
    write(remote, remote_rx("r", 15026))
    check(last_status_is(log, APPLIED) and wait_serves(15026), "remote applied")
    # edit the file: add a second receiver on 15025 and signal
    var edited = base.replace(
        "exporters:\n",
        (
            "  otlp/file:\n    protocols:\n      http:\n        endpoint:"
            " 127.0.0.1:15025\nexporters:\n"
        ),
    )
    edited += "    logs/b:\n      receivers: [otlp/file]\n      exporters: [nop]\n"
    write(cfg, edited)
    check(col_signal(cfg, "109", "HUP") == 0, "SIGHUP sent")
    check(wait_serves(15025), "file change applied on SIGHUP: " + col_log("109"))
    check(
        serves(15024) and wait_serves(15026), "the remote receiver survives the reload"
    )
    check(
        qwait(
            log,
            (
                '"otlp/file" in [body(m) for m in msgs if "effective_config" in m][-1]'
                ' and "otlp/r" in [body(m) for m in msgs if "effective_config" in'
                " m][-1]"
            ),
        ),
        "new effective config reported",
    )
    check(("reloaded" in col_log("109")), "reload logged")
    # a broken file keeps the running config
    write(
        cfg,
        (
            "receivers:\n  otlp:\n    protocols:\n      http:\n        endpoint:"
            " 127.0.0.1:15024\nservice: {}\n"
        ),
    )
    check(col_signal(cfg, "109", "HUP") == 0, "SIGHUP sent")
    check(
        wait_log("109", "keeping the running configuration"),
        "refusal logged: " + col_log("109"),
    )
    check(
        serves(15024) and serves(15025) and serves(15026),
        "bad file: still serving the old config",
    )
    check(
        ("keeping the running configuration" in col_log("109")),
        "failure logged: " + col_log("109"),
    )
    # fixed file again
    write(cfg, base)
    check(col_signal(cfg, "109", "HUP") == 0, "SIGHUP sent")
    check(
        wait_not_serves(15025) and serves(15024) and serves(15026),
        "back to the base file plus the remote config",
    )
    col_stop(cfg, "109")
    srv_stop(log)


def test_110_server_behaviour() raises:
    """OPAMP-110: ping/pong, fragmented frames, ignored connection settings / packages / custom capabilities.
    """
    var state = prep("110")
    var cfg = "/tmp/opamp_110.yaml"
    var remote = "/tmp/opamp_110.remote.yaml"
    _ = sh("rm -f " + remote)
    write(cfg, collector_cfg("ws://127.0.0.1:15040/v1/opamp", 15027, state))
    var log = srv_start(
        "110", 15040, "--ping --fragment --send-ignored --config-file " + remote
    )
    col_start(cfg, "110")
    check(
        qwait(log, 'any(e["event"] == "pong" and e["payload"] == "hi" for e in ev)'),
        "pong answers the server ping",
    )
    write(remote, remote_rx("p", 15028))
    check(
        last_status_is(log, APPLIED) and wait_serves(15028),
        "remote config via fragmented frames with unknown offers alongside",
    )
    check(qwait(log, "len(msgs) >= 6", 20), "heartbeats keep flowing")
    check(
        qok(log, 'not any(e["event"] in ("unmasked_frame", "bad_header") for e in ev)'),
        "client frames masked, header 0",
    )
    check(("error" not in col_log("110")), "no errors logged: " + col_log("110"))
    # the server asks for a full state report
    var n = qshow(log, 'len([m for m in msgs if "agent_description" in m])').strip()
    _ = sh("touch " + log + ".fullstate")
    check(
        qwait(
            log,
            'len([m for m in msgs if "agent_description" in m]) > '
            + n
            + ' and any("effective_config" in m and "agent_description" in m and'
            ' "health" in m for m in msgs[1:])',
            20,
        ),
        "ReportFullState produces a full report",
    )
    col_stop(cfg, "110")
    srv_stop(log)

    # ServerErrorResponse UNAVAILABLE with retry_info (WebSocket)
    var cfg2 = "/tmp/opamp_110b.yaml"
    write(cfg2, collector_cfg("ws://127.0.0.1:15041/v1/opamp", 15029, state))
    var log2 = srv_start("110b", 15041, "--unavailable 2 --retry-after-ms 600")
    col_start(cfg2, "110b")
    check(
        qwait(
            log2,
            'len([e for e in ev if e["event"] == "connect"]) >= 3 and len(msgs) >= 4',
            30,
        ),
        "reconnects after UNAVAILABLE: " + col_log("110b"),
    )
    check(("server unavailable" in col_log("110b")), "logged")
    check(wait_serves(15029), "serving")
    col_stop(cfg2, "110b")
    srv_stop(log2)

    # HTTP 503 + Retry-After
    var cfg3 = "/tmp/opamp_110c.yaml"
    write(
        cfg3,
        collector_cfg(
            "http://127.0.0.1:15042/v1/opamp",
            15030,
            state,
            "        polling_interval: 1s\n",
        ),
    )
    var log3 = srv_start("110c", 15042, "--unavailable 2 --retry-after-ms 1000")
    col_start(cfg3, "110c")
    check(
        qwait(
            log3, 'len(msgs) >= 3 and any("agent_description" in m for m in msgs)', 40
        ),
        "recovers from HTTP 503: " + col_log("110c"),
    )
    check(("HTTP 503" in col_log("110c")), "503 logged")
    col_stop(cfg3, "110c")
    srv_stop(log3)


def test_111_remote_config_disabled() raises:
    """OPAMP-111: without accepts_remote_config a pushed config is ignored; the capability bit is off.
    """
    var state = prep("111")
    var cfg = "/tmp/opamp_111.yaml"
    var remote = "/tmp/opamp_111.remote.yaml"
    write(remote, remote_rx("x", 15032))
    write(
        cfg, collector_cfg("ws://127.0.0.1:15043/v1/opamp", 15031, state, "", "", False)
    )
    var log = srv_start("111", 15043, "--config-file " + remote)
    col_start(cfg, "111")
    check(qwait(log, "len(msgs) >= 2") and wait_serves(15031), "up: " + col_log("111"))
    check(
        wait_log("111", "accepts_remote_config is off"),
        "ignored with a log line: " + col_log("111"),
    )
    check(qwait(log, "len(msgs) >= 3"), "heartbeats keep flowing")
    check(
        qok(
            log,
            (
                'int(msgs[0]["capabilities"]) & 0x2 == 0 and'
                ' int(msgs[0]["capabilities"]) & 0x1000 == 0'
            ),
        ),
        "AcceptsRemoteConfig / ReportsRemoteConfig off",
    )
    check(not serves(15032), "remote config ignored")
    check(
        qok(log, 'all(m.get("remote_config_status", {}) == {} for m in msgs)'),
        "no status reported",
    )
    check(("accepts_remote_config is off" in col_log("111")), "ignored with a log line")
    col_stop(cfg, "111")
    srv_stop(log)


def test_112_validate_rejects_bad_extension() raises:
    """OPAMP-112: `validate` rejects a bad opamp extension config and accepts a good one.
    """
    var good = "/tmp/opamp_112_good.yaml"
    var bad = "/tmp/opamp_112_bad.yaml"
    write(
        good,
        collector_cfg("ws://127.0.0.1:15044/v1/opamp", 15033, "/tmp/opamp_state_112"),
    )
    write(
        bad,
        collector_cfg("ftp://127.0.0.1:15044/v1/opamp", 15033, "/tmp/opamp_state_112"),
    )
    var run = (
        "$MOJO_OTELCOL_BIN" if sh('test -n "$MOJO_OTELCOL_BIN"')
        == 0 else "pixi run mojo run -I build -I . cmd/mojo-otelcol/main.mojo"
    )
    check(
        sh(run + " validate --config " + good + " > /tmp/opamp_112.out 2>&1") == 0,
        "good config validates: " + read_text("/tmp/opamp_112.out"),
    )
    check(
        sh(run + " validate --config " + bad + " > /tmp/opamp_112b.out 2>&1") != 0,
        "bad scheme fails validation",
    )
    check(
        ("unsupported scheme" in read_text("/tmp/opamp_112b.out")),
        "message: " + read_text("/tmp/opamp_112b.out"),
    )


def main() raises:
    """OPAMP_ONLY=105 runs a single test (debugging)."""
    var only = getenv("OPAMP_ONLY", "")
    if only == "" or only == "101":
        test_101_ws_reports()
    if only == "" or only == "102":
        test_102_http_reports()
    if only == "" or only == "103":
        test_103_ws_remote_config()
    if only == "" or only == "104":
        test_104_invalid_config()
    if only == "" or only == "105":
        test_105_http_remote_config()
    if only == "" or only == "106":
        test_106_rollback_on_bind_failure()
    if only == "" or only == "107":
        test_107_reconnect()
    if only == "" or only == "108":
        test_108_large_config()
    if only == "" or only == "109":
        test_109_sighup()
    if only == "" or only == "110":
        test_110_server_behaviour()
    if only == "" or only == "111":
        test_111_remote_config_disabled()
    if only == "" or only == "112":
        test_112_validate_rejects_bad_extension()
    print("test_opamp_e2e: all passed")
