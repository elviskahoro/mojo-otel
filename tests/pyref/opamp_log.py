"""Query an opamp_server.py log.
  opamp_log.py LOG count [kind=a2s] [transport=ws]    number of matching records
  opamp_log.py LOG wait COND [secs]                    wait until COND is true
  opamp_log.py LOG eval EXPR                           print eval(EXPR) over `a` (list of a2s msgs) and `ev` (events)
COND/EXPR are Python expressions over: a (list of AgentToServer dicts, oldest first),
ev (list of event dicts), last_status (last remote_config_status dict or {}).
Exit status 0 when true / printed."""
import json
import sys
import time


def load(path):
    a, ev = [], []
    try:
        for line in open(path):
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if r.get("kind") == "a2s":
                a.append(r)
            else:
                ev.append(r)
    except FileNotFoundError:
        pass
    return a, ev


def attr(m, key):
    """String value of an AgentDescription attribute of message `m`, or None."""
    d = m.get("agent_description", {})
    for k in ("identifying_attributes", "non_identifying_attributes"):
        for kv in d.get(k, []):
            if kv["key"] == key:
                return kv["value"].get("string_value")
    return None


def body(m, name=""):
    """Effective config body (text) of message `m` for file `name`."""
    import base64
    f = m.get("effective_config", {}).get("config_map", {}).get("config_map", {}).get(name)
    return base64.b64decode(f.get("body", "")).decode() if f else None


def uid_text(m):
    import base64
    h = base64.b64decode(m["instance_uid"]).hex()
    return "%s-%s-%s-%s-%s" % (h[:8], h[8:12], h[12:16], h[16:20], h[20:])


def env(path):
    a, ev = load(path)
    msgs = [x["msg"] for x in a]
    st = [m["remote_config_status"] for m in msgs if "remote_config_status" in m]
    return {"a": a, "msgs": msgs, "ev": ev, "last_status": st[-1] if st else {}, "statuses": [s.get("status", "UNSET") for s in st],
            "attr": attr, "body": body, "uid_text": uid_text, "len": len, "int": int, "str": str, "open": open, "any": any, "all": all, "sum": sum, "sorted": sorted}


path, cmd = sys.argv[1], sys.argv[2]
if cmd == "count":
    a, ev = load(path)
    print(len(a))
elif cmd == "wait":
    cond = sys.argv[3]
    deadline = time.time() + float(sys.argv[4] if len(sys.argv) > 4 else 20)
    while time.time() < deadline:
        try:
            if eval(cond, env(path)):
                sys.exit(0)
        except Exception:
            pass
        time.sleep(0.1)
    print("timeout waiting for:", cond, file=sys.stderr)
    sys.exit(1)
elif cmd == "eval":
    v = eval(sys.argv[3], env(path))
    print(v)
    sys.exit(0 if v else 1)
