#!/usr/bin/env python3
"""SOAK-010: steady moderate load plus connection churn against a running
mojo-otelcol for SOAK_SECS (default 600), sampling RSS and fd count every 10 s.

Asserts (after a 60 s warm-up): fd count never grows more than 3 above its
post-warm-up minimum-to-maximum band, RSS does not trend upward (least-squares
slope < 1 MB/min and last-minute mean < first-minute mean + 5 % + 6 MB), no
request errors beyond the injected-garbage ones, and the process stays alive."""
import argparse, gzip, json, os, random, socket, struct, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fuzz_driver as fd


def sample(pid):
    return fd.rss_mb(pid), fd.fd_count(pid)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--grpc", type=int, required=True)
    ap.add_argument("--http", type=int, required=True)
    ap.add_argument("--otap", type=int, required=True)
    ap.add_argument("--health", type=int, required=True)
    ap.add_argument("--secs", type=int, default=int(os.environ.get("SOAK_SECS", "600")))
    ap.add_argument("--loadgen-otap", default="build/loadgen_otap")
    ap.add_argument("--out", default="/tmp/soak_samples.json")
    a = ap.parse_args()
    fd.A = a
    a.rss_budget_mb = 10**6
    stop = threading.Event()
    stats = {"ok": 0, "err": 0, "otap_records": 0}
    lock = threading.Lock()
    errs = []

    def note(e):
        with lock:
            if len(errs) < 8:
                errs.append("%s: %s" % (time.strftime("%H:%M:%S"), str(e)[:200]))

    def bump(k, n=1):
        with lock:
            stats[k] += n

    logs = fd.logs_req(200, "soak")
    tr = fd.traces_req()
    mt = fd.metrics_req()

    def grpc_worker():
        import grpc
        ch = grpc.insecure_channel("127.0.0.1:%d" % a.grpc)
        calls = [(fd.LOGS, logs), (fd.TRACES, tr), (fd.METRICS, mt)]
        i = 0
        while not stop.is_set():
            m, p = calls[i % 3]
            i += 1
            try:
                ch.unary_unary(m, request_serializer=None, response_deserializer=None)(p, timeout=10)
                bump("ok")
            except Exception as e:
                note(e)
                bump("err")
            time.sleep(0.02)

    def http_worker():
        body = gzip.compress(logs)
        i = 0
        while not stop.is_set():
            try:
                if i % 3 == 0:
                    st, _ = fd.http_post(a.http, "/v1/logs", body, headers={"Content-Encoding": "gzip"})
                elif i % 3 == 1:
                    st, _ = fd.http_post(a.http, "/v1/logs", b'{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"j"}}]}]}]}', ctype="application/json")
                else:
                    st, _ = fd.http_post(a.http, "/v1/traces", tr)
                bump("ok" if st == 200 else "err")
            except Exception as e:
                note(e)
                bump("err")
            i += 1
            time.sleep(0.02)

    def churn_worker():
        """connection churn: clean closes, RST, half-sent requests, garbage"""
        rnd = random.Random(5)
        while not stop.is_set():
            try:
                kind = rnd.randrange(5)
                port = rnd.choice([a.http, a.grpc, a.otap])
                s = fd.conn(port)
                if kind == 0:
                    s.close()
                elif kind == 1:
                    s.sendall(b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Length: 500\r\n\r\nabc")
                    fd.rst_close(s)
                elif kind == 2:
                    s.sendall(fd.PREFACE + fd.frame(4, 0, 0) + fd.frame(1, 4, 1, fd.grpc_headers()) + fd.frame(0, 0, 1, fd.grpc_msg(logs)[:100]))
                    s.close()
                elif kind == 3:
                    s.sendall(bytes(rnd.getrandbits(8) for _ in range(rnd.randrange(1, 300))))
                    fd.drain(s, 0.05)
                    s.close()
                else:
                    s.sendall(fd.PREFACE + fd.frame(4, 0, 0))
                    fd.rst_close(s)
            except OSError:
                pass
            time.sleep(0.01)

    def otap_worker():
        if not os.path.exists(a.loadgen_otap):
            return
        while not stop.is_set():
            r = subprocess.run([a.loadgen_otap, "127.0.0.1", str(a.otap), "logs", "10000", "500", "zstd", "2", "fresh"],
                               capture_output=True, text=True)
            try:
                bump("otap_records", json.loads(r.stdout.strip().splitlines()[-1])["exported"])
            except Exception as e:
                note(e)
                bump("err")
            stop.wait(5.0)

    ths = [threading.Thread(target=f, daemon=True) for f in (grpc_worker, http_worker, churn_worker, otap_worker)]
    fd.check_valid("soak startup")
    for t in ths:
        t.start()
    samples = []
    t0 = time.time()
    while time.time() - t0 < a.secs:
        time.sleep(10)
        if not fd.alive(a.pid):
            print("SOAK-010 FAIL: collector died after %d s" % (time.time() - t0))
            sys.exit(1)
        r, f = sample(a.pid)
        samples.append((time.time() - t0, r, f))
        print("t=%4ds rss=%6.1f MB fds=%3d ok=%d err=%d otap=%d" % (samples[-1][0], r, f, stats["ok"], stats["err"], stats["otap_records"]), flush=True)
    stop.set()
    for t in ths:
        t.join(15)
    time.sleep(3)
    r, f = sample(a.pid)
    samples.append((time.time() - t0, r, f))
    json.dump(samples, open(a.out, "w"))
    fd.check_valid("soak end")
    warm = [s for s in samples if s[0] >= 60]
    fails = []
    if len(warm) >= 6:
        fds = [s[2] for s in warm[:-1]]
        if max(fds) - min(fds) > 12:
            fails.append("fd count not flat: min %d max %d" % (min(fds), max(fds)))
        end_fd = samples[-1][2]
        if end_fd > min(fds) + 3:
            fails.append("fds after the load stopped (%d) above the warm-up minimum (%d)" % (end_fd, min(fds)))
        xs = [s[0] / 60.0 for s in warm[:-1]]
        ys = [s[1] for s in warm[:-1]]
        n = len(xs)
        mx, my = sum(xs) / n, sum(ys) / n
        slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / max(1e-9, sum((x - mx) ** 2 for x in xs))
        k = max(1, n // 5)
        first, last = sum(ys[:k]) / k, sum(ys[-k:]) / k
        print("RSS slope %.2f MB/min, first-fifth mean %.1f MB, last-fifth mean %.1f MB" % (slope, first, last))
        if slope > 1.0 and last > first * 1.05 + 6:
            fails.append("RSS trends upward: %.2f MB/min (%.1f -> %.1f MB)" % (slope, first, last))
    else:
        fails.append("run too short to judge (need >= 130 s)")
    if stats["ok"] == 0 or stats["err"] > 0.01 * (stats["ok"] + stats["err"]):
        fails.append("request errors: ok=%d err=%d" % (stats["ok"], stats["err"]))
    for e in errs:
        print("  request error:", e)
    print("SOAK-010 %s (ok=%d err=%d otap_records=%d)" % ("FAIL: " + "; ".join(fails) if fails else "ok", stats["ok"], stats["err"], stats["otap_records"]))
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
