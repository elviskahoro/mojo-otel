#!/usr/bin/env bash
# COL-801/802: resourcedetection env+system output of mojo-otelcol vs the REAL
# otelcol-contrib on this machine (needs build/otelcol, build/mojo-otelcol; ports 14920/14921).
set -u
export OTEL_RESOURCE_ATTRIBUTES="a.b=c,x=y%20z" OTEL_SERVICE_NAME=svc
sed 's/14920/14921/; s#/tmp/rd_real.out#/tmp/rd_mojo.out#' tests/pyref/rd_real.yaml > /tmp/rd_mojo.yaml
rm -f /tmp/rd_real.out /tmp/rd_mojo.out
build/otelcol/otelcol-contrib --config tests/pyref/rd_real.yaml >/tmp/rd1.log 2>&1 & p1=$!
build/mojo-otelcol --config /tmp/rd_mojo.yaml >/tmp/rd2.log 2>&1 & p2=$!
sleep 4
python3 tests/pyref/pq_client.py 14920 0 1; python3 tests/pyref/pq_client.py 14921 0 1
sleep 1; kill $p1 $p2
python3 - <<'PY'
import json
def attrs(f):
    d = json.loads(open(f).readline())
    return sorted((a["key"], list(a["value"].values())[0]) for a in d["resourceLogs"][0]["resource"]["attributes"])
a, b = attrs("/tmp/rd_real.out"), attrs("/tmp/rd_mojo.out")
print(a); print(b)
raise SystemExit(0 if a == b else 1)
PY
