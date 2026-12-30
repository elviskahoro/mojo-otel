#!/usr/bin/env python3
"""Convert captured OTLP/HTTP JSON bodies to Weaver live-check file samples.

Input: a directory of `<n>.plain` files as written by
tests/pyref/otlp_http_server.py (OTLP/JSON export requests from the Mojo
sender). Output: Weaver `--input-source <file> --input-format json` samples
on stdout: one {"log": {...}} / {"metric": {...}} / {"span": {...}} per signal.

Env: LIVECHECK_TAMPER=1 renames `incidentioss.installation.id` to a misnamed
attribute in every sample — the live-check gate must then fail. This proves
the gate bites; it is never set in CI's passing run.
"""

import glob
import json
import os
import sys

TAMPER_FROM = "incidentioss.installation.id"
TAMPER_TO = "incidentioss.installation.identifier"
KIND = {1: "internal", 2: "server", 3: "client", 4: "producer", 5: "consumer"}


def value(v):
    if "stringValue" in v:
        return v["stringValue"], "string"
    if "intValue" in v:
        return int(v["intValue"]), "int"
    if "boolValue" in v:
        return v["boolValue"], "boolean"
    if "doubleValue" in v:
        return v["doubleValue"], "double"
    return None, "string"


def attrs(kvs):
    out = []
    for kv in kvs or []:
        name = kv["key"]
        if os.environ.get("LIVECHECK_TAMPER") and name == TAMPER_FROM:
            name = TAMPER_TO
        val, typ = value(kv.get("value", {}))
        if val is not None:
            out.append({"name": name, "type": typ, "value": val})
    return out


def main() -> int:
    samples = []
    for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.plain"))):
        with open(path) as f:
            body = json.load(f)
        for rl in body.get("resourceLogs", []):
            for sl in rl.get("scopeLogs", []):
                for rec in sl.get("logRecords", []):
                    samples.append({"log": {
                        "attributes": attrs(rec.get("attributes")),
                        "body": rec.get("body", {}).get("stringValue", ""),
                        "event_name": rec.get("eventName", ""),
                        "severity_number": int(rec.get("severityNumber", 0)),
                        "severity_text": rec.get("severityText", ""),
                        "span_id": None, "trace_id": None,
                    }})
        for rm in body.get("resourceMetrics", []):
            for sm in rm.get("scopeMetrics", []):
                for m in sm.get("metrics", []):
                    # OTLP/JSON spells a counter's aggregation "sum".
                    for kind_key, instrument in (("sum", "counter"), ("gauge", "gauge")):
                        agg = m.get(kind_key)
                        if agg:
                            for dp in agg.get("dataPoints", []):
                                samples.append({"metric": {
                                    "name": m["name"], "instrument": instrument,
                                    "unit": m.get("unit", ""),
                                    "data_points": [{"attributes": attrs(dp.get("attributes")),
                                                      "value": int(dp.get("asInt", dp.get("asDouble", 0)))}]}})
        for rs in body.get("resourceSpans", []):
            for ss in rs.get("scopeSpans", []):
                for sp in ss.get("spans", []):
                    samples.append({"span": {
                        "name": sp["name"],
                        "kind": KIND.get(int(sp.get("kind", 0)), "internal"),
                        "attributes": attrs(sp.get("attributes")),
                    }})
    json.dump(samples, sys.stdout)
    print(f"\nconverted {len(samples)} samples", file=sys.stderr)
    return 0 if samples else 1


if __name__ == "__main__":
    sys.exit(main())
