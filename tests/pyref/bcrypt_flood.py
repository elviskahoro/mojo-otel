"""COL-1504: a flood of bad bcrypt logins cannot stall unrelated traffic for more than
a bounded time, and the limiter engages (our collector only).

  bcrypt_flood.py WORKDIR   (needs $MOJO_OTELCOL_BIN and the pixi python with bcrypt)

Setup: basicauth with 4 cost-10 bcrypt users (max_failures 5), the otlp HTTP receiver and
a health_check extension on the same poll loop. 1) T = latency of one uncached bcrypt
check. 2) alice logs in (cached). 3) 6 threads flood wrong passwords for bob/carol/dave
(known users) and for unknown users for ~4 s while the main thread sends cached valid
requests (alice) and health_check GETs: every one must answer 200 within
max(10*T, 400 ms) + 300 ms. 4) the flood of N wrong attempts finished in far less than
N*T (the limiter rejected without computing); a locked-out user is 401 even with the
right password (uncached), alice (cached) still 200."""
import base64, json, os, signal, subprocess, sys, threading, time, urllib.error, urllib.request
import bcrypt

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OURS = os.environ["MOJO_OTELCOL_BIN"]
W = sys.argv[1]
os.makedirs(W, exist_ok=True)
HTTP_P, HC_P = 14680, 14681
bad = []


def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c:
        bad.append(m)


users = {u: bcrypt.hashpw(("pw-" + u).encode(), bcrypt.gensalt(10)).decode().replace("$2b$", "$2y$") for u in ("alice", "bob", "carol", "dave", "erin")}
ht = "".join("        %s:%s\n" % (u, h) for u, h in users.items())
cfg = """
extensions:
  basicauth/s:
    htpasswd:
      max_failures: 5
      failure_window: 60s
      inline: |
%s
  health_check:
    endpoint: 127.0.0.1:%d
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%d", auth: {authenticator: basicauth/s}}
exporters:
  file: {path: %s/flood.out.jsonl}
service:
  extensions: [basicauth/s, health_check]
  pipelines:
    logs: {receivers: [otlp], exporters: [file]}
""" % (ht, HC_P, HTTP_P, W)
open(W + "/flood.yaml", "w").write(cfg)
proc = subprocess.Popen([OURS, "--config", W + "/flood.yaml"], cwd=ROOT, stdout=open(W + "/flood.out", "w"), stderr=subprocess.STDOUT, start_new_session=True)
BODY = json.dumps({"resourceLogs": [{"scopeLogs": [{"logRecords": [{"body": {"stringValue": "x"}}]}]}]}).encode()


def post(user, pw, timeout=20):
    h = {"content-type": "application/json", "authorization": "Basic " + base64.b64encode((user + ":" + pw).encode()).decode()}
    t = time.monotonic()
    try:
        code = urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d/v1/logs" % HTTP_P, data=BODY, headers=h), timeout=timeout).status
    except urllib.error.HTTPError as e:
        code = e.code
    return code, (time.monotonic() - t) * 1000


def health():
    t = time.monotonic()
    code = urllib.request.urlopen("http://127.0.0.1:%d/" % HC_P, timeout=20).status
    return code, (time.monotonic() - t) * 1000


try:
    for _ in range(240):
        try:
            health()
            break
        except OSError:
            if proc.poll() is not None:
                raise SystemExit("collector exited early")
            time.sleep(0.25)
    # 1) T: an uncached wrong login (erin, 1 of 5 allowed failures)
    post("erin", "warmup-wrong")
    ts = sorted(post("erin", "wrong-%d" % i)[1] for i in range(3))
    T = ts[1]
    print("T (uncached cost-10 bcrypt check) = %.1f ms" % T)
    check(T > 5, "bcrypt cost 10 takes measurable time (%.1f ms)" % T)
    # 2) alice logs in once: cached
    code, ms = post("alice", "pw-alice")
    check(code == 200, "alice valid login (%d, %.1f ms)" % (code, ms))
    code, cached_ms = post("alice", "pw-alice")
    check(code == 200 and cached_ms < max(T, 50), "cached valid login is fast (%.1f ms vs T %.1f)" % (cached_ms, T))
    # 3) flood
    stop = threading.Event()
    sent = [0]
    lock = threading.Lock()
    t_flood = time.monotonic()

    def flood(names):
        i = 0
        while not stop.is_set():
            n = names[i % len(names)]
            i += 1
            try:
                post(n, "wrong-%d" % i)
            except Exception:
                pass
            with lock:
                sent[0] += 1

    ths = [threading.Thread(target=flood, args=(n,), daemon=True) for n in (["bob"], ["carol"], ["dave"], ["bob", "carol", "dave"], ["nobody1", "nobody2"], ["erin"])]
    for t in ths:
        t.start()
    worst = 0.0
    n_ok = 0
    end = time.monotonic() + 4
    while time.monotonic() < end:
        c1, m1 = post("alice", "pw-alice")
        c2, m2 = health()
        check(c1 == 200 and c2 == 200, "unrelated requests answered during the flood (%s, %s)" % (c1, c2)) if (c1 != 200 or c2 != 200) else None
        n_ok += 1
        worst = max(worst, m1, m2)
        time.sleep(0.02)
    stop.set()
    for t in ths:
        t.join(timeout=30)
    flood_s = time.monotonic() - t_flood
    bound = max(10 * T, 400) + 300
    print("flood: %d attempts in %.1f s, %d unrelated probes, worst latency %.1f ms (bound %.0f ms)" % (sent[0], flood_s, n_ok, worst, bound))
    check(n_ok >= 20, "probed %d times during the flood" % n_ok)
    check(worst <= bound, "worst unrelated latency %.1f ms <= %.0f ms" % (worst, bound))
    # 4) limiter engaged
    check(sent[0] >= 100, "the flood sent %d attempts" % sent[0])
    check(sent[0] * T > 4 * flood_s * 1000, "limiter engaged: %d attempts would cost %.0f ms of bcrypt, the flood took %.0f ms" % (sent[0], sent[0] * T, flood_s * 1000))
    # SEC-101: a locked user is throttled to one verification per second, not
    # shut out, so after the flood the real password gets in.
    # The throttle admits one verification per second per user and the flood's
    # last attempt may be <1 s old, so poll for the next slot instead of racing it.
    code = 0
    for _ in range(40):
        code, ms = post("bob", "pw-bob")
        if code == 200:
            break
        time.sleep(0.1)
    check(code == 200, "throttled (not locked-out) user gets in with the right password (%d)" % code)
    code, ms = post("bob", "wrong-again")
    check(code == 401, "wrong password for a throttled user is 401 (%d)" % code)
    code, ms = post("alice", "pw-alice")
    check(code == 200, "cached user still accepted after the flood (%d)" % code)
finally:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        proc.wait(timeout=20)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
if bad:
    print("%d FAILED" % len(bad))
    sys.exit(1)
print("bcrypt flood ok")
