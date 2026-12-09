"""FUZZ-100..109: in-process mutation fuzzing of every decoder that sees network
bytes. Valid corpora (OTAP logs/traces/metrics Arrow batches, OTLP protobuf,
OTLP JSON) are mutated (bit flips, byte sets, truncation, insertion, length
fields forced to 0/0x7FFFFFFF/0xFFFFFFFF, chunk duplication) and decoded; a
decoder may raise but must never crash (a crash aborts this process) or hang.
Also: random bytes, HPACK blocks, gzip/zstd garbage, deeply nested AnyValue
(protobuf and JSON).

Env: FUZZ_ITERS (default 400 per target), FUZZ_SEED (default 1), FUZZ_ONLY=<target>.
A crash prints the last `iter` line: rerun with FUZZ_ONLY and FUZZ_SEED."""

from std.os import getenv

from mojo_otel.collector.otlp_json_in import (
    decode_logs_json,
    decode_metrics_json,
    decode_traces_json,
)
from mojo_otel.h2.hpack import HpackDecoder
from mojo_otel.otap.decode import (
    OtapDecodeState,
    decode_logs,
    decode_metrics,
    decode_traces,
)
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.otlp.proto_logs import decode_logs_request, encode_logs_request
from mojo_otel.otlp.proto_metrics import decode_metrics_request, encode_metrics_request
from mojo_otel.otlp.proto_traces import decode_traces_request, encode_traces_request
from mojo_otel.proto.arrow import ArrowPayload, BatchArrowRecords
from mojo_otel.sdk.metrics import MetricGroup
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from mojo_otel.zlib import gzip_decompress
from mojo_otel.zstd import zstd_decompress_capped
from tests.pyref.anyvalue_data import nested_record
from tests.pyref.dict_data import dict_log, dict_span
from tests.pyref.harness import check
from tests.pyref.metrics_data import make_rich_metrics


struct Rng(Movable):
    var s: UInt64

    def __init__(out self, seed: Int):
        self.s = UInt64(seed) * 0x9E3779B97F4A7C15 + 0x1234567

    def next(mut self) -> Int:
        self.s ^= self.s << 13
        self.s ^= self.s >> 7
        self.s ^= self.s << 17
        return Int(self.s >> 1)

    def below(mut self, n: Int) -> Int:
        if n <= 0:
            return 0
        return self.next() % n


def mutate(data: List[UInt8], mut rng: Rng) -> List[UInt8]:
    var out = data.copy()
    var rounds = 1 + rng.below(4)
    for _ in range(rounds):
        var n = len(out)
        var kind = rng.below(8)
        if n == 0:
            out.append(UInt8(rng.below(256)))
            continue
        if kind == 0:
            out[rng.below(n)] ^= UInt8(1 << rng.below(8))
        elif kind == 1:
            out[rng.below(n)] = UInt8(rng.below(256))
        elif kind == 2:
            out.resize(rng.below(n), 0)  # truncate
        elif kind == 3:
            var at = rng.below(n + 1)
            var k = 1 + rng.below(16)
            var ins = List[UInt8]()
            for _ in range(k):
                ins.append(UInt8(rng.below(256)))
            var tail = List[UInt8]()
            for i in range(at, n):
                tail.append(out[i])
            out.resize(at, 0)
            for b in ins:
                out.append(b)
            for b in tail:
                out.append(b)
        elif kind == 4 or kind == 5:
            # force a 4-byte window to an extreme value (lengths, offsets, counts)
            var at = rng.below(n)
            var pick = rng.below(4)
            for j in range(4):
                if at + j < n:
                    var v = UInt8(0)
                    if pick == 1:
                        v = 0xFF
                    elif pick == 2:
                        v = 0x7F if j == 3 else UInt8(0xFF)
                    elif pick == 3:
                        v = UInt8(rng.below(256))
                    out[at + j] = v
        elif kind == 6:
            var at = rng.below(n)
            var k = min(1 + rng.below(32), n - at)
            var dup = List[UInt8]()
            for i in range(at, at + k):
                dup.append(out[i])
            for b in dup:
                out.append(b)
        else:
            # varint blow-up: 0xFF run
            var at = rng.below(n)
            for j in range(min(10, n - at)):
                out[at + j] = 0xFF
    return out^


def random_bytes(mut rng: Rng, maxlen: Int) -> List[UInt8]:
    var n = rng.below(maxlen)
    var o = List[UInt8](capacity=n)
    for _ in range(n):
        o.append(UInt8(rng.below(256)))
    return o^


def bytes_of(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    for b in s.as_bytes():
        o.append(b)
    return o^


def res() -> Resource:
    var r = Resource()
    r.attributes.append(KeyValue("service.name", AnyValue("fuzz")))
    return r^


def log_groups(base: Int, n: Int) -> List[LogGroup]:
    var g = LogGroup(res(), Scope("lib", "1"))
    for i in range(n):
        g.records.append(nested_record(base + i) if i % 2 == 0 else dict_log(base + i))
    var gs = List[LogGroup]()
    gs.append(g^)
    return gs^


def span_groups(base: Int, n: Int) raises -> List[SpanGroup]:
    var g = SpanGroup(res(), Scope("lib", "1"))
    for i in range(n):
        g.spans.append(dict_span(base + i))
    var gs = List[SpanGroup]()
    gs.append(g^)
    return gs^


def metric_groups(b: Int) -> List[MetricGroup]:
    var g = MetricGroup(res(), Scope("lib", "1"))
    g.metrics = make_rich_metrics(b)
    var gs = List[MetricGroup]()
    gs.append(g^)
    return gs^


def mutate_batch(bar: BatchArrowRecords, mut rng: Rng) -> BatchArrowRecords:
    """Either mutate the serialized BatchArrowRecords, or one payload's Arrow
    IPC bytes (deeper coverage), and re-parse."""
    if len(bar.arrow_payloads) > 0 and rng.below(3) != 0:
        var m = bar.copy()
        var k = rng.below(len(m.arrow_payloads))
        m.arrow_payloads[k].record = mutate(m.arrow_payloads[k].record, rng)
        if rng.below(10) == 0:
            m.arrow_payloads[k].type = rng.below(40)
        return m^
    try:
        return BatchArrowRecords.decode(Span(mutate(bar.encode(), rng)))
    except:
        return bar.copy()


def run_otap(kind: Int, iters: Int, seed: Int) raises:
    var rng = Rng(seed + kind)
    var corpus = List[BatchArrowRecords]()
    if kind == 0:
        var enc = OtapLogsEncoder()
        for b in range(3):
            corpus.append(enc.encode_groups(log_groups(b * 40, 40)))
    elif kind == 1:
        var enc = OtapTracesEncoder()
        corpus = enc.encode_all(span_groups(0, 60))
    else:
        var enc = OtapMetricsEncoder()
        for b in range(2):
            corpus.append(enc.encode_groups(metric_groups(b)))
    var decoded = 0
    var rejected = 0
    for it in range(iters):
        if it % 100 == 0:
            print("iter otap", kind, it)
        # a stream: the valid prefix of the corpus (schema first), then a mutated batch
        var st = OtapDecodeState()
        var upto = rng.below(len(corpus))
        for j in range(upto):
            try:
                _ = _dec(kind, corpus[j], st)
            except:
                pass
        var m = mutate_batch(corpus[upto], rng)
        if getenv("FUZZ_TRACE") != "":
            _save("otap_" + String(kind) + "_" + String(upto), m.encode())
        try:
            _ = _dec(kind, m, st)
            decoded += 1
        except:
            rejected += 1
        # state must remain usable: a valid batch still decodes or errors cleanly
        try:
            _ = _dec(kind, corpus[len(corpus) - 1], st)
        except:
            pass
    print(
        "FUZZ-10" + String(kind),
        "otap kind",
        kind,
        "decoded",
        decoded,
        "rejected",
        rejected,
    )


def _dec(kind: Int, bar: BatchArrowRecords, mut st: OtapDecodeState) raises -> Int:
    if kind == 0:
        return len(decode_logs(bar, st))
    elif kind == 1:
        return len(decode_traces(bar, st))
    return len(decode_metrics(bar, st))


def repro_otap(kind: Int, upto: Int, path: String) raises:
    """Decode a saved mutated batch (FUZZ_TRACE writes /tmp/fuzz_last_otap_<kind>_<upto>.bin)
    after the valid corpus prefix: `FUZZ_REPRO=<file> FUZZ_KIND=k FUZZ_UPTO=u`."""
    var corpus = List[BatchArrowRecords]()
    if kind == 0:
        var enc = OtapLogsEncoder()
        for b in range(3):
            corpus.append(enc.encode_groups(log_groups(b * 40, 40)))
    elif kind == 1:
        var enc = OtapTracesEncoder()
        corpus = enc.encode_all(span_groups(0, 60))
    else:
        var enc = OtapMetricsEncoder()
        for b in range(2):
            corpus.append(enc.encode_groups(metric_groups(b)))
    var st = OtapDecodeState()
    for j in range(upto):
        _ = _dec(kind, corpus[j], st)
    var bs = List[UInt8]()
    with open(path, "r") as f:
        bs = f.read_bytes()
    var bar = BatchArrowRecords.decode(Span(bs))
    try:
        _ = _dec(kind, bar, st)
        print("repro: decoded")
    except e:
        print("repro: rejected:", String(e))


def run_otlp(iters: Int, seed: Int) raises:
    var rng = Rng(seed + 10)
    var ls = encode_logs_request(log_groups(0, 20))
    var ts = encode_traces_request(span_groups(0, 20))
    var ms = encode_metrics_request(metric_groups(0))
    var bad = 0
    for it in range(iters):
        if it % 100 == 0:
            print("iter otlp-proto", it)
        var a = mutate(ls, rng)
        var b = mutate(ts, rng)
        var c = mutate(ms, rng)
        try:
            _ = decode_logs_request(Span(a))
        except:
            bad += 1
        try:
            _ = decode_traces_request(Span(b))
        except:
            bad += 1
        try:
            _ = decode_metrics_request(Span(c))
        except:
            bad += 1
        try:
            _ = decode_logs_request(Span(random_bytes(rng, 300)))
        except:
            bad += 1
    print("FUZZ-104 otlp protobuf", bad, "rejected")


def _save(tag: String, data: List[UInt8]) raises:
    """With FUZZ_TRACE set, keep the input about to be decoded (crash repro)."""
    if getenv("FUZZ_TRACE") != "":
        with open("/tmp/fuzz_last_" + tag + ".bin", "w") as f:
            f.write_bytes(Span(data))


def run_json(iters: Int, seed: Int) raises:
    var rng = Rng(seed + 11)
    var lj = bytes_of(encode_log_groups(log_groups(0, 10)))
    var tj = bytes_of(encode_trace_groups(span_groups(0, 10)))
    var mj = bytes_of(encode_metric_groups(metric_groups(0)))
    var bad = 0
    for it in range(iters):
        if it % 100 == 0:
            print("iter otlp-json", it)
        var a = mutate(lj, rng)
        _save("json_logs", a)
        try:
            _ = decode_logs_json(String(from_utf8_lossy=Span(a)))
        except:
            bad += 1
        var b = mutate(tj, rng)
        _save("json_traces", b)
        try:
            _ = decode_traces_json(String(from_utf8_lossy=Span(b)))
        except:
            bad += 1
        var c = mutate(mj, rng)
        _save("json_metrics", c)
        try:
            _ = decode_metrics_json(String(from_utf8_lossy=Span(c)))
        except:
            bad += 1
    print("FUZZ-105 otlp json", bad, "rejected")


def run_hpack(iters: Int, seed: Int) raises:
    var rng = Rng(seed + 12)
    var bad = 0
    for it in range(iters):
        if it % 100 == 0:
            print("iter hpack", it)
        var d = HpackDecoder(4096)
        for _ in range(4):
            try:
                _ = d.decode(Span(random_bytes(rng, 200)))
            except:
                bad += 1
    print("FUZZ-106 hpack", bad, "rejected")


def run_compressed(iters: Int, seed: Int) raises:
    var rng = Rng(seed + 13)
    var bad = 0
    for it in range(iters):
        if it % 100 == 0:
            print("iter gzip/zstd", it)
        var g = random_bytes(rng, 200)
        if len(g) > 2 and rng.below(2) == 0:
            g[0] = 0x1F
            g[1] = 0x8B
        try:
            _ = gzip_decompress(Span(g), 1 << 20)
        except:
            bad += 1
        var z = random_bytes(rng, 200)
        if len(z) > 4 and rng.below(2) == 0:
            z[0] = 0x28
            z[1] = 0xB5
            z[2] = 0x2F
            z[3] = 0xFD
        try:
            _ = zstd_decompress_capped(Span(z), 1 << 20)
        except:
            bad += 1
    print("FUZZ-107 gzip/zstd", bad, "rejected")


def deep_pb(depth: Int, array: Bool) -> List[UInt8]:
    """ExportLogsServiceRequest whose first record has an attribute value nested
    `depth` levels (ArrayValue/KvlistValue)."""
    var inner = List[UInt8]()
    inner.append(0x0A)  # AnyValue.string_value = "x"
    inner.append(1)
    inner.append(120)
    for _ in range(depth):
        var arr = List[UInt8]()
        # ArrayValue.values (1) = AnyValue
        arr.append(0x0A)
        _varint(arr, len(inner))
        for b in inner:
            arr.append(b)
        var av = List[UInt8]()
        av.append(0x2A)  # AnyValue.array_value (5)
        _varint(av, len(arr))
        for b in arr:
            av.append(b)
        inner = av^
    var kv = List[UInt8]()
    kv.append(0x0A)
    kv.append(1)
    kv.append(107)
    kv.append(0x12)
    _varint(kv, len(inner))
    for b in inner:
        kv.append(b)
    var lr = List[UInt8]()
    lr.append(0x32)  # LogRecord.attributes (6)
    _varint(lr, len(kv))
    for b in kv:
        lr.append(b)
    var sl = List[UInt8]()
    sl.append(0x12)  # ScopeLogs.log_records (2)
    _varint(sl, len(lr))
    for b in lr:
        sl.append(b)
    var rl = List[UInt8]()
    rl.append(0x12)  # ResourceLogs.scope_logs (2)
    _varint(rl, len(sl))
    for b in sl:
        rl.append(b)
    var req = List[UInt8]()
    req.append(0x0A)
    _varint(req, len(rl))
    for b in rl:
        req.append(b)
    return req^


def _varint(mut o: List[UInt8], v: Int):
    var x = v
    while x >= 128:
        o.append(UInt8((x & 127) | 128))
        x >>= 7
    o.append(UInt8(x))


def run_depth() raises:
    var rejected = 0
    var accepted_small = False
    try:
        _ = decode_logs_request(Span(deep_pb(10, True)))
        accepted_small = True
    except:
        pass
    check(accepted_small, "FUZZ-108 a 10-deep AnyValue must still decode")
    for depth in [10, 50, 100, 101, 500, 2000, 5000]:
        try:
            _ = decode_logs_request(Span(deep_pb(depth, True)))
        except:
            rejected += 1
    check(
        rejected >= 1,
        "FUZZ-108 deep AnyValue protobuf must be rejected beyond the limit",
    )
    # JSON: nested arrays in an attribute value and in the body
    for depth in [10, 100, 1000, 20000]:
        var s = String("")
        for _ in range(depth):
            s += "["
        s += "1"
        for _ in range(depth):
            s += "]"
        var doc = (
            '{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"arrayValue":{"values":[]}},'
            + '"attributes":[{"key":"k","value":{"stringValue":"'
            + s
            + '"}}]}]}]}]}'
        )
        try:
            _ = decode_logs_json(doc)
        except:
            pass
        # raw nested JSON as the document and as kvlist depth
        var nest = String("")
        for _ in range(depth):
            nest += '{"arrayValue":{"values":['
        nest += '{"stringValue":"x"}'
        for _ in range(depth):
            nest += "]}}"
        var doc2 = (
            '{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"attributes":[{"key":"k","value":'
            + nest
            + "}]}]}]}]}"
        )
        try:
            _ = decode_logs_json(doc2)
        except:
            pass
        try:
            _ = decode_logs_json(s)
        except:
            pass
    print("FUZZ-108 depth bombs ok")


def _must_raise_hpack(block: List[UInt8], tag: String) raises:
    var d = HpackDecoder(4096)
    d.max_list = 65536
    var raised = False
    try:
        _ = d.decode(Span(block))
    except:
        raised = True
    check(raised, tag)


def run_regressions() raises:
    """Named regressions for bugs found by the fuzzers (docs/decisions.md)."""
    # FUZZ-120: HPACK integer that wraps to a negative length
    var ov = List[UInt8]()
    ov.append(0x40)  # literal with incremental indexing, new name
    ov.append(0x7F)  # name length: 7-bit prefix saturated...
    for _ in range(8):
        ov.append(0xFF)  # ...then continuation bytes that wrap Int64 negative
    ov.append(0x7F)
    _must_raise_hpack(ov, "FUZZ-120 overflowing HPACK integer must be rejected")
    # FUZZ-121: HPACK bomb: one 4000-byte dynamic entry, then 16000 one-byte references
    var bomb = List[UInt8]()
    bomb.append(0x40)  # literal with incremental indexing, new name
    bomb.append(6)
    for b in "x-bomb".as_bytes():
        bomb.append(b)
    bomb.append(0x7F)  # value length 4000 = 127 + 3873
    bomb.append(0xA1)
    bomb.append(0x1E)
    for _ in range(4000):
        bomb.append(118)
    for _ in range(16000):
        bomb.append(0xBE)  # index 62: the entry just added
    _must_raise_hpack(bomb, "FUZZ-121 HPACK header-list bomb must be rejected")
    # ...while a normal block still decodes
    var d = HpackDecoder(4096)
    var ok = List[UInt8]()
    ok.append(0x82)  # :method GET
    ok.append(0x86)  # :scheme http
    var hs = d.decode(Span(ok))
    check(
        len(hs) == 2 and hs[0].name == ":method", "FUZZ-121 plain HPACK still decodes"
    )
    # FUZZ-105: `[1}` made the flow parser loop (and allocate) forever
    var raised = False
    try:
        _ = decode_logs_json("[1}")
    except:
        raised = True
    check(raised, "FUZZ-105 `[1}` must be rejected")
    raised = False
    var deep = String("")
    for _ in range(5000):
        deep += "["
    try:
        _ = decode_logs_json(deep)
    except:
        raised = True
    check(raised, "FUZZ-105 5000 nested brackets must be rejected")
    # FUZZ-130: \u surrogates (chr() aborts the process on them)
    var doc = '{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"a\\ud83d\\ude00b\\ud800c\\udfffd"}}]}]}]}'
    var g = decode_logs_json(doc)
    check(len(g) == 1 and len(g[0].records) == 1, "FUZZ-130 surrogate escapes decode")
    var body = g[0].records[0].body
    var want = (
        "a"
        + String(chr(0x1F600))
        + "b"
        + String(chr(0xFFFD))
        + "c"
        + String(chr(0xFFFD))
        + "d"
    )
    check(
        body == want,
        "FUZZ-130 surrogate pair joined, lone surrogates replaced: " + body,
    )
    print("FUZZ regressions ok")


def main() raises:
    var iters = 400
    var it_s = getenv("FUZZ_ITERS")
    if it_s != "":
        iters = Int(it_s)
    var seed = 1
    var sd = getenv("FUZZ_SEED")
    if sd != "":
        seed = Int(sd)
    var only = getenv("FUZZ_ONLY")
    if only == "" or only == "regress":
        run_regressions()
    if getenv("FUZZ_REPRO") != "":
        repro_otap(
            Int(getenv("FUZZ_KIND")), Int(getenv("FUZZ_UPTO")), getenv("FUZZ_REPRO")
        )
        return
    if only == "" or only == "logs":
        run_otap(0, iters, seed)
    if only == "" or only == "traces":
        run_otap(1, iters, seed)
    if only == "" or only == "metrics":
        run_otap(2, iters, seed)
    if only == "" or only == "otlp":
        run_otlp(iters, seed)
    if only == "" or only == "json":
        run_json(iters, seed)
    if only == "" or only == "hpack":
        run_hpack(iters, seed)
    if only == "" or only == "compressed":
        run_compressed(iters, seed)
    if only == "" or only == "depth":
        run_depth()
    print("test_fuzz_decode ok")
