"""Compare mojo-otelcol's OpAMP behaviour with the real contrib implementations
against the same reference server (tests/pyref/opamp_server.py):

  1. the real collector's `opamp` extension (build/otelcol/otelcol-contrib), over
     WebSocket and HTTP: first messages (field presence, capabilities,
     description attributes, health map layout, effective config, headers);
  2. the real `opampsupervisor` (build/opampsupervisor/opampsupervisor) driving
     otelcol-contrib: remote config flow (APPLYING/APPLIED, FAILED for a bad
     config, whether the old config keeps serving).

Every difference is listed; those that are intentional (documented in
docs/collector.md, "OpAMP") are whitelisted, anything else fails. Prints SKIP and
exits 0 when the real binaries are missing (scripts/fetch_otelcol.sh, scripts/fetch_opampsupervisor.sh)."""
import base64
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.chdir(ROOT)
CONTRIB = os.path.join(ROOT, "build/otelcol/otelcol-contrib")
SUPERVISOR = os.path.join(ROOT, "build/opampsupervisor/opampsupervisor")
OURS = os.environ.get("MOJO_OTELCOL_BIN", "")
TMP = "/tmp/opamp_compare"
procs = []
diffs = []  # (what, real, ours, intentional?)


def atomic_write(path, text):
    """The reference server watches the file: never let it see a torn write."""
    with open(path + ".tmp", "w") as f:
        f.write(text)
    os.replace(path + ".tmp", path)


def skip(msg):
    print("SKIP:", msg)
    sys.exit(0)


if not (os.access(CONTRIB, os.X_OK) and os.access(SUPERVISOR, os.X_OK)):
    skip("real binaries missing (scripts/fetch_otelcol.sh, scripts/fetch_opampsupervisor.sh)")


def spawn(cmd, log):
    f = open(log, "w")
    p = subprocess.Popen(cmd, stdout=f, stderr=subprocess.STDOUT, start_new_session=True)
    procs.append(p)
    return p


def stop(p, sig=signal.SIGTERM):
    if p.poll() is None:
        try:
            os.killpg(p.pid, sig)
        except ProcessLookupError:
            pass
        try:
            p.wait(timeout=15)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)


def server(port, name, extra=()):
    log = f"{TMP}/{name}.jsonl"
    for suffix in ("", ".ready"):
        if os.path.exists(log + suffix):
            os.remove(log + suffix)
    p = spawn(["python3", "tests/pyref/opamp_server.py", "--port", str(port), "--log", log, "--max-secs", "200", *extra],
              f"{TMP}/{name}.out")
    for _ in range(100):
        if os.path.exists(log + ".ready"):
            return p, log
        time.sleep(0.1)
    raise RuntimeError("server did not start")


def load(log):
    msgs, ev = [], []
    if os.path.exists(log):
        for line in open(log):
            r = json.loads(line)
            (msgs if r["kind"] == "a2s" else ev).append(r)
    return msgs, ev


def wait(log, cond, secs=30):
    end = time.time() + secs
    while time.time() < end:
        msgs, ev = load(log)
        try:
            if cond([m["msg"] for m in msgs], ev):
                return True
        except Exception:
            pass
        time.sleep(0.2)
    return False


def serves(port):
    try:
        r = urllib.request.Request(f"http://127.0.0.1:{port}/v1/logs", data=b"{}", headers={"content-type": "application/json"})
        return urllib.request.urlopen(r, timeout=2).status == 200
    except Exception:
        return False


def wait_serves(port, secs=30):
    end = time.time() + secs
    while time.time() < end:
        if serves(port):
            return True
        time.sleep(0.2)
    return False


def attrs(m, kind):
    return {kv["key"]: kv["value"].get("string_value") for kv in m.get("agent_description", {}).get(kind, [])}


def health_layout(h, depth=0):
    """Nested key structure of a ComponentHealth map (names only)."""
    out = {}
    for k, v in sorted(h.get("component_health_map", {}).items()):
        out[k] = health_layout(v)
    return out


def record(what, real, ours, intentional=""):
    diffs.append((what, real, ours, intentional))


def compare(what, real, ours, intentional=""):
    if real != ours:
        record(what, real, ours, intentional)


def summarize(msgs, n=2):
    """Facts about the first `n` messages of one run."""
    msgs = [m for m in msgs if "agent_disconnect" not in m]
    first = msgs[0]
    union = set()
    for m in msgs[:n]:
        union |= set(m)
    with_desc = next(m for m in msgs if "agent_description" in m)
    healths = [m for m in msgs if "health" in m]
    ok_health = [m for m in healths if m["health"].get("status") == "StatusOK" and "pipeline:logs" in m["health"].get("component_health_map", {})]
    final = ok_health[0] if ok_health else {}
    eff = next((m for m in msgs if "effective_config" in m), {})
    cm = eff.get("effective_config", {}).get("config_map", {}).get("config_map", {})
    return {
        "first_fields": sorted(first),
        "fields_first_two": sorted(union),
        "capabilities": int(first["capabilities"]),
        "identifying": sorted(attrs(with_desc, "identifying_attributes")),
        "non_identifying": sorted(attrs(with_desc, "non_identifying_attributes")),
        "instance_id_attr_equals_uid": attrs(with_desc, "identifying_attributes").get("service.instance.id") == uid_text(first),
        "first_seq": first.get("sequence_num", "0"),
        "health_layout": health_layout(final["health"]) if final else None,
        "health_ok": final["health"].get("status") if final else None,
        "effective_files": sorted(cm),
        "effective_content_type": [cm[k].get("content_type") for k in sorted(cm)],
        "every_message_has_caps": all("capabilities" in m for m in msgs),
        "seq_contiguous": all(int(m.get("sequence_num", "0")) == i for i, m in enumerate(msgs)),
        "distinct_seq": len(set(m.get("sequence_num", "0") for m in msgs)) == len(msgs),
    }


def uid_text(m):
    h = base64.b64decode(m["instance_uid"]).hex()
    return "%s-%s-%s-%s-%s" % (h[:8], h[8:12], h[12:16], h[16:20], h[20:])


def ours_cmd(cfg):
    if OURS:
        return [OURS, "--config", cfg]
    return ["pixi", "run", "mojo", "run", "-I", "build", "-I", ".", "cmd/mojo-otelcol/main.mojo", "--config", cfg]


def real_cfg(transport, port, rx, caps):
    return f"""receivers:
  otlp:
    protocols:
      http:
        endpoint: 127.0.0.1:{rx}
exporters:
  nop:
extensions:
  opamp:
    server:
      {transport}:
        endpoint: {'ws' if transport == 'ws' else 'http'}://127.0.0.1:{port}/v1/opamp
    capabilities:
{caps}
service:
  extensions: [opamp]
  telemetry:
    metrics:
      level: none
  pipelines:
    logs:
      receivers: [otlp]
      exporters: [nop]
"""


def run_ext(transport, port, rx):
    """First messages of the real extension and of ours, same config."""
    res = {}
    for who in ("real", "ours"):
        srv, log = server(port, f"ext_{transport}_{who}")
        cfg = f"{TMP}/ext_{transport}_{who}.yaml"
        if who == "real":
            open(cfg, "w").write(real_cfg(transport, port, rx, "      reports_effective_config: true\n      reports_health: true\n      reports_heartbeat: true"))
            p = spawn([CONTRIB, "--config", cfg], f"{TMP}/ext_{transport}_{who}.log")
        else:
            open(cfg, "w").write(real_cfg(transport, port, rx, "      reports_effective_config: true\n      reports_health: true\n      reports_heartbeat: true")
                                 + "")
            p = spawn(ours_cmd(cfg), f"{TMP}/ext_{transport}_{who}.log")
        ok = wait(log, lambda msgs, ev: any(m.get("health", {}).get("status") == "StatusOK" and "pipeline:logs" in m["health"].get("component_health_map", {}) for m in msgs) and any("effective_config" in m for m in msgs), 60)
        if not ok:
            print(open(f"{TMP}/ext_{transport}_{who}.log").read()[-2000:])
            raise RuntimeError(f"{who} {transport}: no full report")
        wait(log, lambda msgs, ev: len(msgs) >= 3, 5)  # a few heartbeats (best effort)
        stop(p)
        wait(log, lambda msgs, ev: any('agent_disconnect' in m for m in msgs), 5)  # the real HTTP client sends none
        msgs, ev = load(log)
        res[who] = ([m["msg"] for m in msgs], ev, summarize([m["msg"] for m in msgs]))
        stop(srv)
        time.sleep(0.3)
    return res


def compare_ext(transport, res):
    (rm, rev, r), (om, oev, o) = res["real"], res["ours"]
    t = transport
    # capabilities: the real extension also reports available components
    compare(f"{t}: capabilities", hex(r["capabilities"]), hex(o["capabilities"]),
            "real sets ReportsAvailableComponents (0x4000); not implemented here" if r["capabilities"] ^ o["capabilities"] == 0x4000 else "")
    compare(f"{t}: identifying attribute keys", r["identifying"], o["identifying"])
    compare(f"{t}: non-identifying attribute keys", r["non_identifying"], o["non_identifying"])
    compare(f"{t}: service.instance.id == instance_uid", r["instance_id_attr_equals_uid"], o["instance_id_attr_equals_uid"],
            "ours reuses the instance uid as service.instance.id; the real extension has a separate random UUID")
    compare(f"{t}: no sequence number sent twice", r["distinct_seq"], o["distinct_seq"])
    compare(f"{t}: first sequence_num", r["first_seq"], o["first_seq"])
    compare(f"{t}: sequence numbers contiguous", r["seq_contiguous"], o["seq_contiguous"])
    compare(f"{t}: capabilities on every message", r["every_message_has_caps"], o["every_message_has_caps"])
    compare(f"{t}: effective config files", r["effective_files"], o["effective_files"])
    compare(f"{t}: effective config content type", r["effective_content_type"], o["effective_content_type"])
    compare(f"{t}: final health status", r["health_ok"], o["health_ok"])
    compare(f"{t}: health map layout", r["health_layout"], o["health_layout"])
    extra_real = set(r["fields_first_two"]) - set(o["fields_first_two"]) - {"sequence_num"}
    extra_ours = set(o["fields_first_two"]) - set(r["fields_first_two"]) - {"sequence_num"}
    compare(f"{t}: fields only in the real first messages", sorted(extra_real), [],
            "available_components / package_statuses are not implemented here (empty package_statuses is sent by opamp-go)"
            if extra_real <= {"available_components", "package_statuses"} else "")
    compare(f"{t}: fields only in ours", [], sorted(extra_ours))
    # WebSocket: the real extension sends the effective config in a separate second message
    rfirst_eff = "effective_config" in rm[0]
    ofirst_eff = "effective_config" in om[0]
    compare(f"{t}: effective config in the first message", rfirst_eff, ofirst_eff,
            "the real WebSocket client sends it in the second message; one full report here" if (not rfirst_eff and ofirst_eff) else "")
    # disconnect
    rd = [m for m in rm if "agent_disconnect" in m]
    od = [m for m in om if "agent_disconnect" in m]
    compare(f"{t}: AgentDisconnect on shutdown", len(rd), len(od),
            "the real HTTP client sends none; ours sends one final POST" if (t == "http" and len(rd) == 0 and len(od) == 1) else "")
    if rd and od:
        rstat = rd[0].get("health", {}).get("status")
        ostat = od[0].get("health", {}).get("status")
        compare(f"{t}: StatusStopping health with the disconnect", rstat, ostat,
                "the real extension's shutdown message only carries health when its health reporter has not already stopped (timing dependent, seen both ways on Linux and macOS); ours always sends StatusStopping" if (rstat is None and ostat == "StatusStopping") else "")
    if t == "http":
        rh = [e["headers"] for e in rev if e["event"] == "http_post"]
        oh = [e["headers"] for e in oev if e["event"] == "http_post"]
        keys = ["content-type", "opamp-instance-uid"]
        compare("http: request headers (content-type, opamp-instance-uid)", [[h.get(k) is not None and k for k in keys] for h in rh][:1], [[h.get(k) is not None and k for k in keys] for h in oh][:1])
        compare("http: content-type value", rh[0]["content-type"], oh[0]["content-type"])
        compare("http: Opamp-Instance-Uid is the uuid text", rh[0]["opamp-instance-uid"] == uid_text(rm[0]), oh[0]["opamp-instance-uid"] == uid_text(om[0]))
    return r, o


def statuses(msgs):
    return [m["remote_config_status"].get("status", "UNSET").replace("RemoteConfigStatuses_", "")
            for m in msgs if "remote_config_status" in m and m["remote_config_status"]]


def remote_body(name, port):
    return (f"receivers:\n  otlp/{name}:\n    protocols:\n      http:\n        endpoint: 127.0.0.1:{port}\n"
            f"service:\n  pipelines:\n    logs:\n      receivers: [otlp, otlp/{name}]\n")


def run_remote(who, port, rx, new_rx):
    """Push a good, a bad and a good config; return what was observed."""
    remote = f"{TMP}/remote_{who}.yaml"
    if os.path.exists(remote):
        os.remove(remote)  # before the server starts: it offers whatever exists
    srv, log = server(port, f"remote_{who}", ["--config-file", remote])
    state = f"{TMP}/state_{who}"
    shutil.rmtree(state, ignore_errors=True)
    if who == "supervisor":
        base = f"{TMP}/sup_base.yaml"
        open(base, "w").write(f"""receivers:
  otlp:
    protocols:
      http:
        endpoint: 127.0.0.1:{rx}
exporters:
  nop:
service:
  pipelines:
    logs:
      receivers: [otlp]
      exporters: [nop]
  telemetry:
    metrics:
      level: none
""")
        cfg = f"{TMP}/sup.yaml"
        open(cfg, "w").write(f"""server:
  endpoint: ws://127.0.0.1:{port}/v1/opamp
capabilities:
  accepts_remote_config: true
  reports_effective_config: true
  reports_own_metrics: false
  reports_health: true
agent:
  executable: {CONTRIB}
  config_files:
    - {base}
storage:
  directory: {state}
""")
        p = spawn([SUPERVISOR, "--config", cfg], f"{TMP}/remote_{who}.log")
    else:
        cfg = f"{TMP}/ours_cfg.yaml"
        open(cfg, "w").write(real_cfg("ws", port, rx, "      reports_effective_config: true\n      reports_health: true").replace(
            "    capabilities:\n", f"    state_dir: {state}\n    capabilities:\n      accepts_remote_config: true\n      reports_remote_config: true\n"))
        p = spawn(ours_cmd(cfg), f"{TMP}/remote_{who}.log")
    if not (wait(log, lambda msgs, ev: len(msgs) > 0, 60) and wait_serves(rx, 60)):
        print(open(f"{TMP}/remote_{who}.log").read()[-3000:])
        raise RuntimeError(f"{who}: did not start")
    out = {"who": who}
    out["caps"] = int(load(log)[0][0]["msg"]["capabilities"])
    # good config
    atomic_write(remote, remote_body("a", new_rx))
    out["good_applied"] = wait(log, lambda msgs, ev: statuses(msgs)[-1:] == ["APPLIED"], 60) and wait_serves(new_rx, 30)
    out["old_serves_after_good"] = serves(rx)
    out["statuses_good"] = statuses([m["msg"] for m in load(log)[0]])
    hashes = {m["msg"]["remote_config_status"].get("last_remote_config_hash") for m in load(log)[0] if m["msg"].get("remote_config_status")}
    out["hash_echoed"] = sorted(h for h in hashes if h)
    # bad config: dangling reference
    n_before = len(statuses([m["msg"] for m in load(log)[0]]))
    atomic_write(remote, "service:\n  pipelines:\n    logs:\n      receivers: [otlp, missing_receiver]\n")
    out["bad_failed"] = wait(log, lambda msgs, ev: statuses(msgs)[-1:] == ["FAILED"], 60)
    end = time.time() + 10  # poll: the real supervisor may take a while to settle
    while time.time() < end and not (serves(rx) and serves(new_rx)):
        time.sleep(0.5)
    out["old_serves_after_bad"] = serves(rx) and serves(new_rx)
    msgs = [m["msg"] for m in load(log)[0]]
    out["statuses_all"] = statuses(msgs)
    failed = [m["remote_config_status"] for m in msgs if m.get("remote_config_status", {}).get("status") == "RemoteConfigStatuses_FAILED"]
    out["failed_message"] = failed[-1].get("error_message", "") if failed else ""
    out["effective_after_bad_has_missing"] = any("missing_receiver" in (base64.b64decode(m["effective_config"]["config_map"]["config_map"].get("", {}).get("body", "")).decode(errors="replace"))
                                                 for m in msgs if "effective_config" in m)
    stop(p)
    subprocess.run(["pkill", "-x", "otelcol-contrib"])
    stop(srv)
    return out


def main():
    os.makedirs(TMP, exist_ok=True)
    try:
        for t, port, rx in (("ws", 15055, 15058), ("http", 15056, 15059)):
            res = run_ext(t, port, rx)
            r, o = compare_ext(t, res)
            print(f"--- {t}: real caps {hex(r['capabilities'])}, ours {hex(o['capabilities'])}; "
                  f"real identifying {r['identifying']} non-identifying {r['non_identifying']}")
        rs = run_remote("supervisor", 15057, 15060, 15058)
        ro = run_remote("ours", 15057, 15060, 15058)
        compare("remote: capabilities (supervisor with accepts_remote_config vs ours with accepts+reports)", hex(rs["caps"]), hex(ro["caps"]))
        compare("remote: good config applied and serving", rs["good_applied"], ro["good_applied"])
        compare("remote: old receiver keeps serving after the good config", rs["old_serves_after_good"], ro["old_serves_after_good"])
        compare("remote: status sequence for the good config", rs["statuses_good"], ro["statuses_good"])
        compare("remote: a remote config hash is echoed back", len(rs["hash_echoed"]) >= 1, len(ro["hash_echoed"]) >= 1)
        compare("remote: bad config reported FAILED", rs["bad_failed"], ro["bad_failed"])
        compare("remote: previous config serves after the bad config", rs["old_serves_after_bad"], ro["old_serves_after_bad"],
                "the real supervisor leaves the crashed agent down (FAILED, no rollback); ours rolls back" if (not rs["old_serves_after_bad"] and ro["old_serves_after_bad"]) else "")
        compare("remote: overall status sequence", rs["statuses_all"], ro["statuses_all"])
        print(f"--- supervisor FAILED message: {rs['failed_message'][:200]!r}")
        print(f"--- ours       FAILED message: {ro['failed_message'][:200]!r}")
    finally:
        for p in procs:
            stop(p, signal.SIGKILL)
        subprocess.run(["pkill", "-x", "otelcol-contrib"])
    bad = [d for d in diffs if not d[3]]
    print(f"\n{len(diffs)} difference(s), {len(diffs) - len(bad)} intentional:")
    for what, real, ours, why in diffs:
        print(f"  [{'intentional' if why else 'UNEXPECTED'}] {what}: real={real!r} ours={ours!r}" + (f"  ({why})" if why else ""))
    if bad:
        sys.exit(1)
    print("opamp_compare: ok")


main()
