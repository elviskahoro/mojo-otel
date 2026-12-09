"""COL-1000..COL-1009: `testdata` file input. COL-1000 JSON lines and plain
bodies round trip through the file exporter byte for byte; COL-1001 protobuf
single and length-delimited files; COL-1002 glob + loop N; COL-1003
timestamps: rewrite_now; COL-1004 config errors; COL-1005 the REAL collector's
`otlpjsonfile` receiver and ours produce the same file-exporter output
(MOJO_OTELCOL_BIN is used by tests/pyref/td_diff.py)."""

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.pipeline import Collector
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from mojo_otel.collector.util import find_at
from tests.pyref.harness import check, read_text, sh

comptime W = "/tmp/col_td_files"


def lines(text: String) -> List[String]:
    var out = List[String]()
    for l in text.split("\n"):
        var s = String(l)
        if s.byte_length() > 0:
            out.append(s)
    return out^


def run_cfg(receiver: String, signal: String, outp: String) raises:
    var cfg = parse_config(
        "receivers:\n  testdata:\n"
        + receiver
        + "\nexporters:\n  file:\n    path: "
        + outp
        + "\nservice:\n  pipelines:\n    "
        + signal
        + ":\n      receivers: [testdata]\n      exporters: [file]\n"
    )
    check(len(cfg.errors) == 0, cfg.error_text())
    var c = Collector.build(cfg)
    c.run(-1, True)


def count_substr(s: String, p: String) -> Int:
    var n = 0
    var i = 0
    while True:
        var k = find_at(s, p, i)
        if k < 0:
            return n
        n += 1
        i = k + 1


def logs_pb() -> List[UInt8]:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("pbsvc")))
    var g = LogGroup(res, Scope("t", "1"))
    for i in range(3):
        var r = LogRecord("pb line " + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        g.records.append(r^)
    var gs = List[LogGroup]()
    gs.append(g^)
    return encode_logs_request(gs)


def main() raises:
    _ = sh("rm -rf " + W + " && mkdir -p " + W)
    # a source file written by our own file exporter (generator mode still works)
    run_cfg(
        "    logs: 7\n    traces: 3\n    metrics: 2\n    records_per_batch: 3",
        "logs",
        W + "/g_logs.jsonl",
    )
    var gl = read_text(W + "/g_logs.jsonl")
    check(len(lines(gl)) == 3, "generator batches (3+3+1): " + String(len(lines(gl))))

    # COL-1000 JSON lines round trip, signal auto-detected from the keys
    run_cfg(
        "    path: " + W + "/g_logs.jsonl\n    interval: 1ms", "logs", W + "/o1.jsonl"
    )
    check(read_text(W + "/o1.jsonl") == gl, "COL-1000 JSON-lines round trip")
    # a plain pretty-printed body
    with open(W + "/body.json", "w") as f:
        f.write(
            '{\n "resourceLogs": [{\n  "resource": {"attributes": [{"key":'
            ' "service.name", "value": {"stringValue": "p"}}]},\n  "scopeLogs":'
            ' [{"logRecords": [{"timeUnixNano": "5", "body": {"stringValue":'
            ' "pretty"}}]}]\n }]\n}\n'
        )
    run_cfg("    path: " + W + "/body.json", "logs", W + "/o2.jsonl")
    check(
        count_substr(read_text(W + "/o2.jsonl"), '"stringValue":"pretty"') == 1,
        "COL-1000 pretty body",
    )

    # COL-1001 protobuf: one request per file, and a delimited stream
    var pb = logs_pb()
    with open(W + "/one.pb", "w") as f:
        f.write_bytes(pb)
    var stream = List[UInt8]()
    for _k in range(2):
        stream.append(UInt8(len(pb)))  # < 128
        for b in pb:
            stream.append(b)
    check(len(pb) < 128, "pb small")
    with open(W + "/two.pbd", "w") as f:
        f.write_bytes(stream)
    run_cfg("    path: " + W + "/one.pb\n    signal: logs", "logs", W + "/o3.jsonl")
    check(
        count_substr(read_text(W + "/o3.jsonl"), "pb line") == 3, "COL-1001 single pb"
    )
    run_cfg("    path: " + W + "/two.pbd\n    signal: logs", "logs", W + "/o4.jsonl")
    check(
        count_substr(read_text(W + "/o4.jsonl"), "pb line 2") == 2,
        "COL-1001 delimited pb",
    )

    # COL-1002 glob, loop
    run_cfg(
        '    paths: ["'
        + W
        + '/*.pb", "'
        + W
        + '/*.pbd"]\n    signal: logs\n    loop: 3',
        "logs",
        W + "/o5.jsonl",
    )
    check(
        count_substr(read_text(W + "/o5.jsonl"), "pb line 0") == 9,
        "COL-1002 glob + loop 3 (3 requests x 3)",
    )

    # COL-1003 rewrite_now
    run_cfg(
        "    path: " + W + "/one.pb\n    signal: logs\n    timestamps: rewrite_now",
        "logs",
        W + "/o6.jsonl",
    )
    var o6 = read_text(W + "/o6.jsonl")
    check(
        find_at(o6, '"timeUnixNano":"17') >= 0
        and find_at(o6, "1700000000000000000") < 0,
        "COL-1003 rewritten: " + o6,
    )

    # COL-1004 config and input errors
    var bads = List[String]()
    bads.append("    path: " + W + "/one.pb")  # pb without signal
    bads.append("    path: " + W + "/none*.jsonl")  # no match
    bads.append("    path: " + W + "/one.pb\n    signal: logs\n    loop: 0")
    bads.append("    path: " + W + "/one.pb\n    signal: nope")
    bads.append("    path: " + W + "/one.pb\n    logs: 3\n    signal: logs")
    for bi in range(len(bads)):
        var bad = bads[bi]
        var raised = False
        try:
            run_cfg(bad, "logs", W + "/ob.jsonl")
        except e:
            raised = True
        check(raised, "COL-1004 must fail: " + bad)

    # COL-1005 real collector
    if sh('test -n "$MOJO_OTELCOL_BIN"') == 0:
        check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
        var rc = sh("python3 -I tests/pyref/td_diff.py " + W + "/real")
        check(rc == 0, "COL-1005 real otlpjsonfile vs testdata files differ")
    print("COL-1000..1005 ok")
