"""COL-1390: generic OTTL differential runner. Every corpus entry (see
tests/pyref/ottl_corpus/*.yaml) is run through the REAL contrib collector and
through mojo-otelcol (file exporter) and the JSON outputs are compared; an
entry whose statement the real collector rejects at startup must be rejected by
mojo-otelcol too (and vice versa).

Usage:
  ottl_diff.py CORPUS.yaml [...] --real BIN --mojo BIN [--only ID] [--json OUT]
  ottl_diff.py --list CORPUS.yaml           print entry ids

Corpus files are a restricted YAML subset (no PyYAML needed): a list of entries,
`- id: x` then 2-space indented `key: value` lines. Values are JSON flow values
or raw text; `statements:` is a block list of raw statement lines (no quoting).
Keys: id, tolerance (relative float tolerance for the comparison), context (log span spanevent metric datapoint resource scope), statements,
conditions (OTTL conditions on the block), error_mode (default ignore), processor
(transform | filter), attrs / body / resource_attrs / scope_attrs (shorthand
values merged over the default item), record (raw OTLP/JSON merged into the
item), metric_type (gauge sum histogram summary exphist), note, xfail (reason:
a known difference; counted as a failure in the pass rate but not a test
failure), reject (true when both collectors must reject the statement).

All entries of one (context) share one collector run: entry i is its own
ResourceX group (schemaUrl "case:i", resource attribute __case=i) and its block
carries the condition resource.attributes["__case"] == "i".
"""
import copy, json, os, re, signal, socket, subprocess, sys, tempfile, time, urllib.request

# ---------------------------------------------------------------- corpus loading

def _val(t):
    t = t.strip()
    if t == "":
        return ""
    try:
        return json.loads(t)
    except ValueError:
        return t

def load(path):
    entries, cur, lst = [], None, None
    for raw in open(path).read().split("\n"):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        if raw.startswith("- "):
            cur = {}
            entries.append(cur)
            lst = None
            raw = "  " + raw[2:]
        if cur is None:
            raise SystemExit("%s: content before first entry: %r" % (path, raw))
        if lst is not None and re.match(r"^    - ", raw):
            cur[lst].append(raw[6:])
            continue
        m = re.match(r"^  ([a-z_]+):(?: (.*))?$", raw)
        if not m:
            raise SystemExit("%s: bad line %r" % (path, raw))
        k, v = m.group(1), m.group(2)
        if k in ("statements", "conditions") and (v is None or v == ""):
            cur[k] = []
            lst = k
        elif k == "statement":
            cur.setdefault("statements", []).append(v)
        elif k == "condition":
            cur.setdefault("conditions", []).append(v)
        else:
            cur[k] = _val(v if v is not None else "")
            lst = None
    for i, e in enumerate(entries):
        e.setdefault("id", "e%d" % i)
        e.setdefault("context", "log")
        e.setdefault("error_mode", "ignore")
        e.setdefault("processor", "transform")
    return entries

# ---------------------------------------------------------------- OTLP builders

def av(v):
    if isinstance(v, bool): return {"boolValue": v}
    if isinstance(v, int): return {"intValue": str(v)}
    if isinstance(v, float): return {"doubleValue": v}
    if isinstance(v, str): return {"stringValue": v}
    if v is None: return {}
    if isinstance(v, list): return {"arrayValue": {"values": [av(x) for x in v]}}
    if isinstance(v, dict): return {"kvlistValue": {"values": [{"key": k, "value": av(x)} for k, x in v.items()]}}
    raise ValueError(v)

def kvs(d):
    return [{"key": k, "value": av(v)} for k, v in d.items() if v is not None]

DEF_ATTRS = {"s": "Hello", "n": 42, "f": 2.5, "b": True, "csv": "a,b,c", "pad": "  xhix  ",
             "json": '{"k":{"z":[1,{"q":2}]},"s":"jv"}', "m": {"x": 1, "y": "why"}, "l": [1, "two", 3.5]}
T0 = "1700000000123456789"
TID = "0102030405060708090a0b0c0d0e0f10"
SID = "1112131415161718"

def merge(dst, src):
    for k, v in src.items():
        dst[k] = v
    return dst

def make_item(e):
    ctx = e["context"]
    if ctx in ("resource", "scope"):  # the carrier follows the signal (logs by default)
        ctx = {"logs": "log", "traces": "span", "metrics": "metric"}[e.get("signal", "logs")]
    attrs = dict(DEF_ATTRS)
    attrs.update(e.get("attrs", {}))
    rec = e.get("record", {})
    if ctx == "log":
        it = {"timeUnixNano": T0, "observedTimeUnixNano": "1700000001000000000", "severityNumber": 9,
              "severityText": "INFO", "body": av(e.get("body", "hello world")),
              "attributes": kvs(attrs), "traceId": TID, "spanId": SID}
    elif ctx in ("span", "spanevent"):
        it = {"traceId": TID, "spanId": SID, "parentSpanId": "2122232425262728", "name": "GET /x", "kind": 2,
              "startTimeUnixNano": T0, "endTimeUnixNano": "1700000000223456789",
              "attributes": kvs(attrs), "status": {"code": 1, "message": "fine"},
              "events": [{"timeUnixNano": T0, "name": "ev", "attributes": kvs(attrs)}],
              "links": [{"traceId": TID, "spanId": "3132333435363738", "attributes": kvs({"lk": "v"})}]}
    else:  # metric, datapoint, resource, scope: the metric is the carrier
        mt = e.get("metric_type", "gauge")
        dps = [{"timeUnixNano": T0, "startTimeUnixNano": "1700000000000000000", "asDouble": 1.5, "attributes": kvs(attrs)},
               {"timeUnixNano": T0, "startTimeUnixNano": "1700000000000000000", "asDouble": 2.5, "attributes": kvs({"s": "other"})}]
        it = {"name": "m.case", "description": "a metric", "unit": "ms"}
        if mt == "gauge": it["gauge"] = {"dataPoints": dps}
        elif mt == "sum": it["sum"] = {"dataPoints": dps, "aggregationTemporality": 2, "isMonotonic": True}
        elif mt == "histogram":
            it["histogram"] = {"aggregationTemporality": 2, "dataPoints": [{"timeUnixNano": T0, "count": "4", "sum": 10.0,
                               "bucketCounts": ["1", "1", "2"], "explicitBounds": [1.0, 5.0], "attributes": kvs(attrs)}]}
        elif mt == "summary":
            it["summary"] = {"dataPoints": [{"timeUnixNano": T0, "count": "4", "sum": 10.0, "attributes": kvs(attrs),
                             "quantileValues": [{"quantile": 0.5, "value": 2.0}, {"quantile": 1.0, "value": 5.0}]}]}
        elif mt == "exphist":
            it["exponentialHistogram"] = {"aggregationTemporality": 2, "dataPoints": [{"timeUnixNano": T0, "count": "4", "sum": 10.0,
                               "scale": 0, "zeroCount": "0", "positive": {"offset": 0, "bucketCounts": ["1", "1", "2"]}, "attributes": kvs(attrs)}]}
    types = ("gauge", "sum", "histogram", "summary", "exponentialHistogram")
    if any(t in rec for t in types):  # a record that brings its own metric data replaces the default
        for t in types:
            it.pop(t, None)
    merge(it, rec)
    return it

def res_scope(e, i):
    ra = {"__case": str(i), "service.name": "svc"}
    ra.update(e.get("resource_attrs", {}))
    sa = {"sk": "sv"}
    sa.update(e.get("scope_attrs", {}))
    return ({"attributes": kvs(ra)}, {"name": "scp", "version": "1.0", "attributes": kvs(sa)})

CTX_SIGNAL = {"log": "logs", "span": "traces", "spanevent": "traces", "metric": "metrics", "datapoint": "metrics"}
def signal_of(e):
    return CTX_SIGNAL.get(e["context"]) or e.get("signal", "logs")

def payload(entries, sig):
    groups = []
    sentinel = {"id": "sentinel", "context": entries[0][1]["context"], "statements": [], "error_mode": "ignore", "processor": "none"}
    for i, e in list(entries) + [(-1, sentinel)]:
        res, sc = res_scope(e, i)
        item = make_item(e)
        if sig == "logs":
            groups.append({"resource": res, "schemaUrl": "case:%d" % i, "scopeLogs": [{"scope": sc, "logRecords": [item]}]})
        elif sig == "traces":
            groups.append({"resource": res, "schemaUrl": "case:%d" % i, "scopeSpans": [{"scope": sc, "spans": [item]}]})
        else:
            groups.append({"resource": res, "schemaUrl": "case:%d" % i, "scopeMetrics": [{"scope": sc, "metrics": [item]}]})
    key = {"logs": "resourceLogs", "traces": "resourceSpans", "metrics": "resourceMetrics"}[sig]
    return {key: groups}

# ---------------------------------------------------------------- config

def q(s):
    return json.dumps(s)

def stmt_key(sig):
    return {"logs": "log_statements", "traces": "trace_statements", "metrics": "metric_statements"}[sig]

def build_config(entries, port, out):
    """entries: list of (case index, entry). One processor, three pipelines."""
    by = {"logs": [], "traces": [], "metrics": []}
    for i, e in entries:
        by[signal_of(e)].append((i, e))
    L = ["receivers:", "  otlp:", "    protocols:", "      http:", "        endpoint: 127.0.0.1:%d" % port,
         "processors:"]
    kinds = {e["processor"] for _, e in entries}
    if "transform" in kinds:
        L += ["  transform:", "    error_mode: ignore"]
        for sig in ("logs", "traces", "metrics"):
            blocks = [(i, e) for i, e in by[sig] if e["processor"] == "transform"]
            if not blocks: continue
            L.append("    %s:" % stmt_key(sig))
            for i, e in blocks:
                L.append("      - context: %s" % e["context"])
                L.append("        error_mode: %s" % e["error_mode"])
                L.append("        conditions:")
                guard = 'resource.attributes["__case"] == "%d"' % i
                if not e.get("conditions"):
                    L.append("          - %s" % q(guard))
                for c in e.get("conditions", []):  # conditions are OR-ed: guard each one
                    L.append("          - %s" % q("%s and (%s)" % (guard, c)))
                L.append("        statements:")
                for s in e["statements"]:
                    L.append("          - %s" % q(s))
    if "filter" in kinds:
        L += ["  filter:", "    error_mode: ignore"]
        names = {"logs": "logs", "traces": "traces", "metrics": "metrics"}
        sub = {"log": "log_record", "span": "span", "spanevent": "spanevent", "metric": "metric",
               "datapoint": "datapoint", "resource": None, "scope": None}
        for sig in ("logs", "traces", "metrics"):
            blocks = [(i, e) for i, e in by[sig] if e["processor"] == "filter"]
            if not blocks: continue
            L.append("    %s:" % names[sig])
            for ctx in ("log", "span", "spanevent", "metric", "datapoint"):
                cs = [(i, e) for i, e in blocks if e["context"] == ctx]
                if not cs: continue
                L.append("      %s:" % sub[ctx])
                for i, e in cs:
                    for s in e["statements"]:
                        # drop only this case's items: scope the OTTL condition to the case
                        L.append("        - %s" % q('resource.attributes["__case"] == "%d" and (%s)' % (i, s)))
    L += ["exporters:", "  file:", "    path: %s" % out, "service:", "  telemetry:", "    metrics:", "      level: none",
          "  pipelines:"]
    proc = "[" + ", ".join(p for p in ("transform", "filter") if p in kinds) + "]"
    for sig in ("logs", "traces", "metrics"):
        L += ["    %s:" % sig, "      receivers: [otlp]", "      processors: %s" % proc, "      exporters: [file]"]
    return "\n".join(L) + "\n"

# ---------------------------------------------------------------- process driving

def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p

class Proc:
    def __init__(self, cmd, log):
        self.log = log
        self.f = open(log, "w")
        self.p = subprocess.Popen(cmd, stdout=self.f, stderr=subprocess.STDOUT, start_new_session=True)

    def wait_ready(self, port, timeout=60):
        end = time.time() + timeout
        while time.time() < end:
            rc = self.p.poll()
            if rc is not None:
                return False
            try:
                socket.create_connection(("127.0.0.1", port), 0.2).close()
                return True
            except OSError:
                time.sleep(0.05)
        return False

    def text(self):
        self.f.flush()
        return open(self.log).read()

    def stop(self):
        if self.p.poll() is None:
            try:
                os.killpg(self.p.pid, signal.SIGTERM)
            except OSError:
                pass
            try:
                self.p.wait(10)
            except subprocess.TimeoutExpired:
                os.killpg(self.p.pid, signal.SIGKILL)
                self.p.wait()
        self.f.close()

def start(binary, entries, tmp, tag):
    """Start a collector for the entries; returns (proc or None, port, out, failure log)."""
    port = free_port()
    out = os.path.join(tmp, tag + ".out.jsonl")
    cfg = os.path.join(tmp, tag + ".yaml")
    open(out, "w").close()
    open(cfg, "w").write(build_config(entries, port, out))
    pr = Proc([binary, "--config", cfg], os.path.join(tmp, tag + ".log"))
    if pr.wait_ready(port):
        return pr, port, out, ""
    pr.p.wait(5) if pr.p.poll() is None else None
    txt = pr.text()
    pr.stop()
    return None, port, out, txt

def rejected_entries(binary, entries, tmp, tag):
    rej_why = {}
    """Return (set of rejected case indexes, running proc, port, out) for the accepted rest."""
    rej, rest, n = {}, list(entries), 0
    while True:
        n += 1
        pr, port, out, txt = start(binary, rest, tmp, "%s%d" % (tag, n))
        if pr is not None:
            return rej, pr, port, out, rest
        if not rest:
            raise SystemExit("collector %s fails to start with no OTTL at all:\n%s" % (binary, txt[-2000:]))
        def esc(x):
            return x.replace("\\", "\\\\").replace('"', '\\"')
        hit = [(i, e) for i, e in rest if any(("'%s'" % s) in txt or ('"%s"' % esc(s)) in txt for s in e["statements"] + e.get("conditions", []))]
        if len(hit) == 0 or len(hit) == len(rest) and len(rest) > 1:
            # unattributable: fall back to probing the entries one by one
            hit = []
            for i, e in rest:
                p1, _, _, t1 = start(binary, [(i, e)], tmp, "%s_s%d" % (tag, i))
                if p1 is None:
                    hit.append((i, e))
                    rej_why[i] = t1
                else:
                    p1.stop()
            if not hit:
                raise SystemExit("collector %s fails to start but no entry rejected:\n%s" % (binary, txt[-2000:]))
        for i, e in hit:
            rej[i] = rej_why.get(i, txt)
        rest = [(i, e) for i, e in rest if i not in rej]

def run_batch(pr, port, out, entries, sig):
    start_size = os.path.getsize(out)
    body = json.dumps(payload(entries, sig)).encode()
    req = urllib.request.Request("http://127.0.0.1:%d/v1/%s" % (port, sig), body, {"Content-Type": "application/json"})
    try:
        st = urllib.request.urlopen(req, timeout=20).status
    except (urllib.error.URLError, TimeoutError, OSError) as ex:
        return ["HTTP-ERROR"]  # a propagated OTTL error fails the request
    end = time.time() + 30
    lines = []
    while time.time() < end:
        txt = open(out, errors="replace").read()[start_size:]
        if "case:-1" in txt:  # the sentinel group went through: this export is complete
            time.sleep(0.1)  # a split export may still be writing its other lines
            lines = [l for l in open(out, errors="replace").read()[start_size:].split("\n") if l.strip()]
            break
        time.sleep(0.05)
        if pr.p.poll() is not None:
            break
    return [json.loads(l) for l in lines]


def settle_none(out, start_size):
    """No export is expected (everything dropped or request failed): give a stray export a moment."""
    time.sleep(0.3)
    return [l for l in open(out, errors="replace").read()[start_size:].split("\n") if l.strip()]

# ---------------------------------------------------------------- normalise / compare

DROP0 = ("observedTimeUnixNano", "severityNumber", "severityText", "droppedAttributesCount", "version", "flags",
         "traceId", "spanId", "parentSpanId", "traceState", "droppedEventsCount", "droppedLinksCount", "schemaUrl",
         "name", "message", "description", "unit", "startTimeUnixNano", "timeUnixNano", "endTimeUnixNano",
         "kind", "code", "count", "zeroCount", "scale", "offset", "zeroThreshold", "isMonotonic",
         "aggregationTemporality", "min", "max", "sum")
def norm(o):
    """protojson omits defaults and empty messages; ours may print them. Numbers compare as floats
    (64-bit ints stay strings in protojson, doubles may print as 1 or 1.0)."""
    if isinstance(o, dict):
        d = {}
        for k, v in o.items():
            v = norm(v)
            if v == [] or v == {}:
                continue
            d[k] = v
        if isinstance(d.get("dataPoints"), list):  # group order after aggregation is random in the real collector
            d["dataPoints"] = sorted(d["dataPoints"], key=lambda x: json.dumps(x, sort_keys=True))
        for k in ("doubleValue", "asDouble", "sum", "min", "max", "value", "quantile", "zeroThreshold"):
            if k in d and isinstance(d[k], (int, float, str)) and not isinstance(d[k], bool):
                try: d[k] = float(d[k])
                except ValueError: pass
        for k in DROP0:
            if d.get(k) in (0, "0", "", 0.0):
                del d[k]
        return d
    if isinstance(o, list):
        l = [float(x) if isinstance(x, (int, float)) and not isinstance(x, bool) else norm(x) for x in o]
        if l and all(isinstance(x, dict) and "key" in x for x in l):
            l.sort(key=lambda x: x["key"])  # map order is random in the real collector (ParseJSON)
        return l
    return o

def groups(lines, sig):
    key = {"logs": "resourceLogs", "traces": "resourceSpans", "metrics": "resourceMetrics"}[sig]
    res = {}
    for ln in lines:
        if ln == "HTTP-ERROR":
            res["http-error"] = [1]
            continue
        for g in ln.get(key, []):
            m = re.match(r"case:(\d+)$", g.get("schemaUrl", ""))
            if not m:
                res.setdefault("?", []).append(norm(g))
            else:
                res.setdefault(int(m.group(1)), []).append(norm({k: v for k, v in g.items() if k != "schemaUrl"}))
    return res

def jd(x):
    return json.dumps(x, sort_keys=True)

def first_diffs(a, b, path="", out=None, limit=4):
    """Short list of the first differing leaves, as 'path: real != mojo'."""
    if out is None: out = []
    if len(out) >= limit: return out
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a: out.append("%s.%s: <absent> != %s" % (path, k, jd(b[k])[:160]))
            elif k not in b: out.append("%s.%s: %s != <absent>" % (path, k, jd(a[k])[:160]))
            else: first_diffs(a[k], b[k], path + "." + k, out, limit)
    elif isinstance(a, list) and isinstance(b, list) and (len(a) == len(b) or all(isinstance(x, dict) and "key" in x for x in a + b)):
        if (a or b) and all(isinstance(x, dict) and "key" in x for x in a + b):
            da, db = {x["key"]: x for x in a}, {x["key"]: x for x in b}
            for k in sorted(set(da) | set(db)):
                if jd(da.get(k)) != jd(db.get(k)):
                    out.append("%s[%s]: %s != %s" % (path, k, jd(da.get(k, {}).get("value", "<absent>"))[:160], jd(db.get(k, {}).get("value", "<absent>"))[:160]))
        else:
            for i, (x, y) in enumerate(zip(a, b)): first_diffs(x, y, "%s[%d]" % (path, i), out, limit)
    elif jd(a) != jd(b):
        out.append("%s: %s != %s" % (path, jd(a)[:160], jd(b)[:160]))
    return out[:limit]

def approx_equal(a, b, tol):
    """Equal up to a relative tolerance on floats (entries with `tolerance:`; the real value comes from Go's math
    package and may differ from libm in the last digits)."""
    if isinstance(a, bool) or isinstance(b, bool):
        return a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return abs(a - b) <= tol * max(abs(a), abs(b), 1e-300)
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(approx_equal(a[k], b[k], tol) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(approx_equal(x, y, tol) for x, y in zip(a, b))
    return a == b

def diff_text(a, b):
    return "\n      " + "\n      ".join(first_diffs(a, b)) + "\n      (real != mojo)"

# ---------------------------------------------------------------- main

def run_file(real, mojo, path, only, tmp):
    entries = [(i, e) for i, e in enumerate(load(path)) if not only or e["id"] in only]
    results = []
    if not entries:
        return results
    sigs = sorted({signal_of(e) for _, e in entries})
    rr, rp, rport, rout, rrest = rejected_entries(real, entries, tmp, "real")
    mr, mp, mport, mout, mrest = rejected_entries(mojo, entries, tmp, "mojo")
    try:
        both = [(i, e) for i, e in entries if i not in rr and i not in mr]
        outs = {}
        for sig in sigs:
            sub = [(i, e) for i, e in both if signal_of(e) == sig and e["error_mode"] != "propagate"]
            for i, e in [(i, e) for i, e in both if signal_of(e) == sig and e["error_mode"] == "propagate"]:
                ra = groups(run_batch(rp, rport, rout, [(i, e)], sig), sig)
                rb = groups(run_batch(mp, mport, mout, [(i, e)], sig), sig)
                outs.setdefault("prop", {})[i] = (ra, rb)
            if not sub:
                continue
            # the collectors were started with their own accepted subsets; entries rejected by only one
            # side are reported below, the rest run in both
            outs[sig] = (groups(run_batch(rp, rport, rout, sub, sig), sig), groups(run_batch(mp, mport, mout, sub, sig), sig))
        for i, e in entries:
            rid = e["id"]
            xf = e.get("xfail")
            if i in rr or i in mr:
                ok = (i in rr) == (i in mr)
                why = lambda t: " (" + re.sub(r"\s+", " ", t.strip().split("\n")[-1])[:220] + ")"
                msg = "" if ok else "startup: real %s%s, mojo %s%s" % ("rejected" if i in rr else "accepted", why(rr[i]) if i in rr else "", "rejected" if i in mr else "accepted", why(mr[i]) if i in mr else "")
            else:
                sig = signal_of(e)
                if e["error_mode"] == "propagate":
                    pa, pb = outs["prop"][i]
                    a, b = pa.get(i, pa.get("http-error", "<dropped>")), pb.get(i, pb.get("http-error", "<dropped>"))
                else:
                    a, b = outs[sig][0].get(i, "<dropped>"), outs[sig][1].get(i, "<dropped>")
                ok = jd(a) == jd(b) or (e.get("tolerance") is not None and approx_equal(a, b, float(e["tolerance"])))
                msg = "" if ok else diff_text(a, b)
                if e.get("reject"):
                    ok, msg = False, "expected both to reject the statement"
            results.append({"file": os.path.basename(path), "id": rid, "ok": ok, "xfail": xf, "msg": msg,
                            "statements": e["statements"]})
    finally:
        rp.stop(); mp.stop()
    return results

def main(argv):
    args = argv[1:]
    if args and args[0] == "--list":
        for p in args[1:]:
            for e in load(p): print(e["id"])
        return 0
    real = mojo = jout = stats_out = stats_verify = None
    only, files = set(), []
    while args:
        a = args.pop(0)
        if a == "--stats": stats_out = args.pop(0)
        elif a == "--verify-stats": stats_verify = args.pop(0)
        elif a == "--real": real = args.pop(0)
        elif a == "--mojo": mojo = args.pop(0)
        elif a == "--only": only.add(args.pop(0))
        elif a == "--json": jout = args.pop(0)
        else: files.append(a)
    real = real or "build/otelcol/otelcol-contrib"
    mojo = mojo or os.environ.get("MOJO_OTELCOL_BIN", "build/mojo-otelcol")
    tmp = tempfile.mkdtemp(prefix="ottl_diff_")
    allr = []
    for f in files:
        allr += run_file(real, mojo, f, only, tmp)
    bad = 0
    for r in allr:
        if r["ok"]:
            if r["xfail"]:
                print("XPASS %s/%s (xfail: %s) now passes" % (r["file"], r["id"], r["xfail"]))
            continue
        if r["xfail"]:
            if os.environ.get("OTTL_DIFF_VERBOSE"):
                print("xfail %s/%s: %s" % (r["file"], r["id"], r["xfail"]))
        else:
            bad += 1
            print("FAIL  %s/%s: %s%s" % (r["file"], r["id"], " ; ".join(r["statements"])[:200], r["msg"]))
    npass = sum(1 for r in allr if r["ok"])
    print("OTTL-DIFF: %d/%d entries match the real collector (%d known gaps, %d unexpected failures)" %
          (npass, len(allr), sum(1 for r in allr if not r["ok"] and r["xfail"]), bad))
    if jout:
        json.dump(allr, open(jout, "w"), indent=1)
    stats = {}
    for r in allr:
        st = stats.setdefault(r["file"], {"total": 0, "passed": 0, "known_gaps": 0})
        st["total"] += 1
        st["passed"] += 1 if r["ok"] else 0
        st["known_gaps"] += 1 if (not r["ok"] and r["xfail"]) else 0
    if stats_out:
        cur = json.load(open(stats_out)) if os.path.exists(stats_out) else {}
        cur.update(stats)
        json.dump(cur, open(stats_out, "w"), indent=1, sort_keys=True)
    if stats_verify and not only:
        want = json.load(open(stats_verify))
        for fn, v in stats.items():
            if want.get(fn) != v:
                print("STATS MISMATCH %s: committed %s, measured %s (rerun with --stats tests/pyref/ottl_corpus_stats.json, then ottl_inventory.py --write)" % (fn, want.get(fn), v))
                bad += 1
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
