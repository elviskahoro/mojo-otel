"""COL-4xx: run one filelog scenario against the REAL collector and mojo-otelcol and
compare the file-exporter output (observed times dropped, attribute lists sorted).

  fl_diff.py SCENARIO [--real-only|--mojo-only]

A scenario (tests/pyref/fl_scenarios.py) gives: a config template (env FL_DIR, FL_OUT
are expanded by both collectors), a function that creates/rotates files inside FL_DIR
while the collector runs, and the run time. Ports 14800-14829 are unused here (no
network); the sandbox/CI runs the binary named by MOJO_OTELCOL_BIN."""
import json, os, shutil, signal, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import fl_scenarios as sc

REAL = os.path.join(ROOT, "build/otelcol/otelcol-contrib")


def mojo_cmd(cfg):
    b = os.environ.get("MOJO_OTELCOL_BIN")
    if b:
        return [b, "--config", cfg]
    return ["pixi", "run", "mojo", "run", "-I", "build", "-I", ".", "cmd/mojo-otelcol/main.mojo", "--config", cfg]


def run(which, name, scen):
    d = "/tmp/fl_%s_%s" % (name, which)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    out = d + ".out.jsonl"
    cfgp = d + ".yaml"
    config = scen["config"]
    if isinstance(config, dict):
        config = config[which]
    open(cfgp, "w").write(config)
    if os.path.exists(out):
        os.remove(out)
    if scen.get("pre"):
        scen["pre"](d)
    env = dict(os.environ, FL_DIR=d, FL_OUT=out, PATH=os.environ["HOME"] + "/.pixi/bin:" + os.environ["PATH"])
    phases = scen.get("phases") or [scen["run"]]
    for n, phase in enumerate(phases):
        cmd = [REAL, "--config", cfgp] if which == "real" else mojo_cmd(cfgp)
        log = open(d + ".log", "a")
        p = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            time.sleep(scen.get("warmup", 3 if which == "real" else 12) if n == 0 else 0)  # scenarios poll readiness themselves
            phase(d, which)
            time.sleep(scen.get("tail", 2.5))
        finally:
            try: os.killpg(p.pid, signal.SIGTERM)
            except ProcessLookupError: pass
            try: p.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGKILL); p.wait()
        if os.path.exists(out):  # the real file exporter truncates on start: keep each run's output
            os.rename(out, "%s.phase%d" % (out, n))
    return d, out


def norm(o):
    """protojson omits defaults (zero, empty); ours may print them."""
    if isinstance(o, dict):
        d = {k: norm(v) for k, v in o.items()}
        if isinstance(d.get("values"), list) and all(isinstance(x, dict) and "key" in x for x in d["values"]):
            d["values"] = sorted(d["values"], key=lambda x: x["key"])  # kvlist order is random in the real collector
        return {k: v for k, v in d.items() if v not in (0, "0", "", False, [], {}, 0.0)}
    if isinstance(o, list):
        return [norm(x) for x in o]
    return o


def load(d, out):
    recs = []
    import glob
    lines = []
    for f in sorted(glob.glob(out + ".phase*")) + ([out] if os.path.exists(out) else []):
        lines += open(f).read().splitlines()
    for line in lines:
        if not line.strip():
            continue
        for rl in json.loads(line).get("resourceLogs", []):
            res = sorted(rl.get("resource", {}).get("attributes", []), key=lambda a: a["key"])
            for sl in rl.get("scopeLogs", []):
                for r in sl.get("logRecords", []):
                    r = dict(r)
                    if r.get("body", {}).get("stringValue") == "PROBE":
                        continue  # readiness probe files (fl_scenarios.wait_first_scan)
                    r.pop("observedTimeUnixNano", None)
                    r["attributes"] = sorted(r.get("attributes", []), key=lambda a: a["key"])
                    for a in r["attributes"]:
                        v = a["value"]
                        if "stringValue" in v and isinstance(v["stringValue"], str):
                            v["stringValue"] = v["stringValue"].replace(d, "<D>")
                    if res:
                        r["_resource"] = res
                    recs.append(norm(r))
    key = lambda r: next((a["value"].get("stringValue", "") for a in r.get("attributes", []) if a["key"] == "log.file.name"), "")
    # stable sort by file name keeps per-file order; scenarios without a file name keep arrival order
    if sc_sort:
        recs.sort(key=key)
    return recs


sc_sort = True


def main():
    global sc_sort
    name = sys.argv[1]
    loops = int(os.environ.get("FLAKE_LOOPS", "1"))
    if loops > 1:
        bad = 0
        for i in range(loops):
            if main1(name) != 0:
                bad += 1
        print("LOOP RESULT %s: %d/%d failed" % (name, bad, loops))
        return 1 if bad else 0
    return main1(name)


def main1(name):
    global sc_sort
    scen = sc.SCENARIOS[name]
    sc_sort = scen.get("sort", True)
    if scen.get("sort_all"):
        pass
    rd, ro = run("real", name, scen)
    md, mo = run("mojo", name, scen)
    a, b = load(rd, ro), load(md, mo)
    if scen.get("sort_all"):
        a.sort(key=lambda r: json.dumps(r, sort_keys=True)); b.sort(key=lambda r: json.dumps(r, sort_keys=True))
    print("%s: real=%d mojo=%d records" % (name, len(a), len(b)))
    if a == b and (len(a) > 0 or scen.get("allow_empty")):
        print("IDENTICAL"); return 0
    for i in range(max(len(a), len(b))):
        x = a[i] if i < len(a) else None
        y = b[i] if i < len(b) else None
        if x != y:
            print("first difference at %d:\n real=%s\n mojo=%s" % (i, json.dumps(x)[:600], json.dumps(y)[:600]))
            break
    print("DIFFERENT"); return 1


if __name__ == "__main__":
    sys.exit(main())
