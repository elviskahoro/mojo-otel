"""Self metrics as Prometheus text (COL-1100..COL-1109): `service.telemetry.metrics`.

    metrics: {level: none|basic|normal|detailed, address: host:port}

(the real collector's `readers: [{pull: {exporter: {prometheus: {host, port}}}}]`
is accepted too). Served at `GET /metrics`. Names, types and labels follow the
real collector (v0.166, default Prometheus reader: no `_total` / unit suffixes, so `otelcol_process_uptime`, not `otelcol_process_uptime_seconds_total`):

    basic     process (uptime, cpu, memory), receiver accepted/refused/failed per
              (receiver, transport), exporter sent/send_failed/enqueue_failed
    normal    + exporter queue_size/capacity (exporter, data_type) and batch
              processor batch_send_size histogram and timeout/size triggers
    detailed  + processor incoming/outgoing items per (processor, otel_signal)

and `target_info{service_name,service_version,service_instance_id}`. The
differences from the real collector are listed in docs/collector.md."""

from std.ffi import external_call

from mojo_otel.collector.config import Kind
from mojo_otel.collector.engine import Engine
from mojo_otel.collector.stats import N_BOUNDS, batch_bounds
from mojo_otel.collector.tellog import COLLECTOR_NAME, COLLECTOR_VERSION
from mojo_otel.collector.processors import read_rss_bytes
from mojo_otel.collector.util import mono_ms


def _slurp(path: String) -> String:
    try:
        with open(path, "r") as f:
            return f.read()
    except:
        return ""


def process_rss_bytes() -> Int:
    """Resident set size (proc_pidinfo on macOS, /proc/self/statm elsewhere)."""
    return read_rss_bytes()


def process_cpu_seconds() -> Float64:
    """utime + stime from /proc/self/stat (100 ticks per second)."""
    var t = _slurp("/proc/self/stat")
    var close = -1
    var b = t.as_bytes()
    for i in range(len(b)):
        if b[i] == 41:
            close = i
    if close < 0:
        return 0.0
    var f = String(t[byte = close + 2 :]).split(" ")
    if len(f) < 13:
        return 0.0
    try:
        return Float64(Int(atol(String(f[11]))) + Int(atol(String(f[12])))) / 100.0
    except:
        return 0.0


def _status_kb(key: String) -> Int:
    for ln in _slurp("/proc/self/status").split("\n"):
        var l = String(ln)
        if l.startswith(key):
            var f = String(l[byte = key.byte_length() :]).split()
            if len(f) > 0:
                try:
                    return Int(atol(String(f[0]))) * 1024
                except:
                    return 0
    return 0


def _sig_name(sig: Int) -> String:
    return "log_records" if sig == 0 else ("spans" if sig == 1 else "metric_points")


def _otel_signal(sig: Int) -> String:
    return "logs" if sig == 0 else ("traces" if sig == 1 else "metrics")


def _esc(v: String) -> String:
    var o = String("")
    for c in v.as_bytes():
        if c == 92:
            o += "\\\\"
        elif c == 34:
            o += '\\"'
        elif c == 10:
            o += "\\n"
        else:
            o += chr(Int(c))
    return o


def _lbl(k: String, v: String) -> String:
    return k + '="' + _esc(v) + '"'


def render_metrics(
    engine: Pointer[Engine, MutAnyOrigin], level: Int, started_ms: Int
) -> String:
    var out = String("")
    var e = engine
    # ---- exporters ----
    if level >= 1:
        for fam in range(3):  # sent, send_failed, enqueue_failed
            for sg in range(3):
                var which = 2 if fam == 0 else (3 if fam == 1 else 1)
                var name = (
                    "otelcol_exporter_"
                    + (
                        "sent" if fam
                        == 0 else ("send_failed" if fam == 1 else "enqueue_failed")
                    )
                    + "_"
                    + _sig_name(sg)
                )
                var body = String("")
                for i in range(len(e[].exporters)):
                    ref sl = e[].exporters[i]
                    var v = e[].metrics.stats[sl.stat].sig[which * 3 + sg]
                    var served = False
                    for p in range(len(e[].pipelines)):
                        if e[].pipelines[p].signal == sg:
                            for k in range(len(e[].pipelines[p].exporters)):
                                if e[].pipelines[p].exporters[k] == i:
                                    served = True
                    if v > 0 or (fam == 0 and served):
                        body += (
                            name
                            + "{"
                            + _lbl("exporter", sl.id)
                            + "} "
                            + String(v)
                            + "\n"
                        )
                if body != "":
                    out += "# TYPE " + name + " counter\n" + body
    if level >= 1:
        var qs = String("")
        var qc = String("")
        for i in range(len(e[].exporters)):
            ref sl = e[].exporters[i]
            if not sl.queue_enabled:
                continue
            for sg in range(3):
                var served = False
                for p in range(len(e[].pipelines)):
                    if e[].pipelines[p].signal == sg:
                        for k in range(len(e[].pipelines[p].exporters)):
                            if e[].pipelines[p].exporters[k] == i:
                                served = True
                if served:
                    var lb = (
                        "{"
                        + _lbl("data_type", _otel_signal(sg))
                        + ","
                        + _lbl("exporter", sl.id)
                        + "}"
                    )
                    qs += (
                        "otelcol_exporter_queue_size"
                        + lb
                        + " "
                        + String(len(sl.queue))
                        + "\n"
                    )
                    qc += (
                        "otelcol_exporter_queue_capacity"
                        + lb
                        + " "
                        + String(sl.queue_size)
                        + "\n"
                    )
        if qc != "":
            out += "# TYPE otelcol_exporter_queue_capacity gauge\n" + qc
            out += "# TYPE otelcol_exporter_queue_size gauge\n" + qs
    # ---- process ----
    if level >= 1:
        out += (
            "# TYPE otelcol_process_cpu_seconds counter\notelcol_process_cpu_seconds "
            + String(process_cpu_seconds())
            + "\n"
        )
        out += (
            "# TYPE otelcol_process_memory_rss gauge\notelcol_process_memory_rss "
            + String(process_rss_bytes())
            + "\n"
        )
        out += (
            "# TYPE otelcol_process_runtime_heap_alloc_bytes"
            " gauge\notelcol_process_runtime_heap_alloc_bytes "
            + String(_status_kb("VmData:"))
            + "\n"
        )
        out += (
            "# TYPE otelcol_process_runtime_total_sys_memory_bytes"
            " gauge\notelcol_process_runtime_total_sys_memory_bytes "
            + String(_status_kb("VmSize:"))
            + "\n"
        )
        out += (
            "# TYPE otelcol_process_uptime counter\notelcol_process_uptime "
            + String(Float64(mono_ms() - started_ms) / 1000.0)
            + "\n"
        )
    # ---- processors ----
    if level >= 3:
        for dir in range(2):
            var name = (
                "otelcol_processor_"
                + ("incoming" if dir == 0 else "outgoing")
                + "_items"
            )
            var body = String("")
            for pi in range(len(e[].pipelines)):
                ref pl = e[].pipelines[pi]
                for s in range(len(pl.proc_stats)):
                    if pl.proc_types[s] == "batch":
                        continue  # the real batch processor has no incoming/outgoing items
                    ref st = e[].metrics.stats[pl.proc_stats[s]]
                    var v = st.sig[pl.signal]  # accepted = passed on
                    if dir == 0:
                        v += st.sig[3 + pl.signal]  # + refused
                    body += (
                        name
                        + "{"
                        + _lbl("otel_signal", _otel_signal(pl.signal))
                        + ","
                        + _lbl("processor", st.id)
                        + "} "
                        + String(v)
                        + "\n"
                    )
            if body != "":
                out += "# TYPE " + name + " counter\n" + body
    if level >= 2:
        var hb = String("")
        var tt = String("")
        var ts = String("")
        var mc = String("")
        var seen = List[String]()
        for pi in range(len(e[].pipelines)):
            ref pl = e[].pipelines[pi]
            for s in range(len(pl.proc_stats)):
                if pl.proc_types[s] != "batch":
                    continue
                ref st = e[].metrics.stats[pl.proc_stats[s]]
                var dup = False
                for k in range(len(seen)):
                    if seen[k] == st.id:
                        dup = True
                if dup:
                    continue
                seen.append(st.id)
                var lb = _lbl("processor", st.id)
                var cum = 0
                var bounds = batch_bounds()
                for b in range(N_BOUNDS):
                    cum += st.hist[b]
                    hb += (
                        "otelcol_processor_batch_batch_send_size_bucket{"
                        + lb
                        + ',le="'
                        + String(bounds[b])
                        + '"} '
                        + String(cum)
                        + "\n"
                    )
                hb += (
                    "otelcol_processor_batch_batch_send_size_bucket{"
                    + lb
                    + ',le="+Inf"} '
                    + String(st.hist_count)
                    + "\n"
                )
                hb += (
                    "otelcol_processor_batch_batch_send_size_sum{"
                    + lb
                    + "} "
                    + String(st.hist_sum)
                    + "\n"
                )
                hb += (
                    "otelcol_processor_batch_batch_send_size_count{"
                    + lb
                    + "} "
                    + String(st.hist_count)
                    + "\n"
                )
                if st.trig_timeout > 0:
                    tt += (
                        "otelcol_processor_batch_timeout_trigger_send{"
                        + lb
                        + "} "
                        + String(st.trig_timeout)
                        + "\n"
                    )
                if st.trig_size > 0:
                    ts += (
                        "otelcol_processor_batch_batch_size_trigger_send{"
                        + lb
                        + "} "
                        + String(st.trig_size)
                        + "\n"
                    )
                mc += "otelcol_processor_batch_metadata_cardinality{" + lb + "} 1\n"
        if hb != "":
            out += "# TYPE otelcol_processor_batch_batch_send_size histogram\n" + hb
            if ts != "":
                out += (
                    "# TYPE otelcol_processor_batch_batch_size_trigger_send counter\n"
                    + ts
                )
            out += "# TYPE otelcol_processor_batch_metadata_cardinality gauge\n" + mc
            if tt != "":
                out += (
                    "# TYPE otelcol_processor_batch_timeout_trigger_send counter\n" + tt
                )
    # ---- receivers ----
    if level >= 1:
        for fam in range(3):  # accepted, failed, refused
            for sg in range(3):
                var name = (
                    "otelcol_receiver_"
                    + (
                        "accepted" if fam
                        == 0 else ("failed" if fam == 1 else "refused")
                    )
                    + "_"
                    + _sig_name(sg)
                )
                var body = String("")
                for i in range(len(e[].metrics.stats)):
                    ref st = e[].metrics.stats[i]
                    if st.kind != Kind.RECEIVER:
                        continue
                    for t in range(3):
                        var a = st.tr[t * 6 + sg * 2]
                        var r = st.tr[t * 6 + 1 + sg * 2]
                        if a + r == 0:
                            continue
                        var v = a if fam == 0 else (0 if fam == 1 else r)
                        var tname = "" if t == 0 else ("grpc" if t == 1 else "http")
                        body += (
                            name
                            + "{"
                            + _lbl("receiver", st.id)
                            + ","
                            + _lbl("transport", tname)
                            + "} "
                            + String(v)
                            + "\n"
                        )
                if body != "":
                    out += "# TYPE " + name + " counter\n" + body
    out += "# TYPE target_info gauge\n"
    out += (
        "target_info{"
        + _lbl("service_instance_id", e[].metrics.log.instance_id)
        + ","
        + _lbl("service_name", COLLECTOR_NAME)
        + ","
        + _lbl("service_version", COLLECTOR_VERSION)
        + "} 1\n"
    )
    return out^
