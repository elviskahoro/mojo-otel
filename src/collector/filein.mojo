"""File input for the `testdata` receiver (COL-1000..COL-1009): OTLP/JSON and
OTLP protobuf files as replayable batches.

Formats (auto-detected per file unless `format` is set):
- JSON lines: one OTLP/JSON Export*ServiceRequest per line (the real
  collector's `file` exporter output and the input of its `otlpjsonfile`
  receiver), or one plain (possibly pretty-printed) OTLP/JSON request body;
  the signal of each request comes from its `resourceLogs` / `resourceSpans` /
  `resourceMetrics` key.
- protobuf: a file holding one Export*ServiceRequest, or (`framing:
  delimited`, or a `.pbd` / `.delimited` file) a stream of varint-length
  prefixed requests. Protobuf carries no signal marker, so `signal` is required.
Each request becomes one Batch (one unit of replay).
"""

from std.ffi import external_call

from mojo_otel.collector.batch import Batch
from mojo_otel.collector.fileglob import expand_glob, sort_strings
from mojo_otel.collector.otlp_json_in import (
    decode_logs_json,
    decode_metrics_json,
    decode_traces_json,
)
from mojo_otel.collector.util import find_at, from_bytes, sub, trim
from mojo_otel.mem import Buf
from mojo_otel.otlp.proto_logs import decode_logs_request
from mojo_otel.otlp.proto_metrics import decode_metrics_request
from mojo_otel.otlp.proto_traces import decode_traces_request
from mojo_otel.sdk.metrics import MetricGroup


def file_wall_ns() -> UInt64:
    var b = Buf(16)
    _ = external_call["gettimeofday", Int32](b.addr(), 0)
    return UInt64(b.get_int(0)) * 1_000_000_000 + UInt64(b.get_int(8)) * 1000


def signal_of_json(text: String) -> Int:
    """0 logs, 1 traces, 2 metrics, -1 unknown (from the top-level key)."""
    var l = find_at(text, '"resourceLogs"')
    var t = find_at(text, '"resourceSpans"')
    var m = find_at(text, '"resourceMetrics"')
    if l >= 0 and (t < 0 or l < t) and (m < 0 or l < m):
        return 0
    if t >= 0 and (m < 0 or t < m):
        return 1
    if m >= 0:
        return 2
    return -1


def _json_batch(text: String, sig: Int) raises -> Batch:
    var b = Batch()
    if sig == 0:
        b.logs = decode_logs_json(text)
    elif sig == 1:
        b.spans = decode_traces_json(text)
    else:
        b.metrics = decode_metrics_json(text)
    return b^


def _pb_batch(data: Span[UInt8, _], sig: Int) raises -> Batch:
    var b = Batch()
    if sig == 0:
        b.logs = decode_logs_request(data)
    elif sig == 1:
        b.spans = decode_traces_request(data)
    else:
        b.metrics = decode_metrics_request(data)
    return b^


def _read_all(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _ends_with(s: String, suf: String) -> Bool:
    var n = s.byte_length()
    var m = suf.byte_length()
    return n >= m and sub(s, n - m, n) == suf


def load_file(
    path: String, signal: Int, format: String, framing: String, mut out: List[Batch]
) raises:
    """Decode `path` and append its requests to `out`. `signal` (-1 auto) selects
    the signal: required for protobuf, a filter for JSON. `format`: auto|json|proto."""
    var data = _read_all(path)
    var fmt = format
    if fmt == "auto":
        fmt = "json"
        if (
            _ends_with(path, ".pb")
            or _ends_with(path, ".pbd")
            or _ends_with(path, ".bin")
            or _ends_with(path, ".delimited")
        ):
            fmt = "proto"
        else:
            var first = -1
            for i in range(len(data)):
                var c = data[i]
                if c != 32 and c != 9 and c != 10 and c != 13:
                    first = Int(c)
                    break
            if first >= 0 and first != 123:  # not '{'
                fmt = "proto"
    if fmt == "proto":
        if signal < 0:
            raise Error(path + ": protobuf input needs `signal: logs|traces|metrics`")
        var delim = framing == "delimited" or (
            framing == "auto"
            and (_ends_with(path, ".pbd") or _ends_with(path, ".delimited"))
        )
        if not delim:
            out.append(_pb_batch(Span(data), signal))
            return
        var i = 0
        while i < len(data):
            var n = 0
            var shift = 0
            while True:
                if i >= len(data) or shift > 56:
                    raise Error(path + ": truncated length prefix")
                var c = Int(data[i])
                i += 1
                n |= (c & 0x7F) << shift
                shift += 7
                if c < 128:
                    break
            if i + n > len(data):
                raise Error(path + ": truncated message (want " + String(n) + " bytes)")
            out.append(_pb_batch(Span(data)[i : i + n], signal))
            i += n
        return
    var text = from_bytes(data)
    var whole = trim(text)
    if whole.byte_length() == 0:
        return
    var lines = List[String]()
    var start = 0
    var bytes = text.as_bytes()
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == 10:
            var ln = trim(sub(text, start, i))
            if ln.byte_length() > 0:
                lines.append(ln)
            start = i + 1
    var parsed = List[Batch]()
    try:
        for k in range(len(lines)):
            var sg = signal_of_json(lines[k])
            if sg < 0:
                raise Error("no resourceLogs/resourceSpans/resourceMetrics key")
            if signal >= 0 and sg != signal:
                continue
            parsed.append(_json_batch(lines[k], sg))
    except e:
        # a single pretty-printed document spans several lines
        var sg = signal_of_json(whole)
        if sg < 0 or len(lines) <= 1:
            raise Error(path + ": " + String(e))
        try:
            parsed = List[Batch]()
            if signal < 0 or sg == signal:
                parsed.append(_json_batch(whole, sg))
        except e2:
            raise Error(path + ": " + String(e2))
    for k in range(len(parsed)):
        out.append(parsed[k].copy())


def load_paths(
    patterns: List[String], signal: Int, format: String, framing: String
) raises -> List[Batch]:
    var files = List[String]()
    for p in range(len(patterns)):
        var m = expand_glob(patterns[p])
        sort_strings(m)
        for k in range(len(m)):
            files.append(m[k])
    if len(files) == 0:
        raise Error(
            "no file matches "
            + String(len(patterns))
            + " path pattern(s): "
            + patterns[0]
        )
    var out = List[Batch]()
    for i in range(len(files)):
        load_file(files[i], signal, format, framing, out)
    return out^


def rewrite_now(mut b: Batch, now_ns: UInt64):
    """Set the timestamps to `now_ns`, keeping durations (span end, metric
    start times) relative to it."""
    for g in range(len(b.logs)):
        for i in range(len(b.logs[g].records)):
            b.logs[g].records[i].time_unix_nano = now_ns
            b.logs[g].records[i].observed_time_unix_nano = now_ns
    for g in range(len(b.spans)):
        for i in range(len(b.spans[g].spans)):
            var s_t = b.spans[g].spans[i].start_time_unix_nano
            var e_t = b.spans[g].spans[i].end_time_unix_nano
            b.spans[g].spans[i].start_time_unix_nano = now_ns
            b.spans[g].spans[i].end_time_unix_nano = now_ns + (
                e_t - s_t if e_t >= s_t else UInt64(0)
            )
            for k in range(len(b.spans[g].spans[i].events)):
                var et = b.spans[g].spans[i].events[k].time_unix_nano
                b.spans[g].spans[i].events[k].time_unix_nano = now_ns + (
                    et - s_t if et >= s_t else UInt64(0)
                )
    for g in range(len(b.metrics)):
        for m in range(len(b.metrics[g].metrics)):
            ref mm = b.metrics[g].metrics[m]
            for i in range(len(mm.number_points)):
                var st = mm.number_points[i].start_time_unix_nano
                var tt = mm.number_points[i].time_unix_nano
                mm.number_points[i].time_unix_nano = now_ns
                if st != 0:
                    mm.number_points[i].start_time_unix_nano = now_ns - (
                        tt - st if tt >= st else UInt64(0)
                    )
            for i in range(len(mm.histogram_points)):
                var st = mm.histogram_points[i].start_time_unix_nano
                var tt = mm.histogram_points[i].time_unix_nano
                mm.histogram_points[i].time_unix_nano = now_ns
                if st != 0:
                    mm.histogram_points[i].start_time_unix_nano = now_ns - (
                        tt - st if tt >= st else UInt64(0)
                    )
            for i in range(len(mm.exp_histogram_points)):
                var st = mm.exp_histogram_points[i].start_time_unix_nano
                var tt = mm.exp_histogram_points[i].time_unix_nano
                mm.exp_histogram_points[i].time_unix_nano = now_ns
                if st != 0:
                    mm.exp_histogram_points[i].start_time_unix_nano = now_ns - (
                        tt - st if tt >= st else UInt64(0)
                    )
            for i in range(len(mm.summary_points)):
                var st = mm.summary_points[i].start_time_unix_nano
                var tt = mm.summary_points[i].time_unix_nano
                mm.summary_points[i].time_unix_nano = now_ns
                if st != 0:
                    mm.summary_points[i].start_time_unix_nano = now_ns - (
                        tt - st if tt >= st else UInt64(0)
                    )
