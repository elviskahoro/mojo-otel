"""Probe: run corpus entries through the REAL collector only and print the exported item
(attributes / body), to learn the real output before implementing a function.
Usage: ottl_probe.py CORPUS.yaml --real BIN [--only ID]"""
import json, os, sys, tempfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ottl_diff as d

def find(o, key):
    if isinstance(o, dict):
        if o.get("key") == key and "value" in o: return o["value"]
        for v in o.values():
            r = find(v, key)
            if r is not None: return r
    elif isinstance(o, list):
        for v in o:
            r = find(v, key)
            if r is not None: return r

def plain(v):
    if "kvlistValue" in v: return {x["key"]: plain(x["value"]) for x in v["kvlistValue"]["values"]}
    if "arrayValue" in v: return [plain(x) for x in v["arrayValue"].get("values", [])]
    return list(v.values())[0] if v else None

def brief(g):
    r = find(g, "r")
    return json.dumps(plain(r), sort_keys=True)[:1500] if r is not None else json.dumps(g, sort_keys=True)[:int(os.environ.get("PROBE_MAX", "600"))]

def main(argv):
    args, only, real, files = argv[1:], set(), "build/otelcol/otelcol-contrib", []
    while args:
        a = args.pop(0)
        if a == "--real": real = args.pop(0)
        elif a == "--only": only.add(args.pop(0))
        else: files.append(a)
    tmp = tempfile.mkdtemp(prefix="ottl_probe_")
    for f in files:
        entries = [(i, e) for i, e in enumerate(d.load(f)) if not only or e["id"] in only]
        rr, rp, port, out, rest = d.rejected_entries(real, entries, tmp, "real")
        try:
            for sig in sorted({d.signal_of(e) for _, e in rest}):
                sub = [(i, e) for i, e in rest if d.signal_of(e) == sig]
                g = d.groups(d.run_batch(rp, port, out, sub, sig), sig)
                for i, e in sub:
                    print("%s: %s\n   => %s" % (e["id"], " ; ".join(e["statements"])[:150], brief(g.get(i, "<dropped>"))))
        finally:
            rp.stop()
        for i, e in entries:
            if i in rr:
                print("%s: %s\n   => REJECTED: %s" % (e["id"], " ; ".join(e["statements"]), rr[i].strip().split("\n")[-1][:700]))
main(sys.argv)
