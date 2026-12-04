"""COL-2xx: send the same OTLP/JSON logs to a collector's OTLP/HTTP receiver and
dump the (normalised) file exporter output. Usage:
  cs_diff.py send PORT OUT_FILE NORM_FILE   post the cases, wait, write NORM_FILE
  cs_diff.py cmp A B                        exit 1 and print differences
Attribute lists and kvlist bodies are sorted by key (ParseJSON map order is
random in the real collector)."""
import json, os, sys, time, urllib.request

def s(v): return {"stringValue": v}
def rec(body=None, sev=0, text="", attrs=None, bodyv=None):
    r = {"timeUnixNano": "1700000000000000000", "severityNumber": sev, "severityText": text,
         "body": bodyv if bodyv is not None else s(body)}
    if attrs: r["attributes"] = [{"key": k, "value": v} for k, v in attrs]
    return r

def cases():
    long_dbg = "x" * 100 + " debug " + "y" * 200 + " fatal"
    long_late = "z" * 300 + " error"
    return [
        rec('{"level":"warn","msg":"hi","a":{"b":1,"c":[1,2]},"n":1.5,"t":true,"z":null}'),
        rec('2024 INFO start {"level":"error","x":1}'),
        rec('{not json}'),
        rec('plain text error occurred'),
        rec('hello'),
        rec(long_dbg), rec(long_late),
        rec("body", 0, "", [("level", s("FATAL"))]),
        rec("body", 0, "", [("Severity", s("Notice"))]),
        rec("body", 0, "", [("log.level", s("verbose"))]),
        rec("body", 0, "", [("level", s(""))]),
        rec("body", 0, "", [("level", {"intValue": "30"})]),
        rec(bodyv={"kvlistValue": {"values": [{"key": "level", "value": s("debug")}, {"key": "m", "value": {"intValue": "4"}}]}}),
        rec("x", 13), rec("y", 0, "ERROR"), rec("z", 5, "Weird"), rec("w", 24),
        rec("sess", 0, "", [("session.id", s("keep"))]),
        rec('{"msg":"héllo \\"q\\" \\u00e9 <b>&","level":"INFO"}'),
        rec('{"a":{"b":{"c":{"level":"debug"}}}}'),
        rec(''),
        rec(bodyv={"intValue": "42"}), rec(bodyv={"boolValue": True}), rec(bodyv={"doubleValue": 2.5}),
        rec(bodyv={"arrayValue": {"values": [s("a"), {"intValue": "1"}]}}),
        rec('{"log.level":"trace","k":"v"}'),
        rec('{"level":30,"severity":"crit"}'),
        rec('[1,2] error'),
        rec('{"a":1} and {"b":2}'),
        rec('{"a":{"b":1},"c":[{"x":1},{"y":[1,2]}],"e":{}}', 0, "", [("a.b", s("old")), ("keep", s("me"))]),
        rec('{"big":12345678901234,"neg":-3,"f":1e3,"s":"\\u0000x","emptyarr":[]}'),
        rec('{"service.name":"x","level":"Error"}'),
        rec('{"x":1} trailing {"level":"warn"}'),
        rec('  {"level": "warn"}  '),
        rec('line1\n{"level":"warn","m":"a\\nb"}\nline3'),
        rec('Terror in the interference'), rec('ALERT! disk'), rec('dbug: low'), rec('NOTICE me'),
    ]

def fcases():
    def a(**kw):
        d = {"s": s("Hello"), "csv": s("a,b,c"), "n": {"intValue": "42"}, "numstr": s("17"),
             "pad": s("  xhix  "), "json": s('{"k":{"z":[1,{"q":2}]},"s":"jv","e":{}}'),
             "tmp1": s("v1"), "tmp2": s("v22"), "m": {"kvlistValue": {"values": [{"key": "x", "value": {"intValue": "1"}}, {"key": "y", "value": s("é<>&")}]}}}
        d.update(kw)
        return [(k, v) for k, v in d.items()]
    return [
        rec("plain", 9, "", a()),
        rec(bodyv={"kvlistValue": {"values": [{"key": "a", "value": {"kvlistValue": {"values": [{"key": "b", "value": s("deep")}]}}}, {"key": "<k>", "value": {"doubleValue": 2.5}}]}}, attrs=a(json=s("[1,2]"))),
        rec("héllo wörld", 9, "", a(s=s("héllo"), json=s("not json"))),
        rec("", 9, "", a(json=s('{"s":"override","new":true,"n":null}'), pad=s("xx"))),
        rec(bodyv={"intValue": "7"}, attrs=a(numstr=s("1.9e2"), csv=s(""))),
        rec(bodyv={"arrayValue": {"values": [s("a"), {"boolValue": False}]}}, attrs=a(csv=s("a"), json=s("3"))),
    ]

def payload():
    if os.environ.get("CS_CASES") == "funcs":
        return {"resourceLogs": [{"resource": {"attributes": []},
                "scopeLogs": [{"scope": {"name": "app"}, "logRecords": fcases()}]}]}
    return {"resourceLogs": [{
        "resource": {"attributes": [{"key": "service.name", "value": s("shop")},
                                    {"key": "rum.sessionId", "value": s("sess-9")}]},
        "scopeLogs": [{"scope": {"name": "app", "version": "1"}, "logRecords": cases()}]}]}

def norm(o):
    if isinstance(o, dict):
        d = {k: norm(v) for k, v in o.items() if v != []}  # protojson omits empty lists
        if "doubleValue" in d:
            d["doubleValue"] = float(d["doubleValue"])
        for k in ("observedTimeUnixNano", "severityNumber", "severityText", "droppedAttributesCount", "version", "flags", "traceId", "spanId"):
            if d.get(k) in (0, "0", ""):  # protojson omits defaults, ours may print them
                del d[k]
        return d
    if isinstance(o, list):
        l = [norm(x) for x in o]
        if l and all(isinstance(x, dict) and "key" in x and "value" in x for x in l):
            l.sort(key=lambda x: x["key"])
        return l
    return o

def send(port, out, normf):
    open(out, "a").close()
    start = os.path.getsize(out)  # the collector appends: read only what this request adds
    req = urllib.request.Request("http://127.0.0.1:%s/v1/logs" % port, json.dumps(payload()).encode(),
                                 {"Content-Type": "application/json"})
    print(urllib.request.urlopen(req, timeout=10).status)
    for _ in range(50):
        time.sleep(0.2)
        if open(out).read()[start:].count("\n") >= 1: break
    lines = [json.loads(l) for l in open(out).read()[start:].splitlines() if l.strip()]
    recs = []
    for ln in lines:
        for rl in ln.get("resourceLogs", []):
            for sl in rl.get("scopeLogs", []):
                for r in sl.get("logRecords", []):
                    recs.append(norm({"res": rl.get("resource"), "scope": sl.get("scope"), "rec": r}))
    json.dump(recs, open(normf, "w"), indent=1, sort_keys=True)
    print(len(recs), "records")

def cmp(a, b):
    x, y = json.load(open(a)), json.load(open(b))
    bad = 0
    if len(x) != len(y):
        print("record count", len(x), len(y)); bad = 1
    for i, (p, q) in enumerate(zip(x, y)):
        if json.dumps(p, sort_keys=True) != json.dumps(q, sort_keys=True):
            bad += 1
            print("--- record %d body=%r" % (i, json.dumps(p["rec"]["body"])[:100]))
            ra, qa = p["rec"], q["rec"]
            for k in sorted(set(ra) | set(qa)):
                if k == "attributes":
                    da = {x["key"]: x["value"] for x in ra.get(k, [])}
                    db = {x["key"]: x["value"] for x in qa.get(k, [])}
                    for kk in sorted(set(da) | set(db)):
                        if da.get(kk, "<absent>") != db.get(kk, "<absent>"):
                            print("  attr %s\n    real: %s\n    mojo: %s" % (kk, json.dumps(da.get(kk, "<absent>"))[:300], json.dumps(db.get(kk, "<absent>"))[:300]))
                elif ra.get(k) != qa.get(k):
                    print("  %s\n    real: %s\n    mojo: %s" % (k, json.dumps(ra.get(k))[:300], json.dumps(qa.get(k))[:300]))
    print("DIFFS:", bad)
    sys.exit(1 if bad else 0)

if __name__ == "__main__":
    if sys.argv[1] == "send": send(*sys.argv[2:5])
    else: cmp(*sys.argv[2:4])
