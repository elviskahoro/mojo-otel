"""Compare the Collector's decoded JSON (/tmp/otelcol_scopes_{logs,traces,
metrics}.jsonl) with the OTLP/JSON our encoders produce from the same data
(/tmp/otelcol_scopes_exp_*.jsonl). Both are flattened to one record per
log/span/metric tagged with its resource and scope, so group order (and any
merging of identical groups) does not matter; kvlists compare order-insensitively
(the Go receiver decodes CBOR maps into Go maps); events/links are sorted (OTAP
sorts them). Spans of the 'split' resource are only counted."""
import json, sys

KEEP = {"stringValue", "intValue", "boolValue", "doubleValue", "bytesValue", "value",
        "body", "asInt", "asDouble"}
SORTED_LISTS = {"events", "links", "dataPoints", "exemplars"}


def canon(x, key=None):
    if isinstance(x, dict):
        out = {}
        for k, v in x.items():
            c = canon(v, k)
            if k not in KEEP and c in ("", 0, "0", [], {}, False):
                continue
            out[k] = c
        return out
    if isinstance(x, list):
        l = [canon(v) for v in x]
        if l and all(isinstance(v, dict) and "key" in v for v in l):
            l.sort(key=lambda v: v["key"])
        elif key in SORTED_LISTS:
            l.sort(key=lambda v: json.dumps(v, sort_keys=True))
        return l
    if isinstance(x, float) and x == int(x) and abs(x) < 2**53:
        return int(x)
    return x


def sort_kv(x):
    """kvlist `values` (map AnyValue) are lists of {key,value} too."""
    return x


def flatten(path, rname, sname, iname):
    out = []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        for r in json.loads(line).get(rname, []):
            res = canon(r.get("resource", {}))
            rurl = r.get("schemaUrl", "")
            for s in r.get(sname, []):
                sc = canon(s.get("scope", {}))
                surl = s.get("schemaUrl", "")
                for it in s.get(iname, []):
                    out.append({"res": res, "rurl": rurl, "scope": sc, "surl": surl,
                                "item": canon(it)})
    return out


def service(rec):
    for a in rec["res"].get("attributes", []):
        if a["key"] == "service.name":
            return a["value"]["stringValue"]


def compare(name, rname, sname, iname):
    got = flatten("/tmp/otelcol_scopes_%s.jsonl" % name, rname, sname, iname)
    want = flatten("/tmp/otelcol_scopes_exp_%s.jsonl" % name, rname, sname, iname)
    if name == "traces":
        split = [r for r in got if service(r) == "split"]
        assert len(split) == 70000, len(split)
        assert len({r["item"]["name"] for r in split}) == 70000
        got = [r for r in got if service(r) != "split"]
    g = sorted(json.dumps(r, sort_keys=True) for r in got)
    w = sorted(json.dumps(r, sort_keys=True) for r in want)
    if g != w:
        print("MISMATCH", name, len(g), len(w))
        gs, ws = set(g), set(w)
        for x in sorted(ws - gs)[:3]:
            print("  want only:", x[:1500])
        for x in sorted(gs - ws)[:3]:
            print("  got only: ", x[:1500])
        sys.exit(1)
    print(name, "ok", len(g))


compare("logs", "resourceLogs", "scopeLogs", "logRecords")
compare("traces", "resourceSpans", "scopeSpans", "spans")
compare("metrics", "resourceMetrics", "scopeMetrics", "metrics")
