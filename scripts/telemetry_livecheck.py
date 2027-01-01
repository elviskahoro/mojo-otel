#!/usr/bin/env python3
"""Live-check real Mojo-sender emissions against the Weaver registry.

Builds telemetry/scenario.mojo (SDK + OTLP/HTTP JSON exporters, generated
constants only), runs it against a capture receiver, converts the captured
OTLP/JSON to Weaver samples (scripts/otlp_to_weaver.py), and runs
`weaver registry live-check --fail-on violation`. Weaver 0.30.0's
--fail-on-coverage-below needs a v2 registry, so coverage is computed here:
distinct registry signal names present in the scenario must reach
FAIL_BELOW (0.5). The scenario emits all 10 registry signals (coverage 1.00).

Env: WEAVER=/path/to/weaver, LIVECHECK_TAMPER=1 (must fail), REGISTRY_DIR
(default telemetry/registry/incidentioss).

Run in the RWX sandbox / CI task (Weaver and pixi/Mojo are not installed in
the editing VM): see .rwx/telemetry.yml.
"""

import glob
import json
import os
import subprocess
import sys
import tempfile
import time

FAIL_BELOW = 0.5
REGISTRY_SIGNALS = {
    "incidentioss.alert_ingested", "incidentioss.incident_lifecycle",
    "incidentioss.queue_message", "incidentioss.mcp_tool_invoked",
    "incidentioss.alerts.ingested", "incidentioss.incidents.lifecycle",
    "incidentioss.queue.messages", "incidentioss.mcp.tools.invoked",
    "incidentioss.ingest_alert", "incidentioss.worker_process_message",
}
ROOT = os.path.join(os.path.dirname(__file__), "..")


def run(cmd, **kw):
    print("+", " ".join(cmd), flush=True)
    return subprocess.run(cmd, capture_output=True, text=True, timeout=900, **kw)


def main() -> int:
    weaver = os.environ.get("WEAVER", "weaver")
    registry = os.environ.get("REGISTRY_DIR", "telemetry/registry/incidentioss")
    tmp = tempfile.mkdtemp(prefix="mojo-livecheck-")
    server = subprocess.Popen(
        [sys.executable, "-I", "tests/pyref/otlp_http_server.py", "14318", tmp + "/cap"],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        time.sleep(2)
        os.makedirs(os.path.join(ROOT, "build"), exist_ok=True)
        link = os.path.join(ROOT, "build", "mojo_otel")
        if not os.path.lexists(link):
            os.symlink("../src", link)
        if run(["pixi", "run", "mojo", "build", "-I", "build", "-I", ".",
                "telemetry/scenario.mojo", "-o", tmp + "/scenario"], cwd=ROOT).returncode:
            print("scenario build failed", file=sys.stderr); return 1
        proc = run([tmp + "/scenario"], cwd=ROOT)
        print(proc.stdout, proc.stderr, file=sys.stderr)
        if proc.returncode:
            return 1
        time.sleep(1)
    finally:
        server.terminate()

    conv = run([sys.executable, "scripts/otlp_to_weaver.py", tmp + "/cap"], cwd=ROOT)
    if conv.returncode:
        print("OTLP conversion found no samples", conv.stderr, file=sys.stderr); return 1
    samples = json.loads(conv.stdout)
    covered = set()
    for s in samples:
        covered.add(s.get("log", {}).get("event_name") or s.get("metric", {}).get("name")
                    or s.get("span", {}).get("name"))
    coverage = len(covered & REGISTRY_SIGNALS) / len(REGISTRY_SIGNALS)
    print(f"scenario signal coverage: {coverage:.2f} (fail below {FAIL_BELOW}); "
          f"missing: {sorted(REGISTRY_SIGNALS - covered)}")
    src, report = tmp + "/samples.json", tmp + "/report.json"
    with open(src, "w") as f:
        json.dump(samples, f)
    proc = subprocess.run(
        [weaver, "registry", "live-check", "-r", registry, "--input-source", src,
         "--input-format", "json", "-o", report, "--format", "json",
         "--fail-on", "violation"],
        cwd=ROOT, capture_output=True, text=True, timeout=300)
    print(proc.stdout[-3000:]); print(proc.stderr[-3000:], file=sys.stderr)
    if coverage < FAIL_BELOW:
        print("COVERAGE BELOW THRESHOLD", file=sys.stderr); return 1
    return proc.returncode


if __name__ == "__main__":
    sys.exit(main())
