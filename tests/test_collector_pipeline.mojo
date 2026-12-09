"""COL-110..COL-139: pipeline execution: fan-out, failure isolation, queue and
retry, backpressure accounting, graceful shutdown, testdata -> file e2e."""

from mojo_otel.collector.config import Kind, parse_config
from mojo_otel.collector.pipeline import Collector
from mojo_otel.collector.receivers import _gen_logs
from mojo_otel.collector.util import find_at, split_on
from tests.pyref.harness import check, read_text, sh


def build(text: String) raises -> Collector:
    var cfg = parse_config(text)
    check(len(cfg.errors) == 0, "config: " + cfg.error_text())
    return Collector.build(cfg)


def stat(c: Collector, kind: Int, id: String) -> Int:
    for i in range(len(c.engine.metrics.stats)):
        if (
            c.engine.metrics.stats[i].kind == kind
            and c.engine.metrics.stats[i].id == id
        ):
            return i
    return -1


def main() raises:
    # ---- COL-110/111/112: fan-out, isolation, retry accounting, e2e file ----
    _ = sh("rm -f /tmp/col_pl_out.jsonl")
    var c = build(
        """
receivers:
  testdata:
    logs: 10
    traces: 4
    metrics: 3
    records_per_batch: 5
processors:
  batch:
    send_batch_size: 100
    timeout: 1h
exporters:
  file:
    path: /tmp/col_pl_out.jsonl
  clickhouse:
    endpoint: http://127.0.0.1:9
    retry_on_failure:
      initial_interval: 1ms
      max_elapsed_time: 5ms
  debug:
    verbosity: detailed
service:
  pipelines:
    logs:
      receivers: [testdata]
      processors: [batch]
      exporters: [file, clickhouse, debug]
    traces:
      receivers: [testdata]
      exporters: [file, clickhouse]
    metrics:
      receivers: [testdata]
      exporters: [file]
"""
    )
    c.run(-1, True)
    var f = stat(c, Kind.EXPORTER, "file")
    var ch = stat(c, Kind.EXPORTER, "clickhouse")
    var dbg = stat(c, Kind.EXPORTER, "debug")
    check(
        c.engine.metrics.stats[f].sent == 17 and c.engine.metrics.stats[f].failed == 0,
        "COL-110 file exporter got everything: " + c.engine.metrics.dump(),
    )
    check(c.engine.metrics.stats[dbg].sent == 10, "COL-110 debug got the logs")
    check(
        c.engine.metrics.stats[ch].sent == 0
        and c.engine.metrics.stats[ch].failed == 14
        and c.engine.metrics.stats[ch].refused == 0,
        "COL-111 failing exporter is isolated and accounted: "
        + c.engine.metrics.dump(),
    )
    var rx = stat(c, Kind.RECEIVER, "testdata")
    check(
        c.engine.metrics.stats[rx].accepted == 17
        and c.engine.metrics.stats[rx].refused == 0,
        "COL-112 receiver accepted all",
    )
    var lines = split_on(read_text("/tmp/col_pl_out.jsonl"), 10)
    var nonempty = 0
    var saw_logs = False
    var saw_spans = False
    var saw_metrics = False
    for l in lines:
        if l.byte_length() == 0:
            continue
        nonempty += 1
        if (
            find_at(
                l,
                '{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"testdata"}}]}',
            )
            == 0
        ):
            saw_logs = True
            check(
                find_at(l, '"body":{"stringValue":"testdata log 0"}') > 0
                and find_at(l, '"timeUnixNano":"1700000000000000000"') > 0,
                "COL-113 log record JSON",
            )
        if find_at(l, '{"resourceSpans":[') == 0:
            saw_spans = True
        if find_at(l, '{"resourceMetrics":[') == 0:
            saw_metrics = True
    check(
        saw_logs and saw_spans and saw_metrics,
        "COL-113 one OTLP/JSON request per line per signal",
    )
    # logs batched: 2 batches of 5 absorbed into ONE line at shutdown; spans 1 line (4 spans in one go? 4 < 5 -> 1); metrics 1
    check(
        nonempty == 3,
        "COL-113 batch processor merged logs into one request, got lines: "
        + String(nonempty),
    )
    print("COL-110 ok")

    # ---- COL-120: queue full -> refused counters + backpressure to receiver ----
    var q = build(
        """
receivers:
  testdata:
    logs: 1
exporters:
  clickhouse:
    endpoint: http://127.0.0.1:9
    sending_queue:
      queue_size: 1
    retry_on_failure:
      initial_interval: 1h
service:
  pipelines:
    logs:
      receivers: [testdata]
      exporters: [clickhouse]
"""
    )
    var qi = stat(q, Kind.EXPORTER, "clickhouse")
    var r1 = q.engine.dispatch(0, _gen_logs(0, 3), 0)
    check(r1[0], "COL-120 first batch accepted into the queue")
    var r2 = q.engine.dispatch(0, _gen_logs(3, 2), 1)
    check(
        not r2[0] and find_at(r2[1], "queues full") >= 0,
        "COL-120 queue full refuses: " + r2[1],
    )
    check(
        q.engine.metrics.stats[qi].accepted == 3
        and q.engine.metrics.stats[qi].refused == 2
        and q.engine.metrics.stats[qi].queued == 1,
        "COL-121 refused counters: " + q.engine.metrics.dump(),
    )
    var qr = stat(q, Kind.RECEIVER, "testdata")
    check(
        q.engine.metrics.stats[qr].accepted == 3
        and q.engine.metrics.stats[qr].refused == 2,
        "COL-121 receiver counters",
    )
    q.shutdown()
    check(
        q.engine.metrics.stats[qi].failed == 3
        and q.engine.metrics.stats[qi].queued == 0,
        "COL-122 shutdown drains the queue and accounts the failure",
    )
    print("COL-120 ok")

    # ---- COL-130: processor refusal (memory_limiter) is backpressure ----
    var m = build(
        """
receivers:
  testdata:
processors:
  memory_limiter:
    limit_mib: 2
    spike_limit_mib: 1
exporters:
  nop:
service:
  pipelines:
    logs:
      receivers: [testdata]
      processors: [memory_limiter]
      exporters: [nop]
"""
    )
    var mr = m.engine.dispatch(0, _gen_logs(0, 4), 0)
    check(
        not mr[0] and find_at(mr[1], "high memory usage") >= 0,
        "COL-130 refused: " + mr[1],
    )
    var mp = stat(m, Kind.PROCESSOR, "memory_limiter")
    var mx = stat(m, Kind.EXPORTER, "nop")
    check(
        m.engine.metrics.stats[mp].refused == 4
        and m.engine.metrics.stats[mx].accepted == 0,
        "COL-130 refused counted, nothing exported",
    )
    print("COL-130 ok")

    # ---- COL-131: timers: batch timeout fires from tick() ----
    _ = sh("rm -f /tmp/col_pl_t.jsonl")
    var t = build(
        """
receivers:
  testdata:
processors:
  batch:
    timeout: 20ms
exporters:
  file:
    path: /tmp/col_pl_t.jsonl
service:
  pipelines:
    logs:
      receivers: [testdata]
      processors: [batch]
      exporters: [file]
"""
    )
    var tr = t.engine.dispatch(0, _gen_logs(0, 2), 1000)
    check(tr[0] and t.next_deadline() == 1020, "COL-131 deadline armed")
    t.tick(1019)
    check(
        t.engine.metrics.stats[stat(t, Kind.EXPORTER, "file")].sent == 0,
        "COL-131 not early",
    )
    t.tick(1020)
    check(
        t.engine.metrics.stats[stat(t, Kind.EXPORTER, "file")].sent == 2
        and t.next_deadline() == -1,
        "COL-131 fires",
    )
    print("COL-131 ok")
