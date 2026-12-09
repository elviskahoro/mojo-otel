"""COL-600..COL-609: multi-process scaling (`--workers N`, `service.workers`).

COL-600 workers validation (CLI and config), COL-601 four workers share the
receiver ports (SO_REUSEPORT) and 1M records from 32 connections land exactly
once, COL-602 SIGTERM drains every worker's batch processor and exits 0,
COL-603 `--stats` is the sum over workers, COL-604 supervisor health_check
(200 with all workers up, worker counts), COL-605 a worker killed with SIGKILL
is restarted and retrying senders still land everything (in-flight data of
the killed worker may be lost: bounded), COL-606 a port that cannot be shared
is reported once and the supervisor exits non-zero, COL-607 single-instance
receivers (testdata) run in worker 0 only, COL-608 file exporter writes one
file per worker. Needs the built binary (MOJO_OTELCOL_BIN), Linux, and python
with grpc + opentelemetry-proto (pixi env). Ports 14870-14879."""

from std.sys import CompilationTarget
from mojo_otel.collector.util import find_at
from tests.pyref.colproc import use_binary
from tests.pyref.harness import check, read_text, sh, sleep_ms

comptime BIN = "$MOJO_OTELCOL_BIN"
comptime PY = "pixi run python3 tests/pyref/workers_load.py"


def none_left(kids_file: String) -> String:
    """Shell: every pid listed in `kids_file` is gone (strict; a bounded 30 s poll, not a sleep).
    """
    return (
        "for i in $(seq 300); do left=0; for p in $(cat "
        + kids_file
        + "); do kill -0 $p 2>/dev/null && left=1; done; test $left -eq 0 && exit 0;"
        " sleep 0.1; done; exit 1"
    )


def write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def cfg(workers: String, batch: Bool, outp: String, grpc: Int, health: Int) -> String:
    var s = (
        "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint: 127.0.0.1:"
        + String(grpc)
        + "\n"
    )
    s += "processors:\n  batch:\n    send_batch_size: 100000\n    timeout: 1h\n"
    s += "exporters:\n  file:\n    path: " + outp + "\n"
    s += (
        "extensions:\n  health_check:\n    endpoint: 127.0.0.1:" + String(health) + "\n"
    )
    s += (
        "service:\n  workers: "
        + workers
        + "\n  extensions: [health_check]\n  pipelines:\n    logs:\n      receivers:"
        " [otlp]\n"
    )
    if batch:
        s += "      processors: [batch]\n"
    s += "      exporters: [file]\n"
    return s


def num(text: String, key: String) -> Int:
    """The integer after `"key":` in a JSON text, -1 when absent."""
    var i = find_at(text, '"' + key + '":')
    if i < 0:
        return -1
    var b = text.as_bytes()
    var j = i + key.byte_length() + 3
    if j < len(b) and b[j] == 32:
        j += 1
    var n = 0
    var any = False
    while j < len(b) and b[j] >= 48 and b[j] <= 57:
        n = n * 10 + Int(b[j]) - 48
        any = True
        j += 1
    return n if any else -1


def main() raises:
    comptime if CompilationTarget.is_macos():
        print(
            "SKIP: --workers is Linux-only (SO_REUSEPORT does not load-balance on"
            " macOS)"
        )
        return
    check(use_binary(), "COL-600 needs MOJO_OTELCOL_BIN (the built binary)")
    _ = sh("rm -f /tmp/colw_*")

    # COL-600: validation
    write("/tmp/colw_ok.yaml", cfg("2", False, "/tmp/colw_x.jsonl", 14870, 14871))
    check(
        sh(BIN + " validate --config /tmp/colw_ok.yaml > /tmp/colw_v.out 2>&1") == 0,
        "COL-600 workers: 2 validates",
    )
    check(
        sh(
            BIN
            + " validate --config /tmp/colw_ok.yaml --workers auto > /tmp/colw_v.out"
            " 2>&1"
        )
        == 0,
        "COL-600 --workers auto",
    )
    check(
        sh(
            BIN
            + " validate --config /tmp/colw_ok.yaml --workers 0 > /tmp/colw_v.out 2>&1"
        )
        != 0,
        "COL-600 --workers 0 rejected",
    )
    check(
        find_at(read_text("/tmp/colw_v.out"), "--workers") >= 0,
        "COL-600 message names the flag: " + read_text("/tmp/colw_v.out"),
    )
    check(
        sh(
            BIN
            + " validate --config /tmp/colw_ok.yaml --workers many > /tmp/colw_v.out"
            " 2>&1"
        )
        != 0,
        "COL-600 --workers many rejected",
    )
    var bad = List[String]()
    bad.append("0")
    bad.append("-3")
    bad.append("1.5")
    bad.append("lots")
    bad.append("1000")
    for b in bad:
        write("/tmp/colw_bad.yaml", cfg(b, False, "/tmp/colw_x.jsonl", 14870, 14871))
        check(
            sh(BIN + " validate --config /tmp/colw_bad.yaml > /tmp/colw_v.out 2>&1")
            != 0,
            "COL-600 workers: " + b + " rejected",
        )
        check(
            find_at(read_text("/tmp/colw_v.out"), "service.workers") >= 0,
            "COL-600 message for " + b + ": " + read_text("/tmp/colw_v.out"),
        )

    # COL-601..604: 4 workers, 1M records from 32 connections, batch holds data until SIGTERM
    write("/tmp/colw_main.yaml", cfg("4", True, "/tmp/colw_main.jsonl", 14872, 14873))
    check(
        sh(
            "("
            + BIN
            + " --config /tmp/colw_main.yaml --stats > /tmp/colw_main.log 2>&1 & echo"
            " $! > /tmp/colw_main.pid)"
        )
        == 0,
        "start",
    )
    check(
        sh(
            "for i in $(seq 100); do curl -s --noproxy '*' http://127.0.0.1:14873/ |"
            " grep -q '\"workers_up\":4' && exit 0; sleep 0.1; done; exit 1"
        )
        == 0,
        "COL-604 health reports 4 workers up",
    )
    check(
        sh("test $(pgrep -P $(cat /tmp/colw_main.pid) | wc -l) -eq 4") == 0,
        "COL-601 four worker processes",
    )
    check(
        sh(
            "curl -s -o /dev/null -w '%{http_code}' --noproxy '*'"
            " http://127.0.0.1:14873/ | grep -q 200"
        )
        == 0,
        "COL-604 health 200",
    )
    check(
        sh(
            "curl -s -o /dev/null -w '%{http_code}' --noproxy '*'"
            " http://127.0.0.1:14873/nope | grep -q 404"
        )
        == 0,
        "COL-604 health 404 on other path",
    )
    check(
        sh(
            PY
            + " send --port 14872 --procs 32 --reqs 31 --batch 1000 --prefix m >"
            " /tmp/colw_send.json"
        )
        == 0,
        "COL-601 send",
    )
    var sent = num(read_text("/tmp/colw_send.json"), "sent")
    check(sent == 992000, "COL-601 sent 992000, got " + String(sent))
    check(
        sh(
            PY
            + " send --port 14872 --procs 1 --reqs 8 --batch 1000 --prefix n >"
            " /tmp/colw_send2.json"
        )
        == 0,
        "send tail",
    )  # 1000000 total
    # remember this run's own workers: a machine-wide `pgrep -x mojo-otelcol` also counts collectors of
    # anything else running on the box (another shard, an earlier leaked test, a developer's run)
    check(
        sh(
            "pgrep -P $(cat /tmp/colw_main.pid) > /tmp/colw_main.kids; test $(wc -l <"
            " /tmp/colw_main.kids) -eq 4"
        )
        == 0,
        "COL-602 four workers recorded",
    )
    check(sh("kill -TERM $(cat /tmp/colw_main.pid)") == 0, "COL-602 SIGTERM")
    check(
        sh(
            "for i in $(seq 300); do kill -0 $(cat /tmp/colw_main.pid) 2>/dev/null ||"
            " exit 0; sleep 0.1; done; exit 1"
        )
        == 0,
        "COL-602 supervisor exits after SIGTERM",
    )
    check(
        sh(none_left("/tmp/colw_main.kids")) == 0,
        (
            "COL-602 no worker left (strict, polled up to 30 s for the kernel to finish"
            " tearing them down)"
        ),
    )
    check(
        sh("ls /tmp/colw_main.jsonl.worker-* | wc -l | grep -q 4") == 0,
        "COL-608 one file per worker",
    )
    check(
        sh(
            PY
            + " count /tmp/colw_main.jsonl.worker-0 /tmp/colw_main.jsonl.worker-1"
            " /tmp/colw_main.jsonl.worker-2 /tmp/colw_main.jsonl.worker-3 >"
            " /tmp/colw_count.json"
        )
        == 0,
        "count",
    )
    var cnt = read_text("/tmp/colw_count.json")
    check(
        num(cnt, "total") == 1000000 and num(cnt, "unique") == 1000000,
        "COL-601/602 exactly 1M records landed once: " + cnt,
    )
    var log = read_text("/tmp/colw_main.log")
    check(
        num(log, "workers") == 4 and num(log, "restarts") == 0,
        "COL-603 stats has workers/restarts: " + log,
    )
    var i = find_at(log, '"id":"otlp"')
    check(
        i >= 0 and num(String(log[byte=i:]), "accepted") == 1000000,
        "COL-603 summed receiver accepted == 1M: " + log,
    )
    i = find_at(log, '"id":"file"')
    check(
        i >= 0 and num(String(log[byte=i:]), "sent") == 1000000,
        "COL-603 summed exporter sent == 1M: " + log,
    )
    check(
        sh("test $(grep -c 'worker .* failed' /tmp/colw_main.log) -eq 0") == 0,
        "no worker failure",
    )

    # COL-605: kill -9 one worker under load, supervisor restarts it, retrying senders finish
    write("/tmp/colw_kill.yaml", cfg("4", False, "/tmp/colw_kill.jsonl", 14874, 14875))
    check(
        sh(
            "("
            + BIN
            + " --config /tmp/colw_kill.yaml > /tmp/colw_kill.log 2>&1 & echo $! >"
            " /tmp/colw_kill.pid)"
        )
        == 0,
        "start kill run",
    )
    check(
        sh(
            "for i in $(seq 100); do curl -s --noproxy '*' http://127.0.0.1:14875/ |"
            " grep -q '\"workers_up\":4' && exit 0; sleep 0.1; done; exit 1"
        )
        == 0,
        "health 4 up",
    )
    check(
        sh(
            "("
            + PY
            + " send --port 14874 --procs 16 --reqs 40 --batch 250 --prefix k"
            " --delay-ms 20 > /tmp/colw_ksend.json &) ; sleep 2; kill -9 $(pgrep -P"
            " $(cat /tmp/colw_kill.pid) | head -1)"
        )
        == 0,
        "COL-605 kill -9 a worker",
    )
    check(
        sh(
            "for i in $(seq 600); do test -s /tmp/colw_ksend.json && exit 0; sleep 0.1;"
            " done; exit 1"
        )
        == 0,
        "COL-605 senders finish",
    )
    check(
        sh(
            "for i in $(seq 100); do curl -s --noproxy '*' http://127.0.0.1:14875/ |"
            " grep -q '\"workers_up\":4' && exit 0; sleep 0.1; done; exit 1"
        )
        == 0,
        "COL-605 worker restarted (4 up again)",
    )
    check(
        sh("curl -s --noproxy '*' http://127.0.0.1:14875/ | grep -q '\"restarts\":1'")
        == 0,
        "COL-605 one restart reported",
    )
    check(
        sh(
            "kill -TERM $(cat /tmp/colw_kill.pid); for i in $(seq 300); do kill -0"
            " $(cat /tmp/colw_kill.pid) 2>/dev/null || exit 0; sleep 0.1; done; exit 1"
        )
        == 0,
        "kill run exits",
    )
    check(
        sh(
            PY
            + " count /tmp/colw_kill.jsonl.worker-0 /tmp/colw_kill.jsonl.worker-1"
            " /tmp/colw_kill.jsonl.worker-2 /tmp/colw_kill.jsonl.worker-3 >"
            " /tmp/colw_kcount.json"
        )
        == 0,
        "count kill",
    )
    cnt = read_text("/tmp/colw_kcount.json")
    var want = 16 * 40 * 250
    # acked data of the killed worker that was still in its exporter queue is lost; everything else lands
    check(
        num(cnt, "unique") >= want - 2500 and num(cnt, "unique") <= want,
        "COL-605 landed "
        + String(num(cnt, "unique"))
        + " of "
        + String(want)
        + " (loss bounded by one worker's in-flight data): "
        + cnt,
    )
    check(
        find_at(read_text("/tmp/colw_kill.log"), "restarting") >= 0,
        "COL-605 restart logged",
    )

    # COL-606: a port held by a non-reuseport socket: one error, non-zero exit, no restart loop
    check(
        sh(
            '(pixi run python3 -c "import'
            " socket,time;s=socket.socket();s.bind(('127.0.0.1',14876));s.listen();time.sleep(30)\""
            " & echo $! > /tmp/colw_blk.pid); sleep 1"
        )
        == 0,
        "blocker",
    )
    write("/tmp/colw_port.yaml", cfg("3", False, "/tmp/colw_port.jsonl", 14876, 14877))
    var rc = sh(BIN + " --config /tmp/colw_port.yaml > /tmp/colw_port.log 2>&1")
    _ = sh(
        "kill $(cat /tmp/colw_blk.pid) 2>/dev/null; pkill -x python3 2>/dev/null; true"
    )
    var plog = read_text("/tmp/colw_port.log")
    check(rc != 0, "COL-606 non-zero exit on port in use: " + plog)
    check(
        sh("test $(grep -c 'failed to start' /tmp/colw_port.log) -eq 1") == 0,
        "COL-606 reported once: " + plog,
    )
    check(find_at(plog, "14876") >= 0, "COL-606 names the port: " + plog)
    check(
        sh(
            "for i in $(seq 300); do pgrep -f colw_port[.]yaml > /dev/null || exit 0;"
            " sleep 0.1; done; exit 1"
        )
        == 0,
        (
            "COL-606 no worker left (this run's own processes only; strict, polled up"
            " to 30 s)"
        ),
    )

    # COL-607: testdata only in worker 0, --exit-when-done ends the group with status 0
    var t = (
        "receivers:\n  testdata:\n    logs: 7\n    records_per_batch: 7\nexporters:\n "
        " file:\n    path: /tmp/colw_td.jsonl\nservice:\n  pipelines:\n    logs:\n     "
        " receivers: [testdata]\n      exporters: [file]\n"
    )
    write("/tmp/colw_td.yaml", t)
    check(
        sh(
            BIN
            + " --config /tmp/colw_td.yaml --workers 3 --exit-when-done >"
            " /tmp/colw_td.log 2>&1"
        )
        == 0,
        "COL-607 exit status 0: " + read_text("/tmp/colw_td.log"),
    )
    check(
        sh(
            "cat /tmp/colw_td.jsonl.worker-* | grep -o severityNumber | wc -l | grep -q"
            " '^7$' || cat /tmp/colw_td.jsonl.worker-* | grep -o timeUnixNano | wc -l |"
            " grep -q '^7$'"
        )
        == 0,
        "COL-607 testdata emitted once, not per worker",
    )
    check(
        sh(
            "test -f /tmp/colw_td.jsonl.worker-0 && ! test -f"
            " /tmp/colw_td.jsonl.worker-1"
        )
        == 0,
        "COL-607 only worker 0 produced output",
    )
    _ = sh("rm -f /tmp/colw_*")
    print("ok: test_collector_workers")
