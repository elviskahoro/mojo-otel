"""usage: check_otap_traces_collector.py FILE NBATCHES. Compares what the real
collector decoded from OTAP (file exporter JSON) with the span fixture, exactly:
names, ids, parent ids, kind, times, trace state, attributes (str/int/double/
bool), status, events (+attrs), links (+attrs), resource and scope."""
import json, os, sys
sys.path.insert(0, os.path.dirname(__file__))
import check_otap_traces_lib as L

def val(v):
    (k, x), = v.items()
    return int(x) if k == "intValue" else x

def attrs(lst):
    return {a["key"]: val(a["value"]) for a in lst or []}

got = []
for line in open(sys.argv[1]):
    for rs in json.loads(line)["resourceSpans"]:
        res = attrs(rs["resource"].get("attributes"))
        for ss in rs["scopeSpans"]:
            sc = (ss["scope"]["name"], ss["scope"].get("version", ""))
            for s in ss["spans"]:
                st = s.get("status", {})
                got.append({
                    "name": s["name"], "kind": s.get("kind", 0),
                    "trace_id": s["traceId"], "span_id": s["spanId"],
                    "parent": s.get("parentSpanId", ""),
                    "start": int(s["startTimeUnixNano"]), "end": int(s["endTimeUnixNano"]),
                    "trace_state": s.get("traceState", ""),
                    "attrs": attrs(s.get("attributes")),
                    "status": (st.get("code", 0), st.get("message", "")),
                    "events": [(e["name"], int(e["timeUnixNano"]), attrs(e.get("attributes")))
                               for e in s.get("events", [])],
                    "links": [(l["traceId"], l["spanId"], l.get("traceState", ""),
                               attrs(l.get("attributes"))) for l in s.get("links", [])],
                    "res": res, "scope": sc,
                })
nb = int(sys.argv[2])
want = [L.canon(s) for b in range(nb) for s in L.expected_batch(b)]
assert len(got) == len(want), (len(got), len(want))
for g, w in zip(got, want):
    assert g == w, "\nGOT  %r\nWANT %r" % (g, w)
print("check_otap_traces_collector ok", len(got))
