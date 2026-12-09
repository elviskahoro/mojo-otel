"""`filelog` receiver (COL-400..COL-439): tails files and emits log records.

Runs on the poll loop (no threads): every `poll_interval` it expands the
`include` globs, identifies files by a fingerprint of their first
`fingerprint_size` bytes (as the real receiver does, so a rename keeps the
offset and a copy-truncate does not re-read), reads what was appended since the
last committed offset, splits it into entries (newline or multiline), runs the
operator chain (`stanza.mojo`) and hands one batch per file to the pipeline.
Offsets are committed only when the pipeline accepted the batch; `offset_file`
persists them so a restart resumes.

Receiver contract: see receivers.mojo. Settings: docs/collector.md.
"""

from std.ffi import external_call
from std.os import stat
from std.os.path import basename, realpath

from mojo_otel.collector.batch import Batch, resource_same
from mojo_otel.collector.fileglob import expand_glob, glob_match, sort_strings
from mojo_otel.collector.receivers import Inbound, Receiver
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.stanza import Entry, Operator, run_chain
from mojo_otel.collector.util import from_bytes, hex_of, sub, trim
from mojo_otel.collector.yaml import Node
from mojo_otel.sdk.logger import now_unix_nano
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from mojo_otel.server.sock import PollFd

comptime SCOPE_NAME = (
    "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/filelogreceiver"
)
comptime SCOPE_VERSION = "0.166.0"
comptime READ_CHUNK = 4 * 1024 * 1024
comptime MAX_BATCH_ENTRIES = 5000


struct _Enc:
    comptime UTF8 = 0
    comptime UTF16LE = 1
    comptime UTF16BE = 2
    comptime LATIN1 = 3


def parse_size(n: Node, key: String, default: Int) raises -> Int:
    """`1048576`, `1MiB`, `512kb`, `2MB` (kb = 1000, kib = 1024) -> bytes."""
    if not n.has(key):
        return default
    var t = lower_ascii(n.str_(key))
    var b = t.as_bytes()
    var i = 0
    while i < len(b) and b[i] >= 48 and b[i] <= 57:
        i += 1
    if i == 0:
        raise Error("'" + key + "': bad size '" + t + "'")
    var v = Int(sub(t, 0, i))
    var unit = sub(t, i, t.byte_length())
    if unit == "" or unit == "b":
        return v
    if unit == "kb":
        return v * 1000
    if unit == "kib" or unit == "k":
        return v * 1024
    if unit == "mb":
        return v * 1000000
    if unit == "mib" or unit == "m":
        return v * 1048576
    if unit == "gb":
        return v * 1000000000
    if unit == "gib" or unit == "g":
        return v * 1073741824
    raise Error("'" + key + "': bad size unit '" + unit + "'")


def lower_ascii(s: String) -> String:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c + 32 if c >= 65 and c <= 90 else c)
    return from_bytes(out)


def _push_utf8(mut out: List[UInt8], cp: Int):
    if cp < 0x80:
        out.append(UInt8(cp))
    elif cp < 0x800:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    elif cp < 0x10000:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    else:
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))


def decode_text(raw: List[UInt8], a: Int, b: Int, enc: Int) -> String:
    """Decode raw[a:b] in `enc` to a UTF-8 String (invalid UTF-8 -> U+FFFD)."""
    if enc == _Enc.UTF8:
        return String(from_utf8_lossy=Span(raw)[a:b])
    var out = List[UInt8]()
    if enc == _Enc.LATIN1:
        for i in range(a, b):
            _push_utf8(out, Int(raw[i]))
        return from_bytes(out)
    var i = a
    while i + 1 < b:
        var u = (Int(raw[i]) | (Int(raw[i + 1]) << 8)) if enc == _Enc.UTF16LE else (
            (Int(raw[i]) << 8) | Int(raw[i + 1])
        )
        i += 2
        if u >= 0xD800 and u < 0xDC00 and i + 1 < b:
            var lo = (
                Int(raw[i]) | (Int(raw[i + 1]) << 8)
            ) if enc == _Enc.UTF16LE else ((Int(raw[i]) << 8) | Int(raw[i + 1]))
            if lo >= 0xDC00 and lo < 0xE000:
                u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00)
                i += 2
        if u >= 0xD800 and u < 0xE000:
            u = 0xFFFD
        _push_utf8(out, u)
    return from_bytes(out)


struct _Tracked(Copyable, Movable):
    var path: String
    var fp: List[UInt8]
    var offset: Int
    var records: Int
    var missed: Int
    var size_seen: Int
    var stall_since: Int
    var st_offset: Int
    var st_records: Int

    def __init__(out self, path: String, var fp: List[UInt8], offset: Int):
        self.path = path
        self.fp = fp^
        self.offset = offset
        self.records = 0
        self.missed = 0
        self.size_seen = -1
        self.stall_since = 0
        self.st_offset = offset
        self.st_records = 0


def _read_range(path: String, off: Int, n: Int) raises -> List[UInt8]:
    with open(path, "r") as f:
        _ = f.seek(off)
        return f.read_bytes(n)


def _starts_with(a: List[UInt8], p: List[UInt8]) -> Bool:
    """`a` starts with `p` (p non-empty)."""
    if len(p) == 0 or len(p) > len(a):
        return False
    for i in range(len(p)):
        if a[i] != p[i]:
            return False
    return True


struct FilelogReceiver(Receiver):
    var includes: List[String]
    var excludes: List[String]
    var start_at_end: Bool
    var poll_ms: Int
    var fp_size: Int
    var enc: Int
    var start_re: Regex
    var end_re: Regex
    var has_start: Bool
    var has_end: Bool
    var force_flush_ms: Int
    var inc_name: Bool
    var inc_path: Bool
    var inc_name_res: Bool
    var inc_path_res: Bool
    var inc_record: Bool
    var max_log_size: Int
    var max_files: Int
    var offset_file: String
    var ops: List[Operator]
    var extra_attrs: List[KeyValue]
    var extra_res: List[KeyValue]
    var tracked: List[_Tracked]
    var next_poll: Int
    var polled_once: Bool
    var dirty: Bool
    var last_persist: Int
    var backoff: Bool
    var more: Bool
    var errors: Int
    var emitted: Int
    var cur_name: String
    var cur_path: String
    var cur_rname: String
    var cur_rpath: String

    def __init__(out self) raises:
        self.includes = List[String]()
        self.excludes = List[String]()
        self.start_at_end = False
        self.poll_ms = 200
        self.fp_size = 1000
        self.enc = _Enc.UTF8
        self.start_re = Regex("")
        self.end_re = Regex("")
        self.has_start = False
        self.has_end = False
        self.force_flush_ms = 500
        self.inc_name = True
        self.inc_path = False
        self.inc_name_res = False
        self.inc_path_res = False
        self.inc_record = False
        self.max_log_size = 1048576
        self.max_files = 1024
        self.offset_file = ""
        self.ops = List[Operator]()
        self.extra_attrs = List[KeyValue]()
        self.extra_res = List[KeyValue]()
        self.tracked = List[_Tracked]()
        self.next_poll = 0
        self.polled_once = False
        self.dirty = False
        self.last_persist = 0
        self.backoff = False
        self.more = False
        self.errors = 0
        self.emitted = 0
        self.cur_name = ""
        self.cur_path = ""
        self.cur_rname = ""
        self.cur_rpath = ""

    @staticmethod
    def from_config(n: Node) raises -> FilelogReceiver:
        var r = FilelogReceiver()
        for i in range(len(n.keys)):
            var k = n.keys[i]
            var ok = (
                k == "include"
                or k == "exclude"
                or k == "start_at"
                or k == "poll_interval"
                or k == "fingerprint_size"
                or k == "encoding"
                or k == "multiline"
                or k == "include_file_name"
                or k == "include_file_path"
                or k == "include_file_name_resolved"
                or k == "include_file_path_resolved"
                or k == "include_file_record_number"
                or k == "max_log_size"
                or k == "max_concurrent_files"
                or k == "force_flush_period"
                or k == "operators"
                or k == "offset_file"
                or k == "storage"
                or k == "attributes"
                or k == "resource"
                or k == "acquire_fs_lock"
            )
            if not ok:
                raise Error("filelog: unsupported option '" + k + "'")
        r.includes = n.str_list("include")
        if len(r.includes) == 0:
            raise Error("filelog: 'include' must have at least one pattern")
        r.excludes = n.str_list("exclude")
        var sa = n.str_("start_at", "end")
        if sa != "beginning" and sa != "end":
            raise Error("filelog: start_at must be 'beginning' or 'end'")
        r.start_at_end = sa == "end"
        r.poll_ms = n.dur_ms("poll_interval", 200)
        if r.poll_ms <= 0:
            raise Error("filelog: poll_interval must be positive")
        r.fp_size = n.int_("fingerprint_size", 1000)
        if r.fp_size < 16:
            raise Error("filelog: fingerprint_size must be at least 16")
        var enc = lower_ascii(n.str_("encoding", "utf-8"))
        if enc == "utf-8" or enc == "utf8" or enc == "nop" or enc == "":
            r.enc = _Enc.UTF8
        elif enc == "utf-16le" or enc == "utf-16":
            r.enc = _Enc.UTF16LE
        elif enc == "utf-16be":
            r.enc = _Enc.UTF16BE
        elif enc == "latin1" or enc == "iso-8859-1" or enc == "latin-1":
            r.enc = _Enc.LATIN1
        else:
            raise Error("filelog: unsupported encoding '" + enc + "'")
        var ml = n.get("multiline")
        if ml.is_map():
            var sp = ml.str_("line_start_pattern")
            var ep = ml.str_("line_end_pattern")
            if sp != "" and ep != "":
                raise Error(
                    "filelog: multiline: only one of line_start_pattern and"
                    " line_end_pattern"
                )
            if sp != "":
                r.start_re = Regex(sp)
                r.has_start = True
            if ep != "":
                r.end_re = Regex(ep)
                r.has_end = True
        r.inc_name = n.bool_("include_file_name", True)
        r.inc_path = n.bool_("include_file_path", False)
        r.inc_name_res = n.bool_("include_file_name_resolved", False)
        r.inc_path_res = n.bool_("include_file_path_resolved", False)
        r.inc_record = n.bool_("include_file_record_number", False)
        r.max_log_size = parse_size(n, "max_log_size", 1048576)
        if r.max_log_size < 16:
            raise Error("filelog: max_log_size too small")
        r.max_files = n.int_("max_concurrent_files", 1024)
        if r.max_files < 1:
            raise Error("filelog: max_concurrent_files must be at least 1")
        r.force_flush_ms = n.dur_ms("force_flush_period", 500)
        r.offset_file = n.str_("offset_file")
        var at = n.get("attributes")
        for i in range(len(at.keys)):
            r.extra_attrs.append(KeyValue(at.keys[i], AnyValue(at.items[i][].text)))
        var rs = n.get("resource")
        for i in range(len(rs.keys)):
            r.extra_res.append(KeyValue(rs.keys[i], AnyValue(rs.items[i][].text)))
        var ops = n.get("operators")
        for i in range(ops.size()):
            r.ops.append(Operator.from_node(ops.at(i)))
        return r^

    # ---- persistence ----

    def start(mut self) raises:
        if self.offset_file == "":
            return
        var text = String()
        try:
            with open(self.offset_file, "r") as f:
                text = f.read()
        except:
            return
        for line in text.split("\n"):
            var parts = line.split(" ")
            if len(parts) != 3:
                continue
            var hexs = parts[0]
            var hb = hexs.as_bytes()
            var fp = List[UInt8]()
            var j = 0
            while j + 1 < len(hb):
                fp.append(UInt8(_hexv(hb[j]) * 16 + _hexv(hb[j + 1])))
                j += 2
            if len(fp) == 0:
                continue
            var t = _Tracked("", fp^, Int(parts[1]))
            t.records = Int(parts[2])
            t.st_offset = t.offset
            t.st_records = t.records
            self.tracked.append(t^)

    def _persist(mut self):
        if self.offset_file == "" or not self.dirty:
            return
        var body = String()
        for i in range(len(self.tracked)):
            ref t = self.tracked[i]
            body += (
                hex_of(t.fp) + " " + String(t.offset) + " " + String(t.records) + "\n"
            )
        var tmp = self.offset_file + ".tmp"
        try:
            with open(tmp, "w") as f:
                f.write(body)
            var a = _nul_terminated(tmp)
            var b = _nul_terminated(self.offset_file)
            var rc = external_call["rename", Int32](
                Int(a.unsafe_ptr()), Int(b.unsafe_ptr())
            )
            _ = a[0]  # keep the buffers alive across the call
            _ = b[0]
            if rc != 0:
                self.errors += 1
                print("filelog: cannot rename " + tmp + " to " + self.offset_file)
            self.dirty = False
        except e:
            self.errors += 1
            print(
                "filelog: cannot save offsets to " + self.offset_file + ": " + String(e)
            )

    # ---- contract ----

    def fds(self, mut out: List[PollFd]):
        pass

    def service(mut self, ready: List[PollFd], mut inbox: List[Inbound]) raises:
        pass

    def complete(mut self, token: Int, accepted: Bool, message: String) raises:
        if token < 0 or token >= len(self.tracked):
            return
        if accepted:
            self.tracked[token].offset = self.tracked[token].st_offset
            self.tracked[token].records = self.tracked[token].st_records
            self.dirty = True
        else:
            self.backoff = True

    def next_deadline_ms(self) -> Int:
        return self.next_poll

    def finished(self) -> Bool:
        return False

    def shutdown(mut self):
        self._persist()

    def tick(mut self, now_ms: Int, mut inbox: List[Inbound]):
        if now_ms < self.next_poll:
            return
        self.backoff = False
        self.more = False
        self._poll(now_ms, inbox)
        if self.backoff:
            self.next_poll = now_ms + 1000
        elif self.more:
            self.next_poll = now_ms
        else:
            self.next_poll = now_ms + self.poll_ms
        if self.dirty and now_ms - self.last_persist >= 1000:
            self._persist()
            self.last_persist = now_ms

    # ---- discovery ----

    def _candidates(self) -> List[String]:
        var all = List[String]()
        for i in range(len(self.includes)):
            var f = expand_glob(self.includes[i])
            for j in range(len(f)):
                all.append(f[j])
        sort_strings(all)
        var out = List[String]()
        for i in range(len(all)):
            if i > 0 and all[i] == all[i - 1]:
                continue
            var skip = False
            for e in range(len(self.excludes)):
                if glob_match(self.excludes[e], all[i]):
                    skip = True
                    break
            if not skip:
                out.append(all[i])
        return out^

    def _match(self, path: String, fp: List[UInt8], claimed: List[Bool]) -> Int:
        var any_i = -1
        for i in range(len(self.tracked)):
            if claimed[i]:
                continue
            if _starts_with(fp, self.tracked[i].fp):
                if self.tracked[i].path == path:
                    return i
                if any_i < 0:
                    any_i = i
        return any_i

    def _poll(mut self, now_ms: Int, mut inbox: List[Inbound]):
        var paths = self._candidates()
        var claimed = List[Bool]()
        for _ in range(len(self.tracked)):
            claimed.append(False)
        var first = not self.polled_once
        self.polled_once = True
        var work = List[Int]()  # tracked indexes to read, with their sizes
        var sizes = List[Int]()
        var n_open = 0
        for pi in range(len(paths)):
            if n_open >= self.max_files:
                break
            var path = paths[pi]
            var size = 0
            var fp = List[UInt8]()
            try:
                size = Int(stat(path).st_size)
                if size == 0:
                    continue
                fp = _read_range(path, 0, min(size, self.fp_size))
            except:
                self.errors += 1
                continue
            if len(fp) == 0:
                continue
            n_open += 1
            var ti = self._match(path, fp, claimed)
            if ti >= 0:
                claimed[ti] = True
                self.tracked[ti].path = path
                self.tracked[ti].missed = 0
                if len(fp) > len(self.tracked[ti].fp):
                    self.tracked[ti].fp = fp^
                    self.dirty = True
            else:
                var off = size if (first and self.start_at_end) else 0
                self.tracked.append(_Tracked(path, fp^, off))
                claimed.append(True)
                ti = len(self.tracked) - 1
                self.dirty = True
            work.append(ti)
            sizes.append(size)
        # age entries that no file matched (kept 3 polls for renames)
        var keep = List[_Tracked]()
        var remap = List[Int]()
        var expired = False
        for i in range(len(self.tracked)):
            if not claimed[i]:
                self.tracked[i].missed += 1
            if self.tracked[i].missed > 3 and self.tracked[i].path != "":
                expired = True
        if expired:
            self.dirty = True
            for i in range(len(self.tracked)):
                if self.tracked[i].missed > 3 and self.tracked[i].path != "":
                    remap.append(-1)
                else:
                    remap.append(len(keep))
                    keep.append(self.tracked[i].copy())
        if expired:
            self.tracked = keep^
            for w in range(len(work)):
                work[w] = remap[work[w]]
        for w in range(len(work)):
            self._read_file(work[w], sizes[w], now_ms, inbox)

    # ---- reading ----

    def _read_file(mut self, ti: Int, size: Int, now_ms: Int, mut inbox: List[Inbound]):
        if ti < 0:
            return
        var t = self.tracked[ti].copy()
        if size < t.offset:
            t.offset = 0  # truncated in place
            self.tracked[ti].offset = 0
            self.dirty = True
        if size == t.offset:
            self.tracked[ti].size_seen = size
            return
        var chunk = READ_CHUNK
        if self.max_log_size * 2 > chunk:
            chunk = self.max_log_size * 2
        var want = min(size - t.offset, chunk)
        var raw = List[UInt8]()
        try:
            raw = _read_range(t.path, t.offset, want)
        except:
            self.errors += 1
            return
        if len(raw) == 0:
            return
        var at_eof = t.offset + len(raw) >= size
        var flush = False
        if at_eof:
            if size != t.size_seen:
                self.tracked[ti].size_seen = size
                self.tracked[ti].stall_since = now_ms
            elif now_ms - self.tracked[ti].stall_since >= self.force_flush_ms:
                flush = True
        else:
            self.tracked[ti].size_seen = -1
        self.cur_path = t.path
        self.cur_name = String(basename(t.path))
        self.cur_rpath = t.path
        self.cur_rname = self.cur_name
        if self.inc_name_res or self.inc_path_res:
            try:
                self.cur_rpath = String(realpath(t.path))
                self.cur_rname = String(basename(self.cur_rpath))
            except:
                pass
        var ents = List[Entry]()
        var rec_no = t.records
        var consumed = self._scan(raw, t.offset == 0, flush, at_eof, ents, rec_no)
        if consumed == 0 and len(ents) == 0 and not at_eof and len(raw) >= chunk:
            # a single over-long token without a terminator: cut it
            rec_no = t.records
            consumed = self._scan(raw, t.offset == 0, True, at_eof, ents, rec_no)
        self.tracked[ti].st_offset = t.offset + consumed
        self.tracked[ti].st_records = rec_no
        if t.offset + consumed < size and (consumed > 0):
            self.more = True
        if len(ents) == 0:
            if consumed > 0:
                self.tracked[ti].offset = self.tracked[ti].st_offset
                self.tracked[ti].records = self.tracked[ti].st_records
                self.dirty = True  # nothing to deliver: commit now
            return
        var now_ns = now_unix_nano()
        var b = Batch()
        for i in range(len(ents)):
            var e = ents[i].copy()
            var rec = LogRecord("", 0)
            if e.body.kind == AnyValue.STR:
                rec.body = e.body.s
            else:
                rec.set_body(e.body)
            rec.observed_time_unix_nano = now_ns
            if e.has_ts:
                rec.time_unix_nano = e.ts
            rec.severity_number = e.sev_num
            rec.severity_text = e.sev_text
            rec.attributes = e.attrs.copy()
            var g = -1
            var res = Resource()
            res.attributes = e.res.copy()
            for k in range(len(b.logs)):
                if resource_same(b.logs[k].resource, res):
                    g = k
                    break
            if g < 0:
                b.logs.append(LogGroup(res, Scope(SCOPE_NAME, SCOPE_VERSION)))
                g = len(b.logs) - 1
            b.logs[g].records.append(rec^)
        self.emitted += len(ents)
        inbox.append(Inbound(b^, ti))

    def _emit(
        mut self,
        raw: List[UInt8],
        a: Int,
        b: Int,
        mut ents: List[Entry],
        mut rec_no: Int,
    ):
        var text = trim(decode_text(raw, a, b, self.enc))
        rec_no += 1  # empty tokens count too (as in the real receiver)
        if text.byte_length() == 0:
            return
        var e = Entry(text)
        if self.inc_name:
            e.attrs.append(KeyValue("log.file.name", AnyValue(self.cur_name)))
        if self.inc_path:
            e.attrs.append(KeyValue("log.file.path", AnyValue(self.cur_path)))
        if self.inc_name_res:
            e.attrs.append(KeyValue("log.file.name_resolved", AnyValue(self.cur_rname)))
        if self.inc_path_res:
            e.attrs.append(KeyValue("log.file.path_resolved", AnyValue(self.cur_rpath)))
        if self.inc_record:
            e.attrs.append(KeyValue("log.file.record_number", AnyValue(rec_no)))
        for i in range(len(self.extra_attrs)):
            e.attrs.append(self.extra_attrs[i].copy())
        for i in range(len(self.extra_res)):
            e.res.append(self.extra_res[i].copy())
        if run_chain(self.ops, e):
            ents.append(e^)

    def _scan(
        mut self,
        raw: List[UInt8],
        file_start: Bool,
        flush: Bool,
        at_eof: Bool,
        mut ents: List[Entry],
        mut rec_no: Int,
    ) -> Int:
        """Split `raw` into entries; returns the number of bytes consumed."""
        var w = 1 if (self.enc == _Enc.UTF8 or self.enc == _Enc.LATIN1) else 2
        var n = len(raw)
        n -= n % w
        var p = 0
        if file_start and w == 2 and n >= 2:
            if (self.enc == _Enc.UTF16LE and raw[0] == 0xFF and raw[1] == 0xFE) or (
                self.enc == _Enc.UTF16BE and raw[0] == 0xFE and raw[1] == 0xFF
            ):
                p = 2
        var consumed = p
        var multi = self.has_start or self.has_end
        var has_cur = False
        var cur_s = 0
        var cur_e = 0
        var ls = p
        var count = 0
        var done = False
        while not done:
            # find the end of the next line
            var le = -1
            var q = ls
            if w == 1:
                while q < n:
                    if raw[q] == 10:
                        le = q
                        break
                    q += 1
            else:
                while q + 1 < n:
                    if (
                        self.enc == _Enc.UTF16LE and raw[q] == 10 and raw[q + 1] == 0
                    ) or (
                        self.enc == _Enc.UTF16BE and raw[q] == 0 and raw[q + 1] == 10
                    ):
                        le = q
                        break
                    q += 2
            var nxt = 0
            if le >= 0:
                nxt = le + w
            elif flush and ls < n:
                le = n
                nxt = n
            else:
                break
            if not multi:
                var a = ls
                var cap = self.max_log_size - (self.max_log_size % w)
                if a == le:
                    self._emit(raw, a, a, ents, rec_no)
                while a < le:
                    var e = min(le, a + cap)
                    self._emit(raw, a, e, ents, rec_no)
                    count += 1
                    a = e
                consumed = nxt
            else:
                var line = decode_text(raw, ls, le, self.enc)
                if self.has_start:
                    var is_start = self.start_re.search(line)
                    if has_cur and is_start:
                        self._emit(raw, cur_s, cur_e, ents, rec_no)
                        count += 1
                        consumed = ls
                        cur_s = ls
                        cur_e = le
                    elif not has_cur:
                        has_cur = True
                        cur_s = ls
                        cur_e = le
                    else:
                        cur_e = le
                    if cur_e - cur_s > self.max_log_size:
                        var cut = cur_s + self.max_log_size - (self.max_log_size % w)
                        self._emit(raw, cur_s, cut, ents, rec_no)
                        count += 1
                        cur_s = cut
                        consumed = cut
                else:
                    if not has_cur:
                        has_cur = True
                        cur_s = ls
                    cur_e = le
                    if self.end_re.search(line) or cur_e - cur_s > self.max_log_size:
                        self._emit(raw, cur_s, cur_e, ents, rec_no)
                        count += 1
                        has_cur = False
                        consumed = nxt
            ls = nxt
            if count >= MAX_BATCH_ENTRIES:
                done = True
        if multi and has_cur and flush and at_eof and ls >= n:
            self._emit(raw, cur_s, cur_e, ents, rec_no)
            consumed = n
        return consumed


def _nul_terminated(s: String) -> List[UInt8]:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c)
    out.append(0)
    return out^


def _hexv(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return 0
