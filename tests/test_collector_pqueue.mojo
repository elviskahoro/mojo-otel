"""COL-700..COL-709: persistent sending queue (`sending_queue.storage` +
`file_storage`). Process tests with the built binary (MOJO_OTELCOL_BIN):

COL-700 batches the exporter could not deliver are on disk, survive kill -9
and are replayed in order after restart; COL-701 kill -9 in the middle of the
replay: at-least-once, nothing lost, duplicates bounded by the in-flight
batch; COL-702 a torn tail record is ignored and truncated; COL-703 a corrupt
record is skipped, the others replay; COL-704 `max_bytes` bounds the disk and
refuses (client sees 503) beyond it; COL-705 `queue_size` refuses beyond it;
COL-706 with workers > 1 each worker has its own `worker-<i>` directory;
COL-707 SIGTERM with an unreachable exporter persists instead of dropping;
COL-709 gzip/zstd exporter paths replay from the queue; COL-708 config validation (storage must name a file_storage extension in
service.extensions). Ports 14900-14909."""

from std.sys import CompilationTarget
from tests.pyref.colproc import collector_cmd, signal_collector, use_binary
from tests.pyref.harness import check, read_text, sh, sleep_ms

comptime D = "/tmp/col_pq"
comptime PY = ".pixi/envs/default/bin/python3 tests/pyref/"


def cfg(rx: Int, sink: Int, extra_q: String, ext_extra: String, workers: Int) -> String:
    var s = (
        "receivers:\n  otlp:\n    protocols:\n      http:\n        endpoint: 127.0.0.1:"
        + String(rx)
        + "\n"
    )
    s += (
        "exporters:\n  otlphttp:\n    endpoint: http://127.0.0.1:" + String(sink) + "\n"
    )
    s += (
        "    retry_on_failure:\n      initial_interval: 50ms\n      max_interval:"
        " 100ms\n      max_elapsed_time: 1h\n"
    )
    s += "    sending_queue:\n      storage: file_storage/q\n" + extra_q
    s += (
        "extensions:\n  file_storage/q:\n    directory: "
        + D
        + "/store\n    create_directory: true\n"
        + ext_extra
    )
    s += "service:\n"
    if workers > 1:
        s += "  workers: " + String(workers) + "\n"
    s += (
        "  extensions: [file_storage/q]\n  pipelines:\n    logs:\n      receivers:"
        " [otlp]\n      exporters: [otlphttp]\n"
    )
    return s


def write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def start(c: String, tag: String) raises:
    check(
        sh(collector_cmd(c, D + "/" + tag + ".log", D + "/" + tag + ".pid")) == 0,
        "start " + tag,
    )
    for _i in range(100):
        if (
            sh(
                "curl -s -o /dev/null --noproxy '*' -X POST -d ''"
                " http://127.0.0.1:14900/v1/logs"
            )
            == 0
        ):
            return
        sleep_ms(100)
    raise Error("collector " + tag + " did not listen")


def kill9(tag: String):
    _ = sh("kill -9 $(cat " + D + "/" + tag + ".pid) 2>/dev/null")
    sleep_ms(300)


def sink(delay: Int) raises:
    _ = sh("kill $(cat " + D + "/sink.pid) 2>/dev/null")
    sleep_ms(300)
    check(
        sh(
            PY
            + "pq_sink.py 14901 "
            + D
            + "/out.txt "
            + D
            + "/fail "
            + String(delay)
            + " > "
            + D
            + "/sink.log 2>&1 & echo $! > "
            + D
            + "/sink.pid"
        )
        == 0,
        "sink",
    )
    for _i in range(100):
        if sh("curl -s -o /dev/null --noproxy '*' http://127.0.0.1:14901/") == 0:
            return
        sleep_ms(100)


def wait_lines(n: Int, secs: Int) -> Bool:
    for _i in range(secs * 10):
        if (
            sh("test $(cat " + D + "/out.txt 2>/dev/null | wc -l) -ge " + String(n))
            == 0
        ):
            return True
        sleep_ms(100)
    return False


def reset() raises:
    _ = sh(
        "kill $(cat " + D + "/sink.pid) 2>/dev/null; rm -rf " + D + "; mkdir -p " + D
    )
    _ = sh("touch " + D + "/fail")


def main() raises:
    check(use_binary(), "COL-700 needs MOJO_OTELCOL_BIN (the built binary)")
    var c = D + "/c.yaml"

    # ---- COL-700 / COL-701: persist, kill -9, replay, kill -9 mid-replay ----
    reset()
    write(c, cfg(14900, 14901, "", "", 1))
    sink(0)
    start(c, "a")
    check(
        sh('test "$(' + PY + "pq_client.py 14900 0 40)\" = 'ok=40 fail=0'") == 0,
        "COL-700 clients accepted",
    )
    check(
        sh("test -s " + D + "/store/otlphttp.queue") == 0, "COL-700 queue file on disk"
    )
    kill9("a")
    _ = sh("rm -f " + D + "/fail")
    sink(40)
    write(c, cfg(14900, 14901, "", "", 1))
    start(c, "b")
    check(wait_lines(8, 20), "COL-701 replay started")
    kill9("b")
    start(c, "c")
    check(wait_lines(40, 60), "COL-701 replay finished")
    sleep_ms(500)
    check(
        sh(PY + "pq_check.py " + D + "/out.txt 40 2") == 0,
        "COL-701 at-least-once, bounded duplicates",
    )
    # order of first appearances is the enqueue order
    check(sh("awk '!s[$0]++' " + D + "/out.txt | sort -c") == 0, "COL-700 replay order")
    check(
        sh("test ! -s " + D + "/store/otlphttp.queue") == 0,
        "COL-700 queue compacted after acks",
    )
    _ = signal_collector(c, D + "/c.pid", "TERM")

    # ---- COL-702 torn tail, COL-703 corrupt record ----
    reset()
    write(c, cfg(14900, 14901, "", "", 1))
    sink(0)
    start(c, "a")
    _ = sh(PY + "pq_client.py 14900 0 20 > /dev/null")
    kill9("a")
    _ = sh(
        "printf 'LQTO\\001\\002\\003' >> " + D + "/store/otlphttp.queue"
    )  # torn record header
    _ = sh(
        "sz=$(wc -c < "
        + D
        + "/store/otlphttp.queue | tr -d ' '); r=$(( (sz - 7) / 20 )); printf '\\377' |"
        " dd of="
        + D
        + "/store/otlphttp.queue bs=1 seek=$((r * 5 + 25)) conv=notrunc 2>/dev/null"
    )
    _ = sh("rm -f " + D + "/fail")
    start(c, "b")
    check(wait_lines(19, 30), "COL-702/703 replay")
    sleep_ms(500)
    check(
        sh(PY + "pq_check.py " + D + "/out.txt 20 0 1") == 0,
        "COL-703 exactly the corrupt record is lost",
    )
    check(
        sh("test $(wc -l < " + D + "/out.txt) -eq 19") == 0, "COL-702 torn tail ignored"
    )
    _ = signal_collector(c, D + "/b.pid", "TERM")

    # ---- COL-704 max_bytes, COL-705 queue_size ----
    reset()
    write(c, cfg(14900, 14901, "", "    max_bytes: 1000\n", 1))
    sink(0)
    start(c, "a")
    check(
        sh(
            'out="$('
            + PY
            + 'pq_client.py 14900 0 40)"; echo $out; case "$out" in ok=0*|*fail=0) exit'
            " 1;; esac"
        )
        == 0,
        "COL-704 some refused",
    )
    check(
        sh("test $(wc -c < " + D + "/store/otlphttp.queue | tr -d ' ') -le 1000") == 0,
        "COL-704 disk bounded",
    )
    _ = signal_collector(c, D + "/a.pid", "TERM")
    reset()
    write(c, cfg(14900, 14901, "      queue_size: 5\n", "", 1))
    sink(0)
    start(c, "a")
    check(
        sh('test "$(' + PY + "pq_client.py 14900 0 12)\" = 'ok=5 fail=7'") == 0,
        "COL-705 refused beyond queue_size",
    )
    _ = sh("rm -f " + D + "/fail")
    check(wait_lines(5, 20), "COL-705 queued delivered")
    _ = signal_collector(c, D + "/a.pid", "TERM")

    # ---- COL-707 SIGTERM persists ----
    reset()
    write(c, cfg(14900, 14901, "", "", 1))
    sink(0)
    start(c, "a")
    _ = sh(PY + "pq_client.py 14900 0 10 > /dev/null")
    _ = signal_collector(c, D + "/a.pid", "TERM")
    sleep_ms(1500)
    check(
        sh("test -s " + D + "/store/otlphttp.queue") == 0,
        "COL-707 queue persisted on shutdown",
    )
    _ = sh("rm -f " + D + "/fail")
    start(c, "b")
    check(wait_lines(10, 30), "COL-707 replayed after restart")
    _ = signal_collector(c, D + "/b.pid", "TERM")

    comptime if CompilationTarget.is_macos():
        print("SKIP COL-706: --workers is Linux-only")
    else:
        # ---- COL-706 workers ----
        reset()
        write(c, cfg(14900, 14901, "", "", 2))
        sink(0)
        start(c, "a")
        _ = sh(PY + "pq_client.py 14900 0 30 > /dev/null")
        check(
            sh("test -d " + D + "/store/worker-0 && test -d " + D + "/store/worker-1")
            == 0,
            "COL-706 per-worker directories",
        )
        _ = signal_collector(c, D + "/a.pid", "TERM")
        sleep_ms(1500)
        _ = sh("rm -f " + D + "/fail")
        start(c, "b")
        check(wait_lines(30, 40), "COL-706 workers replay own queues")
        check(
            sh(PY + "pq_check.py " + D + "/out.txt 30 0") == 0,
            "COL-706 no loss, no duplicates",
        )
        _ = signal_collector(c, D + "/b.pid", "TERM")

    # ---- COL-709 compressed export paths replay from the queue ----
    reset()  # gzip (otlphttp)
    write(
        c,
        cfg(14900, 14901, "", "", 1).replace(
            "    retry_on_failure:", "    compression: gzip\n    retry_on_failure:"
        ),
    )
    sink(0)
    start(c, "a")
    _ = sh(PY + "pq_client.py 14900 0 15 > /dev/null")
    kill9("a")
    _ = sh("rm -f " + D + "/fail")
    start(c, "b")
    check(wait_lines(15, 30), "COL-709 gzip replay")
    check(sh(PY + "pq_check.py " + D + "/out.txt 15 0") == 0, "COL-709 gzip exact")
    _ = signal_collector(c, D + "/b.pid", "TERM")
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    for comp in [
        "zstd",
        "gzip",
    ]:  # otelarrow exporter, real receiver comes up after the data was queued
        reset()
        _ = sh("rm -f /tmp/col9_real.jsonl")
        var oa = cfg(14900, 14901, "", "", 1)
        oa = oa.replace(
            "  otlphttp:\n    endpoint: http://127.0.0.1:14901\n",
            "  otelarrow:\n    endpoint: 127.0.0.1:14950\n    tls:\n      insecure:"
            " true\n    compression: "
            + comp
            + "\n    arrow:\n      max_stream_lifetime: 5s\n",
        )
        oa = oa.replace("exporters: [otlphttp]", "exporters: [otelarrow]")
        write(c, oa)
        start(c, "a")
        _ = sh(PY + "pq_client.py 14900 0 12 > /dev/null")
        kill9("a")
        check(
            sh("test -s " + D + "/store/otelarrow.queue") == 0,
            "COL-709 otelarrow queue persisted",
        )
        check(
            sh(
                "build/otelcol/otelcol-contrib --config"
                " tests/pyref/otelcol_col9.yaml > "
                + D
                + "/real.log 2>&1 & echo $! > "
                + D
                + "/real.pid"
            )
            == 0,
            "real",
        )
        sleep_ms(3000)
        start(c, "b")
        var got = False
        for _i in range(300):
            if (
                sh(
                    "test $(grep -o 'msg-0' /tmp/col9_real.jsonl 2>/dev/null | wc -l)"
                    " -ge 12"
                )
                == 0
            ):
                got = True
                break
            sleep_ms(100)
        _ = sh("kill $(cat " + D + "/real.pid) 2>/dev/null")
        _ = signal_collector(c, D + "/b.pid", "TERM")
        check(got, "COL-709 otelarrow " + comp + " replay reached the real receiver")
    _ = sh("rm -f /tmp/col9_real.jsonl")

    # ---- COL-708 validation ----
    write(
        c, cfg(14900, 14901, "", "", 1).replace("  extensions: [file_storage/q]\n", "")
    )
    check(
        sh(
            "$MOJO_OTELCOL_BIN validate --config "
            + c
            + " > "
            + D
            + "/v.log 2>&1; test $? -ne 0"
        )
        == 0,
        "COL-708 storage extension must be in service.extensions",
    )
    _ = sh("kill $(cat " + D + "/sink.pid) 2>/dev/null")
    print("COL-700..708 ok")
