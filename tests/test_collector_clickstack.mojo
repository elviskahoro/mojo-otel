"""COL-170: ClickStack-like pipeline: OTLP/HTTP in -> memory_limiter ->
transform (the full real ClickStack transform blocks: JSON body parsing, severity extraction, session id)
-> batch -> clickhouse exporter into a real ClickHouse; rows read back with
SELECT. COL-171: graceful SIGTERM drains the 5s batch timer into ClickHouse."""

from mojo_otel.collector.receivers import _gen_metrics
from mojo_otel.collector.util import setenv
from mojo_otel.http.client import post
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.otlp.proto_metrics import encode_metrics_request
from mojo_otel.otlp.proto_traces import encode_traces_request
from mojo_otel.sdk.trace import Span as TSpan, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.ch_harness import CH_HTTP, start_clickhouse, stop_clickhouse
from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    wait_health,
)
from tests.pyref.harness import check, read_text, sh, sleep_ms


def query(sql: String) raises -> String:
    var q = sql
    with open("/tmp/col_cs_q.sql", "w") as f:
        f.write(q + " FORMAT TSVRaw")
    check(
        sh(
            "curl -s --noproxy '*' --data-binary @/tmp/col_cs_q.sql 'http://127.0.0.1:"
            + String(CH_HTTP)
            + "/' > /tmp/col_cs_q.out"
        )
        == 0,
        "curl",
    )
    return String(read_text("/tmp/col_cs_q.out").strip())


def rec(body: String, sev: Int, text: String) -> LogRecord:
    var r = LogRecord(body, sev)
    r.severity_text = text
    r.time_unix_nano = UInt64(1_700_000_000_000_000_000)
    return r^


def main() raises:
    start_clickhouse()
    setenv("CH_ENDPOINT", "http://127.0.0.1:" + String(CH_HTTP))
    var err = String("")
    var cfg = String("tests/pyref/clickstack_like.yaml")
    check(sh(collector_cmd(cfg, "/tmp/col_cs.log", "/tmp/col_cs.pid")) == 0, "start")
    var ok = wait_health(14552)
    if not ok:
        _ = signal_collector(cfg, "/tmp/col_cs.pid", "TERM")
        _ = sh("tail -20 /tmp/col_cs.log")
        stop_clickhouse()
    check(ok, "collector did not start")
    try:
        var res = Resource()
        res.attributes.append(KeyValue("service.name", AnyValue("shop")))
        res.attributes.append(KeyValue("rum.sessionId", AnyValue("sess-9")))
        var g = LogGroup(res, Scope("app", "1"))
        g.records.append(rec("ERROR: db down", 0, ""))
        g.records.append(rec("just some text", 0, ""))
        g.records.append(rec("x", 13, ""))
        var lvl = rec("y", 0, "")
        lvl.attributes.append(KeyValue("level", AnyValue("WARN")))
        g.records.append(lvl^)
        g.records.append(rec("z", 17, "ERROR"))
        g.records.append(rec('{"level":"warn","user":{"id":5}}', 0, ""))
        var gs = List[LogGroup]()
        gs.append(g^)
        var body = encode_logs_request(gs)
        var r = post(
            "http://127.0.0.1:14550/v1/logs",
            Span(body),
            "application/x-protobuf",
            compression="gzip",
        )
        check(r.status == 200, "logs status " + String(r.status))
        var sg = SpanGroup(res, Scope("app", "1"))
        var sp = TSpan(
            "GET /", List[UInt8](length=16, fill=7), List[UInt8](length=8, fill=8)
        )
        sp.start_time_unix_nano = UInt64(1_700_000_000_000_000_000)
        sp.end_time_unix_nano = UInt64(1_700_000_000_000_000_500)
        sg.spans.append(sp^)
        var sgs = List[SpanGroup]()
        sgs.append(sg^)
        var tb = encode_traces_request(sgs)
        r = post("http://127.0.0.1:14550/v1/traces", Span(tb), "application/x-protobuf")
        check(r.status == 200, "traces status " + String(r.status))
        var mb = encode_metrics_request(_gen_metrics(0, 2).metrics)
        r = post(
            "http://127.0.0.1:14550/v1/metrics", Span(mb), "application/x-protobuf"
        )
        check(r.status == 200, "metrics status " + String(r.status))
        # the 5s batch timer has not fired: nothing in ClickHouse yet
        check(
            query("SELECT count() FROM system.tables WHERE database='clickstack'")
            == "0",
            "COL-171 nothing written before the batch timeout / shutdown",
        )
    except e:
        err = String(e)
    _ = signal_collector(cfg, "/tmp/col_cs.pid", "TERM")
    var gone = False
    for _i in range(200):
        if not collector_alive(cfg, "/tmp/col_cs.pid"):
            gone = True
            break
        sleep_ms(100)
    try:
        check(err == "", err)
        check(gone, "collector did not exit on SIGTERM")
        var logs = query(
            "SELECT Body, SeverityText, SeverityNumber, LogAttributes['session.id'],"
            " ServiceName FROM clickstack.otel_logs ORDER BY Body"
        )
        var want = String(
            "ERROR: db"
            " down\terror\t17\tsess-9\tshop\nx\twarn\t13\tsess-9\tshop\ny\twarn\t13\tsess-9\tshop\nz\terror\t17\tsess-9\tshop\njust"
            " some text\tinfo\t9\tsess-9\tshop"
        )
        # ORDER BY Body is byte order: uppercase 'E' < 'j' < 'x' ...
        var wantsorted = String(
            "ERROR: db down\terror\t17\tsess-9\tshop\njust some"
            ' text\tinfo\t9\tsess-9\tshop\nx\twarn\t13\tsess-9\tshop\ny\twarn\t13\tsess-9\tshop\nz\terror\t17\tsess-9\tshop\n{"level":"warn","user":{"id":5}}\twarn\t13\tsess-9\tshop'
        )
        check(logs == wantsorted, "COL-170 log rows: [" + logs + "]")
        var js = query(
            "SELECT LogAttributes['level'], LogAttributes['user.id'] FROM"
            " clickstack.otel_logs WHERE Body LIKE '{%'"
        )
        check(
            js == "warn\t5",
            "COL-2xx JSON body parsed and flattened into LogAttributes: [" + js + "]",
        )
        var spans = query(
            "SELECT SpanName, SpanAttributes['session.id'], ServiceName FROM"
            " clickstack.otel_traces"
        )
        check(
            spans == "GET /\tsess-9\tshop",
            "COL-170 span row with session.id: [" + spans + "]",
        )
        check(
            query("SELECT count() FROM clickstack.otel_metrics_gauge") == "2",
            "COL-170 gauge rows",
        )
        print("COL-170 ok")
        print("COL-171 ok")
    except e:
        stop_clickhouse()
        raise e^
    stop_clickhouse()
