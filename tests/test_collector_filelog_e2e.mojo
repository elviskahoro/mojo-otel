"""COL-450..COL-459: the `filelog` receiver in a collector process.
COL-450: ClickStack-like run: filelog -> memory_limiter -> the ClickStack `transform`
blocks -> batch -> ClickHouse, rows read back with SELECT.
COL-451: offsets persist across a restart (SIGTERM, lines appended while down).
COL-452: throughput on a 100 MB file (records counted from the --stats dump)."""

from mojo_otel.collector.util import setenv
from tests.pyref.ch_harness import CH_HTTP, start_clickhouse, stop_clickhouse
from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    wait_health,
)
from tests.pyref.harness import check, read_text, sh, sleep_ms

comptime DIR = "/tmp/mojo_otel_fl_e2e"


def query(sql: String) raises -> String:
    var q = sql
    with open("/tmp/col_fl_q.sql", "w") as f:
        f.write(q + " FORMAT TSVRaw")
    check(
        sh(
            "curl -s --noproxy '*' --data-binary @/tmp/col_fl_q.sql 'http://127.0.0.1:"
            + String(CH_HTTP)
            + "/' > /tmp/col_fl_q.out"
        )
        == 0,
        "curl",
    )
    return String(read_text("/tmp/col_fl_q.out").strip())


def wait_exit(cfg: String, pid: String) -> Bool:
    for _i in range(300):
        if not collector_alive(cfg, pid):
            return True
        sleep_ms(100)
    return False


def lines(path: String) raises -> Int:
    var n = 0
    with open(path, "r") as f:
        for c in f.read().as_bytes():
            if c == 10:
                n += 1
    return n


def main() raises:
    if sh('test -n "$MOJO_OTELCOL_BIN"') != 0:
        print("COL-450..452 skipped (needs the built binary: MOJO_OTELCOL_BIN)")
        return
    # ---- COL-450 ClickStack-like ----
    _ = sh("rm -rf " + DIR + " && mkdir -p " + DIR)
    with open(DIR + "/app.log", "w") as f:
        f.write(
            "2024-03-05 10:11:12 ERROR db down\n2024-03-05 10:11:13 WARN slow"
            ' query\njust some text\n{"level":"warn","user":{"id":5}}\n'
        )
    start_clickhouse()
    setenv("CH_ENDPOINT", "http://127.0.0.1:" + String(CH_HTTP))
    setenv("FL_DIR", DIR)
    var cfg = String("tests/pyref/filelog_clickstack.yaml")
    check(
        sh(collector_cmd(cfg, "/tmp/col_fl_cs.log", "/tmp/col_fl_cs.pid")) == 0, "start"
    )
    var ok = wait_health(14801)
    var err = String("")
    if not ok:
        _ = sh("tail -20 /tmp/col_fl_cs.log")
    try:
        check(ok, "collector did not start")
        sleep_ms(1500)
        with open(DIR + "/app.log", "a") as f:
            f.write("2024-03-05 10:11:14 INFO appended after start\n")
        sleep_ms(500)
    except e:
        err = String(e)
    _ = signal_collector(cfg, "/tmp/col_fl_cs.pid", "TERM")
    var gone = wait_exit(cfg, "/tmp/col_fl_cs.pid")
    try:
        check(err == "", err)
        check(gone, "collector did not exit on SIGTERM")
        var rows = query(
            "SELECT Body, SeverityText, SeverityNumber, LogAttributes['msg'],"
            " LogAttributes['log.file.name'], LogAttributes['session.id'], ServiceName,"
            " toString(toUnixTimestamp(Timestamp)) FROM clickstack.otel_logs ORDER BY"
            " Body"
        )
        var want = String(
            "2024-03-05 10:11:12 ERROR db down\terror\t17\tdb"
            " down\tapp.log\tsess-7\tshop\t1709633472\n2024-03-05 10:11:13 WARN slow"
            " query\twarn\t13\tslow"
            " query\tapp.log\tsess-7\tshop\t1709633473\n2024-03-05 10:11:14 INFO"
            " appended after start\tinfo\t9\tappended after"
            " start\tapp.log\tsess-7\tshop\t1709633474\njust some"
            " text\tinfo\t9\t\tapp.log\tsess-7\tshop\t"
        )
        check(
            rows.startswith(want),
            "COL-450 parsed log rows (timestamps from the log line; observed time when"
            " absent): ["
            + rows
            + "]",
        )
        check(
            query("SELECT count() FROM clickstack.otel_logs") == "5",
            "COL-450 five rows: " + query("SELECT count() FROM clickstack.otel_logs"),
        )
        var js = query(
            "SELECT LogAttributes['level'], LogAttributes['user.id'], SeverityText FROM"
            " clickstack.otel_logs WHERE Body LIKE '{%'"
        )
        check(
            js == "warn\t5\twarn",
            "COL-450 JSON line parsed by the transform: [" + js + "]",
        )
        print("COL-450 ok")
    except e:
        stop_clickhouse()
        raise e^
    stop_clickhouse()

    # ---- COL-451 restart resumes from the offset file ----
    _ = sh("rm -rf " + DIR + " && mkdir -p " + DIR)
    setenv("FL_OUT", DIR + "/out.jsonl")
    setenv("FL_OFFSETS", DIR + "/offsets.txt")
    var pcfg = String("tests/pyref/filelog_proc.yaml")
    with open(DIR + "/a.log", "w") as f:
        for i in range(100):
            f.write("first run " + String(i) + "\n")
    check(
        sh(collector_cmd(pcfg, "/tmp/col_fl_p.log", "/tmp/col_fl_p.pid")) == 0,
        "start 1",
    )
    sleep_ms(4000)
    _ = signal_collector(pcfg, "/tmp/col_fl_p.pid", "TERM")
    check(wait_exit(pcfg, "/tmp/col_fl_p.pid"), "exit 1")
    check(sh("test -s " + DIR + "/offsets.txt") == 0, "COL-451 offset file written")
    with open(DIR + "/a.log", "a") as f:
        for i in range(50):
            f.write("second run " + String(i) + "\n")
    check(
        sh(collector_cmd(pcfg, "/tmp/col_fl_p.log", "/tmp/col_fl_p.pid")) == 0,
        "start 2",
    )
    sleep_ms(4000)
    _ = signal_collector(pcfg, "/tmp/col_fl_p.pid", "TERM")
    check(wait_exit(pcfg, "/tmp/col_fl_p.pid"), "exit 2")
    var out = read_text(DIR + "/out.jsonl")
    var first = out.count("first run ")
    var second = out.count("second run ")
    check(
        first == 100 and second == 50,
        "COL-451 no duplicates, nothing lost across a restart: first="
        + String(first)
        + " second="
        + String(second),
    )
    print("COL-451 ok")

    # ---- COL-452 100 MB file ----
    _ = sh("rm -rf " + DIR + " && mkdir -p " + DIR)
    setenv("FL_OFFSETS", DIR + "/offsets.txt")
    check(
        sh(
            "python3 -I -c \"import sys; l=''.join('2024-03-05 10:11:12 INFO request"
            " %07d handled in 12ms user=u%03d path=/api/v1/items/%d\\n' % (i, i%1000,"
            " i) for i in range(10000)); f=open('"
            + DIR
            + "/big.log','w'); [f.write(l) for _ in range(120)]\""
        )
        == 0,
        "generate",
    )
    var bcfg = String("tests/pyref/filelog_big.yaml")
    check(
        sh(collector_cmd(bcfg, "/tmp/col_fl_b.log", "/tmp/col_fl_b.pid")) == 0,
        "start big",
    )
    var rc = sh(
        "python3 -I tests/pyref/fl_wait.py "
        + DIR
        + "/offsets.txt "
        + DIR
        + "/big.log 300 | tee /tmp/col_fl_b.secs"
    )
    _ = signal_collector(bcfg, "/tmp/col_fl_b.pid", "TERM")
    check(wait_exit(bcfg, "/tmp/col_fl_b.pid"), "exit big")
    check(rc == 0, "COL-452 the 100 MB file was not fully read in 300 s")
    var log = read_text("/tmp/col_fl_b.log")
    check(
        log.count('"id":"filelog","accepted":1200000') == 1,
        "COL-452 all 1,200,000 records of the 100 MB file reached the pipeline: " + log,
    )
    print(
        "COL-452 ok: 1.2M records / 100 MB in "
        + String(read_text("/tmp/col_fl_b.secs").strip())
        + " s"
    )
