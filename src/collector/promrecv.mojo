"""`prometheus` receiver (COL-500..COL-539): scrapes Prometheus targets and emits
OTLP metrics the way the contrib prometheusreceiver does.

Config (`config.scrape_configs`, or `scrape_configs` directly): per job
`job_name`, `scrape_interval` (1m), `scrape_timeout` (10s), `metrics_path`,
`scheme`, `honor_labels`, `honor_timestamps`, `static_configs[].targets` +
`labels`, `basic_auth`, `bearer_token`, `authorization`, `tls_config`
(`ca_file`, `insecure_skip_verify`). Scrapes are blocking and sequential on the
poll loop (one target per tick); a connection error, timeout, non-200 status or
unparsable body gives `up 0`.

Conversion (see `convert_scrape`): counter -> monotonic cumulative Sum, gauge
and untyped -> Gauge, histogram (`_bucket`/`_sum`/`_count`; cumulative buckets
become per-bucket counts) -> Histogram, summary -> Summary. Resource:
`service.name` (job), `service.instance.id` (instance), `server.port`,
`url.scheme`, plus the labels of a `target_info` series. Point attributes are the
series labels plus the target labels (a clashing scraped label becomes
`exported_<name>` unless `honor_labels`). `otel_scope_name/version/*` labels
select the instrumentation scope. Synthetic series: `up`,
`scrape_duration_seconds`, `scrape_samples_scraped`,
`scrape_samples_post_metric_relabeling`, `scrape_series_added`.
"""

from std.collections import Dict
from std.ffi import external_call

from mojo_otel.collector.batch import Batch
from mojo_otel.collector.promtext import PSample, PText, parse_prom_text
from mojo_otel.collector.receivers import Inbound, Receiver
from mojo_otel.collector.util import mono_ms
from mojo_otel.collector.yaml import Node
from mojo_otel.http.client import HttpClient, _b64
from mojo_otel.mem import Buf
from mojo_otel.sdk.metrics import (
    HistogramDataPoint,
    Metric,
    MetricGroup,
    MetricKind,
    NumberDataPoint,
    SummaryDataPoint,
    Temporality,
    ValueAtQuantile,
)
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope
from mojo_otel.server.sock import PollFd

comptime SCOPE_NAME = "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/prometheusreceiver"
comptime SCOPE_VERSION = "0.166.0"


def wall_ns() -> UInt64:
    var b = Buf(16)
    _ = external_call["gettimeofday", Int32](b.addr(), 0)
    return UInt64(b.get_int(0)) * 1_000_000_000 + UInt64(b.get_int(8)) * 1000


struct ScrapeTarget(Movable):
    var job: String
    var address: String
    var scheme: String
    var path: String
    var label_keys: List[String]
    var label_vals: List[String]
    var honor_labels: Bool
    var honor_timestamps: Bool
    var interval_ms: Int
    var timeout_ms: Int
    var headers: List[String]
    var client: HttpClient
    var next_at: Int
    var seen: Dict[String, Int]
    var scrapes: Int

    def __init__(out self):
        self.job = ""
        self.address = ""
        self.scheme = "http"
        self.path = "/metrics"
        self.label_keys = List[String]()
        self.label_vals = List[String]()
        self.honor_labels = False
        self.honor_timestamps = True
        self.interval_ms = 60000
        self.timeout_ms = 10000
        self.headers = List[String]()
        self.client = HttpClient()
        self.next_at = 0
        self.seen = Dict[String, Int]()
        self.scrapes = 0

    def label(self, k: String) -> Optional[String]:
        for i in range(len(self.label_keys)):
            if self.label_keys[i] == k:
                return self.label_vals[i]
        return None

    def instance(self) -> String:
        var v = self.label("instance")
        if v:
            return v.value()
        return self.address

    def job_name(self) -> String:
        var v = self.label("job")
        if v:
            return v.value()
        return self.job

    def url(self) -> String:
        return self.scheme + "://" + self.address + self.path


# ---- conversion ------------------------------------------------------------


struct _Point(Copyable, Movable):
    var attrs: List[KeyValue]
    var ts_ms: Int
    var has_ts: Bool
    var value: Float64
    var count: Float64
    var has_count: Bool
    var sum: Float64
    var bounds: List[Float64]
    var cum: List[Float64]
    var qs: List[Float64]
    var qv: List[Float64]

    def __init__(out self):
        self.attrs = List[KeyValue]()
        self.ts_ms = 0
        self.has_ts = False
        self.value = 0.0
        self.count = 0.0
        self.has_count = False
        self.sum = 0.0
        self.bounds = List[Float64]()
        self.cum = List[Float64]()
        self.qs = List[Float64]()
        self.qv = List[Float64]()


struct _Family(Copyable, Movable):
    var name: String
    var kind: String  # counter gauge histogram summary unknown
    var scope: Int
    var points: List[_Point]
    var index: Dict[String, Int]

    def __init__(out self, name: String, kind: String, scope: Int):
        self.name = name
        self.kind = kind
        self.scope = scope
        self.points = List[_Point]()
        self.index = Dict[String, Int]()


def _has_suffix(s: String, suf: String) -> Bool:
    return s.byte_length() > suf.byte_length() and s.endswith(suf)


def _drop(s: String, n: Int) -> String:
    return String(s[byte = : s.byte_length() - n])


def _kind_of(t: String) -> String:
    if t == "counter":
        return "counter"
    if t == "histogram":
        return "histogram"
    if t == "summary":
        return "summary"
    if t == "gauge" or t == "info" or t == "stateset" or t == "gaugehistogram":
        return "gauge"
    return "unknown"


def _sort_kv(mut a: List[KeyValue]):
    for i in range(1, len(a)):
        var j = i
        while j > 0 and a[j - 1].key > a[j].key:
            var tmp = a[j - 1].copy()
            a[j - 1] = a[j].copy()
            a[j] = tmp^
            j -= 1


def _set_attr(mut a: List[KeyValue], k: String, v: String):
    for i in range(len(a)):
        if a[i].key == k:
            a[i].value = AnyValue(v)
            return
    a.append(KeyValue(k, AnyValue(v)))


def _port_of(address: String, scheme: String) -> String:
    var c = address.rfind(":")
    if c and not address.endswith("]"):
        return String(address[byte = c.value() + 1 :])
    return "443" if scheme == "https" else "80"


def _target_attrs(t: ScrapeTarget) -> List[KeyValue]:
    """Target labels as point attributes (job and instance are resource-only)."""
    var out = List[KeyValue]()
    for i in range(len(t.label_keys)):
        var k = t.label_keys[i]
        if k == "job" or k == "instance" or k.startswith("__"):
            continue
        out.append(KeyValue(k, AnyValue(t.label_vals[i])))
    return out^


def _merged_labels(t: ScrapeTarget, s: PSample, skip: String) -> List[KeyValue]:
    """Series labels merged with target labels (conflict rules of Prometheus)."""
    var out = _target_attrs(t)
    for i in range(len(s.keys)):
        var k = s.keys[i]
        var v = s.vals[i]
        if k == skip or k.startswith("otel_scope_") or v == "":
            continue
        if k == "job" or k == "instance":
            if t.honor_labels:
                continue
            k = "exported_" + String(k)
        var clash = False
        for j in range(len(out)):
            if out[j].key == k:
                clash = True
                break
        if clash:
            if t.honor_labels:
                _set_attr(out, k, v)
                continue
            k = "exported_" + String(k)
        _set_attr(out, k, v)
    _sort_kv(out)
    return out^


def _attr_key(a: List[KeyValue]) -> String:
    var k = String()
    for i in range(len(a)):
        k += a[i].key + "\x01" + a[i].value.s + "\x02"
    return k


def _number_point(p: _Point, scrape_ns: UInt64, honor_ts: Bool) -> NumberDataPoint:
    var ts = scrape_ns
    if p.has_ts and honor_ts:
        ts = UInt64(p.ts_ms) * 1_000_000
    var d = NumberDataPoint(p.value, ts)
    d.attributes = p.attrs.copy()
    return d^


def _synthetic(
    mut g: MetricGroup,
    name: String,
    desc: String,
    unit: String,
    v: Float64,
    attrs: List[KeyValue],
    ts: UInt64,
):
    var m = Metric(name, MetricKind.GAUGE)
    m.description = desc
    m.unit = unit
    var p = NumberDataPoint(v, ts)
    p.attributes = attrs.copy()
    m.number_points.append(p^)
    m.metadata.append(KeyValue("prometheus.type", AnyValue("gauge")))
    g.metrics.append(m^)


def _scope_key(s: PSample) -> String:
    var k = String()
    for i in range(len(s.keys)):
        if s.keys[i].startswith("otel_scope_"):
            k += s.keys[i] + "=" + s.vals[i] + "\x01"
    return k


def convert_scrape(
    mut t: ScrapeTarget, parsed: PText, up: Bool, scrape_ns: UInt64, duration_s: Float64
) raises -> Batch:
    """Build the batch for one scrape (`parsed` is empty when the scrape failed)."""
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue(t.job_name())))
    res.attributes.append(KeyValue("service.instance.id", AnyValue(t.instance())))
    res.attributes.append(
        KeyValue("server.port", AnyValue(_port_of(t.address, t.scheme)))
    )
    res.attributes.append(KeyValue("url.scheme", AnyValue(t.scheme)))

    var scopes = List[Scope]()
    scopes.append(Scope(SCOPE_NAME, SCOPE_VERSION))
    var scope_keys = List[String]()
    scope_keys.append("")
    var fams = List[_Family]()
    var fam_index = Dict[String, Int]()
    var new_series = 0

    for si in range(len(parsed.samples)):
        ref s = parsed.samples[si]
        var series = s.name + "\x03" + _attr_key(_merged_labels(t, s, ""))
        if series not in t.seen:
            t.seen[series] = 1
            new_series += 1
        if s.name == "target_info":
            var ls = _merged_labels(t, s, "")
            for j in range(len(ls)):
                _set_attr(res.attributes, ls[j].key, ls[j].value.s)
            continue
        # family and role: 0 plain, 1 bucket, 2 sum, 3 count, -1 ignore
        var fam = s.name
        var role = 0
        var tp = parsed.type_of(s.name)
        if tp == "":
            if _has_suffix(s.name, "_bucket"):
                var base = _drop(s.name, 7)
                var bt = parsed.type_of(base)
                if bt == "histogram" or bt == "gaugehistogram":
                    fam = base
                    role = 1
                    tp = bt
            elif _has_suffix(s.name, "_sum") or _has_suffix(s.name, "_count"):
                var cut = 4 if s.name.endswith("_sum") else 6
                var base = _drop(s.name, cut)
                var bt = parsed.type_of(base)
                if bt == "histogram" or bt == "summary":
                    fam = base
                    role = 2 if cut == 4 else 3
                    tp = bt
            elif _has_suffix(s.name, "_created"):
                var bt = parsed.type_of(_drop(s.name, 8))
                if bt != "":
                    continue
        if role == 0 and tp == "histogram":
            continue  # a bare sample under a histogram TYPE is not valid
        var kind = _kind_of(tp)
        var sk = _scope_key(s)
        var sidx = 0
        for j in range(len(scope_keys)):
            if scope_keys[j] == sk:
                sidx = j
        if sk != "" and (len(scope_keys) == 0 or scope_keys[sidx] != sk):
            var sc = Scope("", "")
            for j in range(len(s.keys)):
                var k = s.keys[j]
                if k == "otel_scope_name":
                    sc.name = s.vals[j]
                elif k == "otel_scope_version":
                    sc.version = s.vals[j]
                elif k == "otel_scope_schema_url":
                    sc.schema_url = s.vals[j]
                elif k.startswith("otel_scope_"):
                    sc.attributes.append(
                        KeyValue(String(k[byte=11:]), AnyValue(s.vals[j]))
                    )
            scopes.append(sc^)
            scope_keys.append(sk)
            sidx = len(scopes) - 1
        var fkey = String(sidx) + "\x03" + fam
        var fi: Int
        if fkey in fam_index:
            fi = fam_index[fkey]
        else:
            fams.append(_Family(fam, kind, sidx))
            fi = len(fams) - 1
            fam_index[fkey] = fi
        var skip = ""
        if role == 1:
            skip = "le"
        elif kind == "summary" and role == 0:
            skip = "quantile"
        var attrs = _merged_labels(t, s, skip)
        var pk = _attr_key(attrs)
        var pi: Int
        if pk in fams[fi].index:
            pi = fams[fi].index[pk]
        else:
            var np = _Point()
            np.attrs = attrs^
            fams[fi].points.append(np^)
            pi = len(fams[fi].points) - 1
            fams[fi].index[pk] = pi
        if kind == "histogram" or kind == "summary":
            if role == 1:
                var le = s.label("le")
                if not le:
                    continue
                var bound = Float64("inf")
                var ls = le.value()
                if ls != "+Inf" and ls != "Inf" and ls != "+inf":
                    try:
                        bound = Float64(ls)
                    except:
                        continue
                fams[fi].points[pi].bounds.append(bound)
                fams[fi].points[pi].cum.append(s.value)
            elif role == 2:
                fams[fi].points[pi].sum = s.value
            elif role == 3:
                fams[fi].points[pi].count = s.value
                fams[fi].points[pi].has_count = True
            elif kind == "summary":
                var q = s.label("quantile")
                if q:
                    try:
                        fams[fi].points[pi].qs.append(Float64(q.value()))
                        fams[fi].points[pi].qv.append(s.value)
                    except:
                        pass
            if s.has_ts and not fams[fi].points[pi].has_ts:
                fams[fi].points[pi].has_ts = True
                fams[fi].points[pi].ts_ms = s.ts_ms
        else:
            fams[fi].points[pi].value = s.value
            fams[fi].points[pi].has_ts = s.has_ts
            fams[fi].points[pi].ts_ms = s.ts_ms

    var groups = List[MetricGroup]()
    for i in range(len(scopes)):
        groups.append(MetricGroup(res, scopes[i]))
    var target_attrs = _target_attrs(t)
    _sort_kv(target_attrs)
    _synthetic(
        groups[0],
        "up",
        "The scraping was successful",
        "",
        1.0 if up else 0.0,
        target_attrs,
        scrape_ns,
    )
    _synthetic(
        groups[0],
        "scrape_duration_seconds",
        "Duration of the scrape",
        "s",
        duration_s,
        target_attrs,
        scrape_ns,
    )
    var nsamples = Float64(len(parsed.samples))
    _synthetic(
        groups[0],
        "scrape_samples_scraped",
        "The number of samples the target exposed",
        "",
        nsamples,
        target_attrs,
        scrape_ns,
    )
    _synthetic(
        groups[0],
        "scrape_samples_post_metric_relabeling",
        "The number of samples remaining after metric relabeling was applied",
        "",
        nsamples,
        target_attrs,
        scrape_ns,
    )
    _synthetic(
        groups[0],
        "scrape_series_added",
        "The approximate number of new series in this scrape",
        "",
        Float64(new_series),
        target_attrs,
        scrape_ns,
    )

    for fi in range(len(fams)):
        ref f = fams[fi]
        var m: Metric
        if f.kind == "counter":
            m = Metric(f.name, MetricKind.SUM, Temporality.CUMULATIVE, True)
        elif f.kind == "histogram":
            m = Metric(f.name, MetricKind.HISTOGRAM, Temporality.CUMULATIVE)
        elif f.kind == "summary":
            m = Metric(f.name, MetricKind.SUMMARY)
        else:
            m = Metric(f.name, MetricKind.GAUGE)
        m.description = parsed.help_of(f.name)
        m.unit = parsed.unit_of(f.name)
        m.metadata.append(KeyValue("prometheus.type", AnyValue(f.kind)))
        for pi in range(len(f.points)):
            ref p = f.points[pi]
            if f.kind == "histogram":
                if len(p.bounds) == 0:
                    continue
                # sort buckets by bound
                var order = List[Int]()
                for k in range(len(p.bounds)):
                    order.append(k)
                for a in range(1, len(order)):
                    var b = a
                    while b > 0 and p.bounds[order[b - 1]] > p.bounds[order[b]]:
                        var tmp = order[b - 1]
                        order[b - 1] = order[b]
                        order[b] = tmp
                        b -= 1
                var dp = HistogramDataPoint(UInt64(0))
                var ts = scrape_ns
                if p.has_ts and t.honor_timestamps:
                    ts = UInt64(p.ts_ms) * 1_000_000
                dp.time_unix_nano = ts
                var prev = Float64(0)
                var total = Float64(0)
                var has_inf = False
                for k in range(len(order)):
                    var bound = p.bounds[order[k]]
                    var c = p.cum[order[k]]
                    dp.bucket_counts.append(
                        UInt64(Int(c - prev)) if c >= prev else UInt64(0)
                    )
                    prev = c
                    total = c
                    if bound == Float64("inf"):
                        has_inf = True
                    else:
                        dp.explicit_bounds.append(bound)
                if not has_inf:
                    var rest = (
                        p.count - prev if p.has_count
                        and p.count >= prev else Float64(0)
                    )
                    dp.bucket_counts.append(UInt64(Int(rest)))
                dp.count = UInt64(Int(p.count)) if p.has_count else UInt64(Int(total))
                dp.sum = p.sum
                dp.attributes = p.attrs.copy()
                m.histogram_points.append(dp^)
            elif f.kind == "summary":
                var sp = SummaryDataPoint(scrape_ns)
                if p.has_ts and t.honor_timestamps:
                    sp.time_unix_nano = UInt64(p.ts_ms) * 1_000_000
                sp.count = UInt64(Int(p.count))
                sp.sum = p.sum
                for k in range(len(p.qs)):
                    sp.quantiles.append(ValueAtQuantile(p.qs[k], p.qv[k]))
                sp.attributes = p.attrs.copy()
                m.summary_points.append(sp^)
            else:
                m.number_points.append(_number_point(p, scrape_ns, t.honor_timestamps))
        if m.point_count() > 0:
            groups[f.scope].metrics.append(m^)
    var b = Batch()
    for i in range(len(groups)):
        if len(groups[i].metrics) > 0:
            b.metrics.append(groups[i].copy())
    return b^


# ---- receiver --------------------------------------------------------------


def _auth_headers(sc: Node, mut t: ScrapeTarget) raises:
    if sc.has("basic_auth"):
        var ba = sc.get("basic_auth")
        var cred = ba.str_("username") + ":" + ba.str_("password")
        t.headers.append("Authorization: Basic " + _b64(cred.as_bytes()))
    if sc.has("bearer_token"):
        t.headers.append("Authorization: Bearer " + sc.str_("bearer_token"))
    if sc.has("authorization"):
        var a = sc.get("authorization")
        var ty = a.str_("type", "Bearer")
        t.headers.append("Authorization: " + ty + " " + a.str_("credentials"))


struct PrometheusReceiver(Receiver):
    var targets: List[ScrapeTarget]
    var scrapes: Int
    var failures: Int
    var last_error: String

    def __init__(out self):
        self.targets = List[ScrapeTarget]()
        self.scrapes = 0
        self.failures = 0
        self.last_error = ""

    @staticmethod
    def from_config(n: Node) raises -> PrometheusReceiver:
        var r = PrometheusReceiver()
        var cfg = n.get("config") if n.has("config") else n.copy()
        if not cfg.has("scrape_configs"):
            raise Error("prometheus receiver: config.scrape_configs is required")
        var scs = cfg.get("scrape_configs")
        for i in range(scs.size()):
            var sc = scs.at(i)
            var job = sc.str_("job_name")
            if job == "":
                raise Error(
                    "prometheus receiver: scrape_configs["
                    + String(i)
                    + "] needs job_name"
                )
            var interval = sc.dur_ms("scrape_interval", 60000)
            var timeout = sc.dur_ms("scrape_timeout", 10000)
            if timeout > interval:
                raise Error(
                    "prometheus receiver: job '"
                    + job
                    + "': scrape_timeout greater than scrape_interval"
                )
            var scheme = sc.str_("scheme", "http")
            if scheme != "http" and scheme != "https":
                raise Error(
                    "prometheus receiver: job '"
                    + job
                    + "': scheme must be http or https"
                )
            var path = sc.str_("metrics_path", "/metrics")
            if not path.startswith("/"):
                path = "/" + String(path)
            var tls = sc.get("tls_config")
            var secs = (timeout + 999) // 1000
            if secs < 1:
                secs = 1
            var statics = sc.get("static_configs")
            for k in range(statics.size()):
                var st = statics.at(k)
                var targets = st.str_list("targets")
                var labels = st.get("labels")
                for ti in range(len(targets)):
                    var t = ScrapeTarget()
                    t.job = job
                    t.address = targets[ti]
                    t.scheme = scheme
                    t.path = path
                    t.honor_labels = sc.bool_("honor_labels", False)
                    t.honor_timestamps = sc.bool_("honor_timestamps", True)
                    t.interval_ms = interval
                    t.timeout_ms = timeout
                    for li in range(len(labels.keys)):
                        t.label_keys.append(labels.keys[li])
                        t.label_vals.append(labels.items[li][].text)
                    _auth_headers(sc, t)
                    t.client = HttpClient(
                        verify=not tls.bool_("insecure_skip_verify", False),
                        ca_file=tls.str_("ca_file"),
                        timeout_secs=secs,
                        keep_alive=False,
                    )
                    r.targets.append(t^)
        return r^

    def start(mut self) raises:
        for i in range(len(self.targets)):
            self.targets[i].next_at = 0

    def fds(self, mut out: List[PollFd]):
        pass

    def service(mut self, ready: List[PollFd], mut inbox: List[Inbound]) raises:
        pass

    def complete(mut self, token: Int, accepted: Bool, message: String) raises:
        pass

    def scrape(mut self, i: Int, now_ms: Int) -> Batch:
        var t_start = mono_ms()
        var scrape_ns = wall_ns()
        var parsed = PText()
        var up = False
        var hdrs = self.targets[i].headers.copy()
        hdrs.append("Accept: text/plain;version=0.0.4;q=1,*/*;q=0.1")
        hdrs.append(
            "X-Prometheus-Scrape-Timeout-Seconds: "
            + String(self.targets[i].timeout_ms // 1000)
        )
        try:
            var resp = self.targets[i].client.get(self.targets[i].url(), hdrs)
            if resp.status != 200:
                raise Error("server returned HTTP status " + String(resp.status))
            parsed = parse_prom_text(String(from_utf8_lossy=Span(resp.body)))
            up = True
        except e:
            self.last_error = String(e)
            self.failures += 1
            parsed = PText()
        self.scrapes += 1
        var dur = Float64(mono_ms() - t_start) / 1000.0
        try:
            return convert_scrape(self.targets[i], parsed, up, scrape_ns, dur)
        except e:
            self.last_error = String(e)
            return Batch()

    def tick(mut self, now_ms: Int, mut inbox: List[Inbound]):
        for i in range(len(self.targets)):
            if self.targets[i].next_at <= now_ms:
                self.targets[i].next_at = now_ms + self.targets[i].interval_ms
                inbox.append(Inbound(self.scrape(i, now_ms), i))
                return  # one blocking scrape per tick

    def next_deadline_ms(self) -> Int:
        var best = -1
        for i in range(len(self.targets)):
            if best < 0 or self.targets[i].next_at < best:
                best = self.targets[i].next_at
        return best

    def finished(self) -> Bool:
        return False

    def shutdown(mut self):
        for i in range(len(self.targets)):
            self.targets[i].client.close()
