"""COL-3xx: POST the JSON requests of col_json_data.py to a collector's OTLP/HTTP
receiver and write the normalised file exporter output.
  col_json_diff.py send PORT OUT_PREFIX NORM_FILE [json|proto]
  col_json_diff.py norm PREFIX NORM_FILE     normalise every line of PREFIX.<signal>.jsonl
  col_json_diff.py cmp A B
  col_json_diff.py cmpx REAL OURS N   every real line (N per signal) equals our single line
Defaults (zero values), empty lists and int-vs-double spelling are normalised
(protojson omits defaults; ours may print them)."""
import json, os, sys, time, urllib.request
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import col_json_data as data

def norm(o):
    if isinstance(o, dict):
        d = {k: norm(v) for k, v in o.items()}
        return {k: v for k, v in d.items() if v not in (0, "0", "", False, [], {}, 0.0)}
    if isinstance(o, list):
        return [norm(x) for x in o]
    if isinstance(o, float):
        return float(o)
    return o

def send(port, prefix, normf, lines=1):
    sizes = {}
    for sig, _ in data.SIGNALS:
        f = "%s.%s.jsonl" % (prefix, sig)
        open(f, "a").close()
        sizes[sig] = os.path.getsize(f)
    for sig, fn in data.SIGNALS:
        req = urllib.request.Request("http://127.0.0.1:%s/v1/%s" % (port, sig), json.dumps(fn()).encode(),
                                     {"Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=10)
    out = {}
    for sig, _ in data.SIGNALS:
        f = "%s.%s.jsonl" % (prefix, sig)
        for _ in range(50):
            text = open(f).read().encode()[sizes[sig]:].decode()
            if text.count("\n") >= int(lines): break
            time.sleep(0.2)
        out[sig] = [norm(json.loads(l)) for l in text.splitlines() if l.strip()]
    json.dump(out, open(normf, "w"), indent=1, sort_keys=True)

def diff(a, b, path=""):
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a: print("  only in mojo:", path + "/" + k, json.dumps(b[k])[:120])
            elif k not in b: print("  only in real:", path + "/" + k, json.dumps(a[k])[:120])
            else: diff(a[k], b[k], path + "/" + k)
    elif isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        for i, (x, y) in enumerate(zip(a, b)): diff(x, y, "%s[%d]" % (path, i))
    elif a != b:
        print("  differ:", path, "real=%s mojo=%s" % (json.dumps(a)[:120], json.dumps(b)[:120]))

def cmp(a, b):
    x, y = json.load(open(a)), json.load(open(b))
    if x == y:
        print("IDENTICAL", {k: len(v) for k, v in x.items()}); return
    diff(x, y)
    print("DIFFERENT"); sys.exit(1)

def normfiles(prefix, normf):
    out = {}
    for sig, _ in data.SIGNALS:
        out[sig] = [norm(json.loads(l)) for l in open("%s.%s.jsonl" % (prefix, sig)) if l.strip()]
    json.dump(out, open(normf, "w"), indent=1, sort_keys=True)

def cmpx(real, ours, n):
    x, y = json.load(open(real)), json.load(open(ours))
    bad = 0
    for sig in y:
        if len(y[sig]) != 1 or len(x[sig]) != int(n):
            print("line counts", sig, len(x[sig]), len(y[sig])); bad += 1; continue
        for i, line in enumerate(x[sig]):
            if line != y[sig][0]:
                print("signal %s, real line %d differs:" % (sig, i)); diff(line, y[sig][0]); bad += 1
    print("DIFFERENT" if bad else "IDENTICAL x%s" % n)
    sys.exit(1 if bad else 0)

if __name__ == "__main__":
    if sys.argv[1] == "send": send(*sys.argv[2:6])
    elif sys.argv[1] == "norm": normfiles(*sys.argv[2:4])
    elif sys.argv[1] == "cmpx": cmpx(*sys.argv[2:5])
    else: cmp(*sys.argv[2:4])
