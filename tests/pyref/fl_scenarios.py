"""filelog scenarios for fl_diff.py (COL-4xx)."""
import os, shutil, time

def w(d, name, data, mode="w"):
    with open(os.path.join(d, name), mode + ("b" if isinstance(data, bytes) else "")) as f:
        f.write(data)

HEAD = """receivers:
  filelog:
    include: ["${env:FL_DIR}/*.log"]
    start_at: beginning
    poll_interval: 100ms
%s
exporters:
  file:
    path: ${env:FL_OUT}
service:
  pipelines:
    logs:
      receivers: [filelog]
      exporters: [file]
"""

def cfg(extra=""):
    return HEAD % extra

SCENARIOS = {}

def scenario(f):
    SCENARIOS[f.__name__] = f()
    return f

@scenario
def basic():
    def run(d, which):
        wait_first_scan(d)
        w(d, "a.log", "hello world\nsecond line\n  padded  \r\n\n\nlast without newline")
        w(d, "b.log", "other file 1\nother file 2\n")
        wait_text(d, "last without newline")  # the unterminated line is flushed after the force-flush period
        w(d, "a.log", "\nappended later\n", "a")
    return {"config": cfg("    include_file_path: true\n    include_file_name_resolved: true\n    include_file_record_number: true\n"), "run": run, "warmup": 1}

def wait_text(d, text, timeout=90):
    """Poll the exporter output until `text` shows up (replaces a fixed sleep after a write)."""
    out = d + ".out.jsonl"
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            if text in open(out).read():
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise SystemExit("timed out waiting for %r in the exporter output" % text)

def wait_offsets(d, which, timeout=60):
    """mojo-otelcol only: the offset_file is written once offsets are committed."""
    if which != "mojo":
        return
    p = d + "/offsets.txt"
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            if os.path.getsize(p) > 0:
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise SystemExit("offset file never written")

def wait_first_scan(d, timeout=90, name="zprobe%d.log"):
    """start_at: end ignores files present at the first scan, but reads files created
    later from the beginning. So create probe files until one is exported: that proves
    the first scan is done (no fixed warmup). Probe records are dropped by fl_diff."""
    out = d + ".out.jsonl"  # fl_diff.run() sets FL_OUT to this
    t0 = time.time()
    n = 0
    while time.time() - t0 < timeout:
        w(d, name % n, "PROBE\n")
        n += 1
        time.sleep(0.3)
        try:
            if "PROBE" in open(out).read():
                return
        except OSError:
            pass
    raise SystemExit("collector never completed its first scan")

@scenario
def start_end():
    def run(d, which):
        wait_first_scan(d)
        w(d, "a.log", "new1\nnew2\n", "a")
        w(d, "c.log", "created later 1\ncreated later 2\n")
    return {"config": cfg().replace("start_at: beginning", "start_at: end"),
            "run": run, "warmup": 1, "pre": lambda d: w(d, "a.log", "old1\nold2\n")}

@scenario
def rotation():
    def run(d, which):
        wait_first_scan(d, name="app.log.zprobe%d")
        w(d, "app.log", "".join("line %d\n" % i for i in range(50)))
        wait_text(d, "line 49")
        # rename + create
        os.rename(d + "/app.log", d + "/app.log.1")
        w(d, "app.log", "".join("new %d\n" % i for i in range(20)))
        wait_text(d, "new 19")
        w(d, "app.log", "more after rotate\n", "a")
        wait_text(d, "more after rotate")
        # copy-truncate
        shutil.copy(d + "/app.log", d + "/app.log.2")
        open(d + "/app.log", "w").close()
        time.sleep(1)  # truncation is not observable in the output: 10 poll intervals
        w(d, "app.log", "".join("after truncate %d\n" % i for i in range(5)), "a")
        wait_text(d, "after truncate 4")
        # truncate in place and write different content
        w(d, "app.log", "fresh content one\nfresh two\n")
    return {"config": cfg().replace('"${env:FL_DIR}/*.log"', '"${env:FL_DIR}/app.log*"'), "run": run, "tail": 3, "warmup": 1}

@scenario
def multiline():
    trace = "".join("2024-01-01 10:00:0%d ERROR boom %d\nTraceback (most recent call last):\n  File \"x.py\", line %d, in <module>\n    raise ValueError\nValueError: bad\n" % (i, i, i) for i in range(3))
    def run(d, which):
        w(d, "ml.log", "junk first line\n" + trace + "2024-01-01 10:00:09 INFO ok\n")
        wait_text(d, "boom 2")  # flushed when the INFO entry starts
        w(d, "ml.log", "2024-01-01 10:00:10 WARN tail entry\n  continuation\n", "a")
        w(d, "end.log", "begin a\ncontinue a\nEND\nbegin b\nEND\nunterminated\n")
    return {"config": """receivers:
  filelog/start:
    include: ["${env:FL_DIR}/ml.log"]
    start_at: beginning
    poll_interval: 100ms
    multiline:
      line_start_pattern: '^\\d{4}-\\d\\d-\\d\\d '
  filelog/end:
    include: ["${env:FL_DIR}/end.log"]
    start_at: beginning
    poll_interval: 100ms
    multiline:
      line_end_pattern: '^END$'
exporters:
  file:
    path: ${env:FL_OUT}
service:
  pipelines:
    logs:
      receivers: [filelog/start, filelog/end]
      exporters: [file]
""", "run": run}

@scenario
def parsers():
    lines = ['192.168.1.1 - bob [05/Mar/2024:10:11:12 +0000] "GET /a?x=1 HTTP/1.1" 200 1234 "-" "curl/8"',
             '10.0.0.7 - - [05/Mar/2024:10:11:13 +0100] "POST /b HTTP/1.1" 503 0 "-" "ua"',
             'garbage not matching']
    js = ['{"level":"error","msg":"boom","n":5,"f":1.5,"b":true,"z":null,"o":{"a":[1,"x",{"q":2}]},"ts":"2024-03-05T10:11:12.5Z"}',
          '{"level":"INFO","msg":"hi","ts":"2024-03-05T10:11:13Z"}', 'not json', '[1,2]',
          '{"level":"warning","msg":"w","ts":"bad"}']
    def run(d, which):
        w(d, "access.log", "\n".join(lines) + "\n")
        w(d, "j.log", "\n".join(js) + "\n")
        w(d, "m.log", "k1=v1 x\nk2=v2 y\n")
    return {"config": """receivers:
  filelog/rx:
    include: ["${env:FL_DIR}/access.log"]
    start_at: beginning
    poll_interval: 100ms
    include_file_path: true
    operators:
      - type: regex_parser
        regex: '^(?P<ip>\\S+) - (?P<user>\\S+) \\[(?P<ts>[^\\]]+)\\] "(?P<method>\\S+) (?P<path>\\S+) [^"]*" (?P<status>\\d+) (?P<size>\\d+)'
        timestamp:
          parse_from: attributes.ts
          layout: '%d/%b/%Y:%H:%M:%S %z'
        severity:
          parse_from: attributes.status
          mapping:
            error: 5xx
            warn: 4xx
            info: 2xx
  filelog/js:
    include: ["${env:FL_DIR}/j.log"]
    start_at: beginning
    poll_interval: 100ms
    operators:
      - type: json_parser
        timestamp:
          parse_from: attributes.ts
          layout_type: gotime
          layout: '2006-01-02T15:04:05Z07:00'
        severity:
          parse_from: attributes.level
      - type: move
        from: attributes.msg
        to: body
      - type: add
        field: attributes.env
        value: prod
      - type: add
        field: resource["service.name"]
        value: svc
      - type: remove
        field: attributes.z
  filelog/mv:
    include: ["${env:FL_DIR}/m.log"]
    start_at: beginning
    poll_interval: 100ms
    operators:
      - type: regex_parser
        regex: '^(?P<k>\\w+)=(?P<v>\\w+) (?P<rest>.*)$'
        parse_to: attributes.parsed
      - type: copy
        from: attributes.parsed.k
        to: attributes.k_copy
      - type: severity_parser
        parse_from: attributes.parsed.rest
        mapping:
          info: x
          error: y
exporters:
  file:
    path: ${env:FL_OUT}
service:
  pipelines:
    logs:
      receivers: [filelog/rx, filelog/js, filelog/mv]
      exporters: [file]
""", "run": run}

@scenario
def unicode():
    def run(d, which):
        w(d, "u.log", "héllo wörld \u65e5\u672c\u8a9e \U0001F600 emoji\nsecond \u00fcber\n".encode("utf-8"))
        w(d, "l1.log", b"caf\xe9 latin1\nna\xefve\n")
        w(d, "bad.log", b"bad \xff\xfe utf8\nok\n")
    return {"config": """receivers:
  filelog/u:
    include: ["${env:FL_DIR}/u.log", "${env:FL_DIR}/bad.log"]
    start_at: beginning
    poll_interval: 100ms
  filelog/l1:
    include: ["${env:FL_DIR}/l1.log"]
    start_at: beginning
    poll_interval: 100ms
    encoding: latin1
exporters:
  file:
    path: ${env:FL_OUT}
service:
  pipelines:
    logs:
      receivers: [filelog/u, filelog/l1]
      exporters: [file]
""", "run": run}

@scenario
def utf16():
    def run(d, which):
        w(d, "le.log", "first line é\nsecond \U0001F600\n".encode("utf-16-le"))
        w(d, "be.log", "alpha\nbeta\n".encode("utf-16-be"))
    return {"config": """receivers:
  filelog/le:
    include: ["${env:FL_DIR}/le.log"]
    start_at: beginning
    poll_interval: 100ms
    encoding: utf-16le
  filelog/be:
    include: ["${env:FL_DIR}/be.log"]
    start_at: beginning
    poll_interval: 100ms
    encoding: utf-16be
exporters:
  file:
    path: ${env:FL_OUT}
service:
  pipelines:
    logs:
      receivers: [filelog/le, filelog/be]
      exporters: [file]
""", "run": run}

@scenario
def globs():
    def run(d, which):
        for sub in ("a", "a/b", "c"):
            os.makedirs(d + "/" + sub, exist_ok=True)
        w(d, "a/x.log", "a-x\n"); w(d, "a/b/y.log", "a-b-y\n"); w(d, "c/z.log", "c-z\n"); w(d, "top.log", "top\n")
        w(d, "a/skip.log", "skipped\n"); w(d, "a/q1.txt", "q1\n"); w(d, "a/q22.txt", "q22\n")
    return {"config": """receivers:
  filelog:
    include: ["${env:FL_DIR}/**/*.log", "${env:FL_DIR}/a/q?.txt"]
    exclude: ["${env:FL_DIR}/**/skip.log", "${env:FL_DIR}/c/*"]
    start_at: beginning
    poll_interval: 100ms
    include_file_path: true
exporters:
  file:
    path: ${env:FL_OUT}
service:
  pipelines:
    logs:
      receivers: [filelog]
      exporters: [file]
""", "run": run}

@scenario
def late_file():
    def run(d, which):
        wait_first_scan(d)
        w(d, "late.log", "appeared late\n")
        w(d, "perm.log", "secret\n")
        os.chmod(d + "/perm.log", 0)
        wait_text(d, "appeared late")
        w(d, "late.log", "second\n", "a")
    return {"config": cfg(), "run": run, "tail": 2, "warmup": 1}

@scenario
def big_lines():
    def run(d, which):
        wait_first_scan(d)
        w(d, "big.log", "x" * 5000 + "\n" + "y" * 100 + "\n" + "z" * 300 + "\nok\n")
    return {"config": cfg("    max_log_size: 1000\n"), "run": run, "warmup": 1}


@scenario
def restart():
    """Offsets survive a restart: the real receiver with the file_storage extension, ours with offset_file."""
    def p1(d, which):
        wait_first_scan(d)
        w(d, "r.log", "".join("run1 %d\n" % i for i in range(30)))
        wait_text(d, "run1 29")
        wait_offsets(d, which)
    def p2(d, which):
        wait_first_scan(d)
        w(d, "r.log", "".join("run2 %d\n" % i for i in range(20)), "a")
        w(d, "new.log", "created while down? no, after restart\n")
        wait_text(d, "after restart")
        wait_text(d, "run2 19")
    def p3(d, which):
        wait_first_scan(d)
        w(d, "r.log", "run3 only\n", "a")
        wait_text(d, "run3 only")
    base = """receivers:
  filelog:
    include: ["${env:FL_DIR}/*.log"]
    start_at: beginning
    poll_interval: 100ms
%s
exporters:
  file:
    path: ${env:FL_OUT}
extensions:
  file_storage:
    directory: ${env:FL_DIR}/storage
service:
  extensions: [file_storage]
  pipelines:
    logs:
      receivers: [filelog]
      exporters: [file]
"""
    real = base % "    storage: file_storage"
    mojo = (base % "    offset_file: ${env:FL_DIR}/offsets.txt").replace("extensions:\n  file_storage:\n    directory: ${env:FL_DIR}/storage\n", "").replace("  extensions: [file_storage]\n", "")
    return {"config": {"real": real, "mojo": mojo}, "phases": [p1, p2, p3], "warmup": 1, "pre": lambda d: os.makedirs(d + "/storage", exist_ok=True)}

@scenario
def bulk():
    import random
    def run(d, which):
        wait_first_scan(d)
        rnd = random.Random(7)
        for f in range(3):
            lines = []
            for i in range(7000):
                k = rnd.randrange(4)
                if k == 0:
                    lines.append('{"level":"%s","msg":"m%d","n":%d,"nested":{"a":[%d,"x"]}}' % (rnd.choice(["info", "ERROR", "warn", "debug"]), i, i, i))
                elif k == 1:
                    lines.append("2024-03-05 10:%02d:%02d,%03d %s worker-%d handled %d items" % (i % 60, i % 60, i % 1000, rnd.choice(["INFO", "WARN", "ERROR"]), i % 8, i))
                elif k == 2:
                    lines.append("   unicode h\u00e9llo \u65e5\u672c %d  " % i)
                else:
                    lines.append("plain line number %d" % i)
            lines.append("BULK-END-%d" % f)
            w(d, "bulk%d.log" % f, "\n".join(lines) + "\n")
        for f in range(3):
            wait_text(d, "BULK-END-%d" % f, 180)
    return {"config": cfg("""    operators:
      - type: json_parser
        if: 'body matches "^{"'
""").replace("        if: 'body matches \"^{\"'\n", ""), "run": run, "tail": 6, "warmup": 1}
