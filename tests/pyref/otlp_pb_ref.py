"""Reference side of the OTLP protobuf codec tests (OTLP-PB-*), built on the
official `opentelemetry-proto` Python package.

usage:
  otlp_pb_ref.py ref                 print `name hex` for the fixtures
  otlp_pb_ref.py fuzzgen SEED N      write /tmp/otlp_pb_fuzz_{logs,traces,metrics}.in
  otlp_pb_ref.py fuzzcheck           parse .in/.out pairs, require equal messages
  otlp_pb_ref.py parsecheck KIND F   every hex line of F parses and re-serializes
                                     byte-identically (Mojo output is canonical)
  otlp_pb_ref.py collector DIR       compare collector file-exporter JSON to fixtures
  otlp_pb_ref.py resp                print `name hex` for service responses
"""
import base64
import json
import random
import sys

from google.protobuf import json_format
from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
from opentelemetry.proto.collector.metrics.v1 import metrics_service_pb2 as ms
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2 as ts
from opentelemetry.proto.common.v1.common_pb2 import AnyValue, KeyValue

REQ = {
    "logs": ls.ExportLogsServiceRequest,
    "traces": ts.ExportTraceServiceRequest,
    "metrics": ms.ExportMetricsServiceRequest,
}
TOP = {"logs": "resource_logs", "traces": "resource_spans", "metrics": "resource_metrics"}


# ------------------------------------------------------------------ builders


def fill(a, v):
    if v is None:
        a.SetInParent()
    elif isinstance(v, bool):
        a.bool_value = v
    elif isinstance(v, int):
        a.int_value = v
    elif isinstance(v, float):
        a.double_value = v
    elif isinstance(v, str):
        a.string_value = v
    elif isinstance(v, bytes):
        a.bytes_value = v
    elif isinstance(v, list):
        a.array_value.SetInParent()
        for x in v:
            fill(a.array_value.values.add(), x)
    elif isinstance(v, dict):
        a.kvlist_value.SetInParent()
        for k, x in v.items():
            e = a.kvlist_value.values.add()
            e.key = k
            fill(e.value, x)
            e.value.SetInParent()
    else:
        raise TypeError(v)


def attrs(rep, pairs):
    for k, v in pairs:
        e = rep.add()
        e.key = k
        fill(e.value, v)
        e.value.SetInParent()


ALL = [
    ("k_str", "héllo"),
    ("k_empty_str", ""),
    ("k_true", True),
    ("k_false", False),
    ("k_neg", -5),
    ("k_zero", 0),
    ("k_max", 2**63 - 1),
    ("k_min", -(2**63)),
    ("k_dbl", 1.5),
    ("k_dbl0", 0.0),
    ("k_bytes", b"\x00\x01\xff"),
    ("k_nobytes", b""),
    ("k_arr", [1, "a", {"x": 2}]),
    ("k_map", {"a": 1, "b": [True]}),
    ("k_none", None),
    ("k_emptyarr", []),
    ("k_emptymap", {}),
]


def tid(n=16, start=0):
    return bytes((start + i) & 0xFF for i in range(n))


def res_scope(rs, scope_holder, schema_res, name, version, sattrs, sdrop, sschema, rattrs, rdrop):
    attrs(rs.resource.attributes, rattrs)
    rs.resource.dropped_attributes_count = rdrop
    rs.resource.SetInParent()
    rs.schema_url = schema_res
    scope_holder.scope.name = name
    scope_holder.scope.version = version
    attrs(scope_holder.scope.attributes, sattrs)
    scope_holder.scope.dropped_attributes_count = sdrop
    scope_holder.scope.SetInParent()
    scope_holder.schema_url = sschema


def logs_fixture():
    m = REQ["logs"]()
    rl = m.resource_logs.add()
    sl = rl.scope_logs.add()
    res_scope(rl, sl, "https://res/1", "lib", "1.2", [("sa", "x")], 1, "https://sc/1",
              ALL + [("service.name", "svc")], 2)
    r = sl.log_records.add()
    r.time_unix_nano = 1700000000000000001
    r.observed_time_unix_nano = 1700000000000000002
    r.severity_number = 17
    r.severity_text = "ERROR"
    fill(r.body, "boom héllo")
    attrs(r.attributes, [("a", 1), ("b", True)])
    r.trace_id = tid(16)
    r.span_id = tid(8)
    r.flags = 1
    r.event_name = "my.event"
    r.dropped_attributes_count = 3
    r = sl.log_records.add()
    r.time_unix_nano = 5
    r.severity_number = 5
    fill(r.body, {"k": [1, "x", b"\x00\xff"], "z": None})
    r = sl.log_records.add()
    fill(r.body, [1.5, False, ""])
    r.flags = 0xFFFFFFFF
    sl.log_records.add()
    rl = m.resource_logs.add()
    sl = rl.scope_logs.add()
    rl.resource.SetInParent()
    sl.scope.name = "other"
    sl.scope.SetInParent()
    r = sl.log_records.add()
    fill(r.body, "x")
    return m


def span(sl, name, **kw):
    s = sl.spans.add()
    s.name = name
    for k, v in kw.items():
        setattr(s, k, v)
    return s


def traces_fixture():
    m = REQ["traces"]()
    rs = m.resource_spans.add()
    ss = rs.scope_spans.add()
    res_scope(rs, ss, "https://res/1", "tracer", "0.9", [("sa", [1, 2])], 4, "https://sc/2",
              [("service.name", "svc"), ("n", 7)], 1)
    s = span(ss, "op", trace_id=tid(16, 1), span_id=tid(8, 2), parent_span_id=tid(8, 3),
             trace_state="a=b", kind=2, start_time_unix_nano=1700000000000000000,
             end_time_unix_nano=1700000001000000000, dropped_attributes_count=1,
             dropped_events_count=2, dropped_links_count=3, flags=769)
    attrs(s.attributes, ALL)
    e = s.events.add()
    e.time_unix_nano = 1700000000500000000
    e.name = "ev1"
    e.dropped_attributes_count = 1
    attrs(e.attributes, [("ea", "v"), ("eb", 2.5)])
    e = s.events.add()
    e.name = "ev2"
    lk = s.links.add()
    lk.trace_id = tid(16, 9)
    lk.span_id = tid(8, 9)
    lk.trace_state = "t=1"
    lk.dropped_attributes_count = 1
    lk.flags = 257
    attrs(lk.attributes, [("la", False)])
    lk = s.links.add()
    lk.trace_id = tid(16, 4)
    lk.span_id = tid(8, 4)
    s.status.code = 2
    s.status.message = "bad"
    s = span(ss, "", trace_id=tid(16, 5), span_id=tid(8, 5))
    rs = m.resource_spans.add()
    ss = rs.scope_spans.add()
    rs.resource.SetInParent()
    ss.scope.name = "t2"
    ss.scope.SetInParent()
    s = span(ss, "ok", trace_id=tid(16, 6), span_id=tid(8, 6), kind=5)
    s.status.code = 1
    s.status.SetInParent()
    return m


def exemplars(dp, items):
    for kw in items:
        x = dp.exemplars.add()
        x.time_unix_nano = kw.get("t", 0)
        if "i" in kw:
            x.as_int = kw["i"]
        if "d" in kw:
            x.as_double = kw["d"]
        x.trace_id = kw.get("tr", b"")
        x.span_id = kw.get("sp", b"")
        attrs(x.filtered_attributes, kw.get("fa", []))


def metrics_fixture():
    m = REQ["metrics"]()
    rm = m.resource_metrics.add()
    sm = rm.scope_metrics.add()
    res_scope(rm, sm, "https://res/1", "meter", "2.0", [("sa", "x")], 1, "https://sc/1",
              [("service.name", "svc")], 0)
    # gauge
    mt = sm.metrics.add()
    mt.name, mt.description, mt.unit = "g", "gauge d", "u"
    attrs(mt.metadata, [("m", "v"), ("n", 3)])
    dp = mt.gauge.data_points.add()
    dp.start_time_unix_nano = 10
    dp.time_unix_nano = 20
    dp.as_int = 5
    dp.flags = 1
    attrs(dp.attributes, ALL)
    exemplars(dp, [
        dict(t=7, i=-4, tr=tid(16, 1), sp=tid(8, 1), fa=[("f", "x")]),
        dict(t=8, d=2.5),
        dict(),
    ])
    dp = mt.gauge.data_points.add()
    dp.time_unix_nano = 21
    dp.as_double = 2.5
    dp = mt.gauge.data_points.add()
    dp.as_int = -1
    dp = mt.gauge.data_points.add()
    dp.as_int = 0
    # delta monotonic sum
    mt = sm.metrics.add()
    mt.name = "s"
    mt.sum.aggregation_temporality = 1
    mt.sum.is_monotonic = True
    for v in (1, 2**62):
        dp = mt.sum.data_points.add()
        dp.time_unix_nano = 30
        dp.as_int = v
    # cumulative non-monotonic double sum
    mt = sm.metrics.add()
    mt.name = "s2"
    mt.sum.aggregation_temporality = 2
    dp = mt.sum.data_points.add()
    dp.as_double = -0.25
    # explicit histogram
    mt = sm.metrics.add()
    mt.name, mt.unit = "h", "ms"
    mt.histogram.aggregation_temporality = 1
    dp = mt.histogram.data_points.add()
    dp.start_time_unix_nano = 1
    dp.time_unix_nano = 2
    dp.count = 10
    dp.sum = 55.5
    dp.bucket_counts.extend([1, 2, 3, 4])
    dp.explicit_bounds.extend([1.0, 5.0, 10.0])
    dp.min = 0.5
    dp.max = 20.0
    dp.flags = 1
    attrs(dp.attributes, [("ha", "x")])
    exemplars(dp, [dict(t=3, d=7.5, tr=tid(16, 2), sp=tid(8, 2))])
    dp = mt.histogram.data_points.add()
    dp.time_unix_nano = 5
    dp.min = 0.0
    dp.max = 0.0
    # exponential histogram
    mt = sm.metrics.add()
    mt.name = "eh"
    mt.exponential_histogram.aggregation_temporality = 2
    dp = mt.exponential_histogram.data_points.add()
    dp.start_time_unix_nano = 1
    dp.time_unix_nano = 2
    dp.count = 17
    dp.sum = 3.5
    dp.scale = -2
    dp.zero_count = 3
    dp.zero_threshold = 0.001
    dp.positive.offset = -3
    dp.positive.bucket_counts.extend([1, 2, 3, 300, 2**63])
    dp.negative.offset = 5
    dp.negative.bucket_counts.extend([7])
    dp.min = -1.5
    dp.max = 9.5
    dp.flags = 1
    attrs(dp.attributes, [("ea", 1)])
    exemplars(dp, [dict(t=4, i=9)])
    dp = mt.exponential_histogram.data_points.add()
    dp.time_unix_nano = 6
    dp.scale = 3
    # summary
    mt = sm.metrics.add()
    mt.name = "sm"
    dp = mt.summary.data_points.add()
    dp.start_time_unix_nano = 1
    dp.time_unix_nano = 2
    dp.count = 4
    dp.sum = 10.0
    for q, v in ((0.0, 1.0), (0.5, 2.5), (1.0, 9.0)):
        e = dp.quantile_values.add()
        e.quantile = q
        e.value = v
    attrs(dp.attributes, [("qa", True)])
    dp.flags = 1
    # second resource: bare gauge
    rm = m.resource_metrics.add()
    sm = rm.scope_metrics.add()
    rm.resource.SetInParent()
    sm.scope.name = "m2"
    sm.scope.SetInParent()
    mt = sm.metrics.add()
    mt.name = "g2"
    mt.gauge.data_points.add().as_int = 1
    return m


FIXTURES = {"logs": logs_fixture, "traces": traces_fixture, "metrics": metrics_fixture}


# --------------------------------------------------------------------- fuzz


def rstr(r, n=8):
    alphabet = ["a", "b", "z", "é", "中", "\U0001f600", "_", "."]
    return "".join(r.choice(alphabet) for _ in range(r.randint(1, n)))


def rval(r, depth=0):
    c = r.randint(0, 9 if depth < 3 else 6)
    if c == 0:
        return rstr(r)
    if c == 1:
        return r.random() < 0.5
    if c == 2:
        return r.choice([0, 1, -1, 127, 128, -128, 2**31, -(2**31), 2**63 - 1, -(2**63), r.randint(-10**9, 10**9)])
    if c == 3:
        return r.choice([0.0, -0.0, 1.5, -2.25, 1e300, float("inf"), r.random()])
    if c == 4:
        return bytes(r.randint(0, 255) for _ in range(r.randint(0, 20)))
    if c == 5:
        return None
    if c == 6:
        return rstr(r, 40)
    if c == 7:
        return [rval(r, depth + 1) for _ in range(r.randint(0, 4))]
    return {rstr(r, 4) + str(i): rval(r, depth + 1) for i in range(r.randint(0, 4))}


def rattrs(r, rep):
    attrs(rep, [(rstr(r, 5) + str(i), rval(r)) for i in range(r.choice([0, 0, 1, 3]))])


def r64(r):
    return r.choice([0, 1, 2**32, 2**63, 2**64 - 1, r.randint(0, 2**64 - 1)])


def rid(r, n):
    return r.choice([b"", bytes(r.randint(0, 255) for _ in range(n))])


def gen_logs(r):
    m = REQ["logs"]()
    for _ in range(r.randint(0, 3)):
        rl = m.resource_logs.add()
        rl.schema_url = r.choice(["", "https://x/" + rstr(r)])
        rattrs(r, rl.resource.attributes)
        rl.resource.dropped_attributes_count = r.choice([0, 1, 2**32 - 1])
        rl.resource.SetInParent()
        for _ in range(r.randint(1, 2)):
            sl = rl.scope_logs.add()
            sl.schema_url = r.choice(["", "https://s/" + rstr(r)])
            sl.scope.name = r.choice(["", rstr(r)])
            sl.scope.version = r.choice(["", "1.0"])
            rattrs(r, sl.scope.attributes)
            sl.scope.dropped_attributes_count = r.choice([0, 3])
            sl.scope.SetInParent()
            for _ in range(r.randint(0, 4)):
                x = sl.log_records.add()
                x.time_unix_nano = r64(r)
                x.observed_time_unix_nano = r64(r)
                x.severity_number = r.choice([0, 1, 9, 24, 5])
                x.severity_text = r.choice(["", "INFO", rstr(r)])
                if r.random() < 0.8:
                    v = rval(r)
                    while v == "":
                        v = rval(r)
                    fill(x.body, v)
                rattrs(r, x.attributes)
                x.dropped_attributes_count = r.choice([0, 5])
                x.flags = r.choice([0, 1, 0xFFFFFFFF])
                x.trace_id = rid(r, 16)
                x.span_id = rid(r, 8)
                x.event_name = r.choice(["", rstr(r)])
    return m


def gen_traces(r):
    m = REQ["traces"]()
    for _ in range(r.randint(0, 3)):
        rs = m.resource_spans.add()
        rs.schema_url = r.choice(["", "https://x/" + rstr(r)])
        rattrs(r, rs.resource.attributes)
        rs.resource.SetInParent()
        for _ in range(r.randint(1, 2)):
            ss = rs.scope_spans.add()
            ss.schema_url = r.choice(["", "https://s"])
            ss.scope.name = r.choice(["", rstr(r)])
            rattrs(r, ss.scope.attributes)
            ss.scope.SetInParent()
            for _ in range(r.randint(0, 3)):
                s = ss.spans.add()
                s.trace_id = rid(r, 16)
                s.span_id = rid(r, 8)
                s.parent_span_id = rid(r, 8)
                s.trace_state = r.choice(["", "k=v"])
                s.name = r.choice(["", rstr(r)])
                s.kind = r.randint(0, 5)
                s.start_time_unix_nano = r64(r)
                s.end_time_unix_nano = r64(r)
                rattrs(r, s.attributes)
                s.dropped_attributes_count = r.choice([0, 2])
                s.dropped_events_count = r.choice([0, 2])
                s.dropped_links_count = r.choice([0, 2])
                s.flags = r.choice([0, 256, 0xFFFFFFFF])
                for _ in range(r.randint(0, 3)):
                    e = s.events.add()
                    e.time_unix_nano = r64(r)
                    e.name = r.choice(["", rstr(r)])
                    rattrs(r, e.attributes)
                    e.dropped_attributes_count = r.choice([0, 1])
                for _ in range(r.randint(0, 2)):
                    lk = s.links.add()
                    lk.trace_id = rid(r, 16)
                    lk.span_id = rid(r, 8)
                    lk.trace_state = r.choice(["", "x=y"])
                    rattrs(r, lk.attributes)
                    lk.dropped_attributes_count = r.choice([0, 1])
                    lk.flags = r.choice([0, 257])
                if r.random() < 0.6:
                    # an empty-but-present Status is indistinguishable from an
                    # absent one in the SDK model (Status has no presence bit)
                    code, text = r.randint(0, 2), r.choice(["", rstr(r)])
                    if code or text:
                        s.status.code = code
                        s.status.message = text
    return m


def gen_exemplars(r, dp):
    items = []
    for _ in range(r.choice([0, 0, 1, 2])):
        kw = dict(t=r64(r), tr=rid(r, 16), sp=rid(r, 8), fa=[])
        c = r.randint(0, 2)
        if c == 0:
            kw["i"] = r.choice([0, -1, 2**63 - 1, -(2**63), r.randint(-1000, 1000)])
        elif c == 1:
            kw["d"] = r.choice([0.0, 1.25, -3.5])
        items.append(kw)
    exemplars(dp, items)
    for x in dp.exemplars:
        rattrs(r, x.filtered_attributes)


def gen_metrics(r):
    m = REQ["metrics"]()
    for _ in range(r.randint(0, 3)):
        rm = m.resource_metrics.add()
        rm.schema_url = r.choice(["", "https://x"])
        rattrs(r, rm.resource.attributes)
        rm.resource.SetInParent()
        for _ in range(r.randint(1, 2)):
            sm = rm.scope_metrics.add()
            sm.schema_url = r.choice(["", "https://s"])
            sm.scope.name = r.choice(["", rstr(r)])
            sm.scope.SetInParent()
            for _ in range(r.randint(0, 4)):
                mt = sm.metrics.add()
                mt.name = rstr(r)
                mt.description = r.choice(["", rstr(r, 20)])
                mt.unit = r.choice(["", "ms", "1"])
                rattrs(r, mt.metadata)
                kind = r.randint(0, 4)
                tmp = r.randint(0, 2)
                if kind == 0:
                    mt.gauge.SetInParent()
                    dps = mt.gauge.data_points
                elif kind == 1:
                    mt.sum.aggregation_temporality = tmp
                    mt.sum.is_monotonic = r.random() < 0.5
                    mt.sum.SetInParent()
                    dps = mt.sum.data_points
                elif kind == 2:
                    mt.histogram.aggregation_temporality = tmp
                    mt.histogram.SetInParent()
                    dps = mt.histogram.data_points
                elif kind == 3:
                    mt.exponential_histogram.aggregation_temporality = tmp
                    mt.exponential_histogram.SetInParent()
                    dps = mt.exponential_histogram.data_points
                else:
                    mt.summary.SetInParent()
                    dps = mt.summary.data_points
                for _ in range(r.randint(0, 3)):
                    dp = dps.add()
                    dp.start_time_unix_nano = r64(r)
                    dp.time_unix_nano = r64(r)
                    dp.flags = r.choice([0, 1])
                    rattrs(r, dp.attributes)
                    if kind <= 1:
                        if r.random() < 0.5:
                            dp.as_int = r.choice([0, -7, 2**63 - 1, -(2**63)])
                        else:
                            dp.as_double = r.choice([0.0, 1.5, -1e10])
                        gen_exemplars(r, dp)
                    elif kind == 2:
                        dp.count = r64(r)
                        if dp.count:
                            dp.sum = r.choice([1.5, -2.0, 1e100])
                        n = r.randint(0, 5)
                        dp.explicit_bounds.extend(sorted(r.random() * 100 for _ in range(n)))
                        dp.bucket_counts.extend(r64(r) for _ in range(n + 1 if n else r.choice([0, 1])))
                        if r.random() < 0.5:
                            dp.min = r.choice([0.0, 0.25])
                        if r.random() < 0.5:
                            dp.max = r.choice([0.0, 99.5])
                        gen_exemplars(r, dp)
                    elif kind == 3:
                        dp.count = r64(r)
                        if dp.count:
                            dp.sum = r.choice([1.5, -2.0])
                        dp.scale = r.choice([0, -10, 20, 2**31 - 1, -(2**31), r.randint(-20, 20)])
                        dp.zero_count = r64(r)
                        dp.zero_threshold = r.choice([0.0, 1e-9])
                        for side in (dp.positive, dp.negative):
                            n = r.choice([0, 0, 1, 4])
                            if n:
                                side.offset = r.choice([0, -5, 2**31 - 1, -(2**31), 7])
                                side.bucket_counts.extend(r64(r) for _ in range(n))
                        if r.random() < 0.5:
                            dp.min = -4.5
                        if r.random() < 0.5:
                            dp.max = 0.0
                        gen_exemplars(r, dp)
                    else:
                        dp.count = r64(r)
                        dp.sum = r.choice([0.0, 2.5])
                        for _ in range(r.randint(0, 3)):
                            q = dp.quantile_values.add()
                            q.quantile = r.choice([0.0, 0.5, 1.0])
                            q.value = r.choice([0.0, 3.25])
    return m


GEN = {"logs": gen_logs, "traces": gen_traces, "metrics": gen_metrics}


# --------------------------------------------------------------------- modes


def normalize_ids(o):
    """Collector JSON writes trace/span ids as hex, json_format wants base64."""
    if isinstance(o, dict):
        for k, v in list(o.items()):
            if k in ("traceId", "spanId", "parentSpanId") and isinstance(v, str):
                o[k] = base64.b64encode(bytes.fromhex(v)).decode()
            else:
                normalize_ids(v)
    elif isinstance(o, list):
        for v in o:
            normalize_ids(v)


SCOPES = {"logs": "scope_logs", "traces": "scope_spans", "metrics": "scope_metrics"}


def flat(kind, m):
    """The SDK model keeps one group per (resource, scope): a ResourceX with
    several scopes comes back as several ResourceX. Compare per scope."""
    out = []
    for r in getattr(m, TOP[kind]):
        for sc in getattr(r, SCOPES[kind]):
            out.append((r.HasField("resource"), r.resource, r.schema_url, sc))
    return out


def main():
    mode = sys.argv[1]
    if mode == "ref":
        for k, f in FIXTURES.items():
            print(k, f().SerializeToString().hex() or "-")
    elif mode == "resp":
        print("logs_resp", ls.ExportLogsServiceResponse(
            partial_success=ls.ExportLogsPartialSuccess(rejected_log_records=3, error_message="bad hé")
        ).SerializeToString().hex())
        print("metrics_resp", ms.ExportMetricsServiceResponse(
            partial_success=ms.ExportMetricsPartialSuccess(rejected_data_points=2**40)
        ).SerializeToString().hex())
        print("traces_resp", ts.ExportTraceServiceResponse(
            partial_success=ts.ExportTracePartialSuccess(error_message="warn")
        ).SerializeToString().hex())
    elif mode == "fuzzgen":
        seed, n = int(sys.argv[2]), int(sys.argv[3])
        for kind, gen in GEN.items():
            r = random.Random(seed)
            with open(f"/tmp/otlp_pb_fuzz_{kind}.in", "w") as f:
                for _ in range(n):
                    f.write((gen(r).SerializeToString().hex() or "-") + "\n")
    elif mode == "fuzzcheck":
        total = 0
        for kind in GEN:
            ins = open(f"/tmp/otlp_pb_fuzz_{kind}.in").read().split("\n")
            outs = open(f"/tmp/otlp_pb_fuzz_{kind}.out").read().split("\n")
            ins = [x for x in ins if x]
            outs = [x for x in outs if x]
            assert len(ins) == len(outs), (kind, len(ins), len(outs))
            for i, (a, b) in enumerate(zip(ins, outs)):
                ma, mb = REQ[kind](), REQ[kind]()
                ma.ParseFromString(b"" if a == "-" else bytes.fromhex(a))
                mb.ParseFromString(b"" if b == "-" else bytes.fromhex(b))
                if flat(kind, ma) != flat(kind, mb):
                    import difflib
                    d = difflib.unified_diff(
                        [str(x) for t in flat(kind, ma) for x in t],
                        [str(x) for t in flat(kind, mb) for x in t], lineterm="", n=2)
                    raise AssertionError(f"{kind} #{i} differs:\n" + "\n".join(list(d)[:40]))
                total += 1
        print("fuzzcheck ok", total)
    elif mode == "parsecheck":
        kind, path = sys.argv[2], sys.argv[3]
        n = 0
        for line in open(path).read().split("\n"):
            if not line:
                continue
            raw = b"" if line == "-" else bytes.fromhex(line)
            m = REQ[kind]()
            m.ParseFromString(raw)
            assert m.SerializeToString() == raw, f"{kind} #{n}: not canonical"
            n += 1
        print("parsecheck ok", kind, n)
    elif mode == "collector":
        d = sys.argv[2]
        for kind, top in (("logs", "resourceLogs"), ("traces", "resourceSpans"), ("metrics", "resourceMetrics")):
            lines = [x for x in open(f"{d}/{kind}.jsonl").read().split("\n") if x]
            assert len(lines) == 1, (kind, len(lines))
            doc = json.loads(lines[0])
            normalize_ids(doc)
            got = REQ[kind]()
            json_format.ParseDict(doc, got)
            want = FIXTURES[kind]()
            if kind == "metrics":
                # pdata always marshals both exponential-histogram bucket sides
                for m in (got, want):
                    for rm in m.resource_metrics:
                        for sm in rm.scope_metrics:
                            for mt in sm.metrics:
                                for dp in mt.exponential_histogram.data_points:
                                    for side in ("positive", "negative"):
                                        b = getattr(dp, side)
                                        if dp.HasField(side) and not b.offset and not b.bucket_counts:
                                            dp.ClearField(side)
            if kind == "traces":
                # pdata always marshals `status` ({} when unset)
                for m in (got, want):
                    for rs in m.resource_spans:
                        for ss in rs.scope_spans:
                            for sp in ss.spans:
                                if sp.HasField("status") and not sp.status.code and not sp.status.message:
                                    sp.ClearField("status")
            if kind == "logs":
                # pdata always marshals a body ({} when unset); the SDK model
                # cannot tell an absent body from an empty one either.
                for m in (got, want):
                    for rl in m.resource_logs:
                        for sl in rl.scope_logs:
                            for lr in sl.log_records:
                                if lr.HasField("body") and lr.body.WhichOneof("value") is None:
                                    lr.ClearField("body")
            if got != want:
                import difflib
                d = difflib.unified_diff(str(got).split("\n"), str(want).split("\n"),
                                         "collector", "fixture", lineterm="", n=4)
                raise AssertionError(f"{kind}: collector output differs\n" + "\n".join(list(d)[:80]))
            print("collector ok", kind)
    else:
        raise SystemExit(__doc__)


main()
