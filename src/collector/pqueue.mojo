"""Persistent sending queue storage (COL-700..COL-709): the `file_storage`
extension plus the on-disk queue behind `sending_queue.storage`.

Layout (per exporter, per worker: `<directory>/worker-<i>/` when workers > 1):

    <exporter>.queue   append-only records, in enqueue order
    <exporter>.ack     append-only 8-byte little-endian "acked through" seqs

Record: magic u32 | seq u64 | len u32 | crc32(payload) u32 | payload.
Payload: sections `signal u8 (0 logs, 1 traces, 2 metrics) | len u32 | OTLP
protobuf Export*ServiceRequest`, so one queued batch is one record.

Recovery (`open`): read every record; seq <= the last complete ack entry is
already delivered and skipped. A torn tail (short or bad header) ends the scan
and the file is truncated there; a record with a good header but a bad CRC is
skipped and counted in `corrupt`. A crash between append and ack replays that
batch (at-least-once); a lost ack write is the same.

Compaction: when every record is acked both files are truncated; when dead
bytes exceed max(1 MiB, live bytes) the live records are rewritten to a temp
file that is renamed over the queue file. `max_bytes` bounds the queue file
(an append beyond it is refused, like a full queue).
"""

from std.ffi import external_call
from std.sys import CompilationTarget

from mojo_otel.collector.batch import Batch
from mojo_otel.mem import Buf
from mojo_otel.otlp.proto_logs import decode_logs_request, encode_logs_request
from mojo_otel.otlp.proto_metrics import decode_metrics_request, encode_metrics_request
from mojo_otel.otlp.proto_traces import decode_traces_request, encode_traces_request

comptime MAGIC = 0x4F54514C
comptime HDR = 20
comptime O_APPEND_CREAT_WR = 0x201 if CompilationTarget.is_macos() else 0x41  # O_WRONLY | O_CREAT (writes are positional: pwrite64)
comptime O_TRUNC_CREAT_WR = 0x601 if CompilationTarget.is_macos() else 0x241  # O_WRONLY | O_CREAT | O_TRUNC


def _c(s: String) -> List[UInt8]:
    var b = List[UInt8]()
    for x in s.as_bytes():
        b.append(x)
    b.append(0)
    return b^


def mkdir_p(path: String) raises:
    var cur = String("")
    var parts = path.split("/")
    var first = True
    for p in parts:
        if first and p == "":
            cur = "/"
            first = False
            continue
        first = False
        if p == "":
            continue
        if cur != "" and cur != "/":
            cur += "/"
        cur += String(p)
        var z = _c(cur)
        comptime atcwd = -2 if CompilationTarget.is_macos() else -100  # AT_FDCWD
        _ = external_call["mkdirat", Int32](
            Int32(atcwd), Int(z.unsafe_ptr()), Int32(0o700)
        )
        _ = z[0]
    var z = _c(path)
    var ok = external_call["access", Int32](Int(z.unsafe_ptr()), Int32(0)) == 0
    _ = z[0]
    if not ok:
        raise Error("cannot create directory " + path)


def _crc_table() -> List[UInt32]:
    var t = List[UInt32](capacity=256)
    for n in range(256):
        var c = UInt32(n)
        for _ in range(8):
            if c & 1 != 0:
                c = (c >> 1) ^ UInt32(0xEDB88320)
            else:
                c = c >> 1
        t.append(c)
    return t^


def crc32(table: List[UInt32], data: Span[UInt8, _]) -> UInt32:
    var c = UInt32(0xFFFFFFFF)
    for i in range(len(data)):
        c = table[Int((c ^ UInt32(data[i])) & 0xFF)] ^ (c >> 8)
    return c ^ UInt32(0xFFFFFFFF)


def _put(mut b: List[UInt8], v: Int, n: Int):
    for k in range(n):
        b.append(UInt8((v >> (8 * k)) & 0xFF))


def _get(b: Span[UInt8, _], off: Int, n: Int) -> Int:
    var v = 0
    for k in range(n):
        v |= Int(b[off + k]) << (8 * k)
    return v


def serialize_batch(batch: Batch) -> List[UInt8]:
    var out = List[UInt8]()
    if len(batch.logs) > 0 and batch.log_count() > 0:
        var p = encode_logs_request(batch.logs)
        out.append(0)
        _put(out, len(p), 4)
        out.extend(p^)
    if len(batch.spans) > 0 and batch.span_count() > 0:
        var p = encode_traces_request(batch.spans)
        out.append(1)
        _put(out, len(p), 4)
        out.extend(p^)
    if len(batch.metrics) > 0 and batch.point_count() > 0:
        var p = encode_metrics_request(batch.metrics)
        out.append(2)
        _put(out, len(p), 4)
        out.extend(p^)
    return out^


def deserialize_batch(data: Span[UInt8, _]) raises -> Batch:
    var b = Batch()
    var pos = 0
    while pos < len(data):
        if pos + 5 > len(data):
            raise Error("truncated section")
        var sig = Int(data[pos])
        var n = _get(data, pos + 1, 4)
        pos += 5
        if pos + n > len(data):
            raise Error("truncated section")
        var sec = data[pos : pos + n]
        if sig == 0:
            b.logs = decode_logs_request(sec)
        elif sig == 1:
            b.spans = decode_traces_request(sec)
        elif sig == 2:
            b.metrics = decode_metrics_request(sec)
        else:
            raise Error("bad signal tag")
        pos += n
    return b^


struct Recovered(Copyable, Movable):
    var seq: Int
    var batch: Batch

    def __init__(out self, seq: Int, var batch: Batch):
        self.seq = seq
        self.batch = batch^


struct PersistentQueue(Movable):
    var qpath: String
    var apath: String
    var fsync: Bool
    var max_bytes: Int
    var next_seq: Int
    var fd: Int
    var afd: Int
    var size: Int
    var asize: Int
    var live_seqs: List[Int]
    var live_lens: List[Int]
    var live_bytes: Int
    var table: List[UInt32]
    var corrupt: Int  # records skipped at recovery (bad CRC / undecodable)
    var torn: Int  # bytes of torn tail truncated at recovery
    var write_errors: Int

    def __init__(
        out self, dir: String, name: String, fsync: Bool, max_bytes: Int
    ) raises:
        mkdir_p(dir)
        self.qpath = dir + "/" + name + ".queue"
        self.apath = dir + "/" + name + ".ack"
        self.fsync = fsync
        self.max_bytes = max_bytes
        self.next_seq = 1
        self.fd = -1
        self.afd = -1
        self.size = 0
        self.asize = 0
        self.live_seqs = List[Int]()
        self.live_lens = List[Int]()
        self.live_bytes = 0
        self.table = _crc_table()
        self.corrupt = 0
        self.torn = 0
        self.write_errors = 0

    def _openfd(self, path: String, flags: Int) raises -> Int:
        var z = _c(path)
        var fd = -1
        comptime if CompilationTarget.is_macos():
            # openat(AT_FDCWD=-2): `open` clashes with the stdlib's own declaration.
            # Variadic `mode` must sit on the stack on Apple arm64 (see
            # server/sock.mojo `_fcntl`), hence the five dummy arguments.
            fd = Int(
                external_call["openat", Int32](
                    Int32(-2),
                    Int(z.unsafe_ptr()),
                    Int(flags),
                    Int(0),
                    Int(0),
                    Int(0),
                    Int(0),
                    Int(0),
                    Int(0o600),
                )
            )
        else:
            fd = Int(
                external_call["open64", Int32](
                    Int(z.unsafe_ptr()), Int32(flags), Int32(0o600)
                )
            )
        _ = z[0]
        if fd < 0:
            raise Error("cannot open " + path)
        return fd

    def _write_all(self, fd: Int, data: Span[UInt8, _], at: Int) -> Bool:
        var off = 0
        while off < len(data):
            var n = 0
            comptime if CompilationTarget.is_macos():
                n = Int(
                    external_call["pwrite", Int](
                        Int32(fd),
                        Int(data.unsafe_ptr()) + off,
                        len(data) - off,
                        at + off,
                    )
                )
            else:
                n = Int(
                    external_call["pwrite64", Int](
                        Int32(fd),
                        Int(data.unsafe_ptr()) + off,
                        len(data) - off,
                        at + off,
                    )
                )
            if n <= 0:
                return False
            off += n
        return True

    def recover(mut self) raises -> List[Recovered]:
        """Open (creating) the files and return the unacked batches in order."""
        var out = List[Recovered]()
        var acked = 0
        var ack = List[UInt8]()
        try:
            with open(self.apath, "r") as f:
                ack = f.read_bytes()
        except:
            pass
        var na = len(ack) // 8
        if na > 0:
            acked = _get(Span(ack), (na - 1) * 8, 8)
        var data = List[UInt8]()
        try:
            with open(self.qpath, "r") as f:
                data = f.read_bytes()
        except:
            pass
        var pos = 0
        var maxseq = acked
        var sp = Span(data)
        while pos + HDR <= len(data):
            if _get(sp, pos, 4) != MAGIC:
                break
            var seq = _get(sp, pos + 4, 8)
            var n = _get(sp, pos + 12, 4)
            var crc = _get(sp, pos + 16, 4)
            if n > (1 << 30) or pos + HDR + n > len(data):
                break
            var payload = sp[pos + HDR : pos + HDR + n]
            if seq > maxseq:
                maxseq = seq
            if Int(crc32(self.table, payload)) != crc:
                self.corrupt += 1
            elif seq > acked:
                try:
                    out.append(Recovered(seq, deserialize_batch(payload)))
                    self.live_seqs.append(seq)
                    self.live_lens.append(HDR + n)
                    self.live_bytes += HDR + n
                except:
                    self.corrupt += 1
            pos += HDR + n
        if pos < len(data):
            self.torn = len(data) - pos
        self.size = pos
        self.next_seq = maxseq + 1
        # drop the torn tail so new appends follow the last good record
        if self.torn > 0:
            var z = _c(self.qpath)
            _ = external_call["truncate", Int32](Int(z.unsafe_ptr()), Int(pos))
            _ = z[0]
        self.fd = self._openfd(self.qpath, O_APPEND_CREAT_WR)
        self.afd = self._openfd(self.apath, O_APPEND_CREAT_WR)
        self.asize = na * 8
        if len(ack) != na * 8:
            _ = external_call["ftruncate", Int32](Int32(self.afd), Int(self.asize))
        return out^

    def append(mut self, batch: Batch) -> Int:
        """Persist `batch`; returns its seq or -1 (disk limit / write error)."""
        var payload = serialize_batch(batch)
        var rec = List[UInt8](capacity=HDR + len(payload))
        var seq = self.next_seq
        _put(rec, MAGIC, 4)
        _put(rec, seq, 8)
        _put(rec, len(payload), 4)
        _put(rec, Int(crc32(self.table, Span(payload))), 4)
        rec.extend(payload^)
        if self.max_bytes > 0 and self.size + len(rec) > self.max_bytes:
            return -1
        if not self._write_all(self.fd, Span(rec), self.size):
            self.write_errors += 1
            # drop any partial record
            _ = external_call["ftruncate", Int32](Int32(self.fd), Int(self.size))
            return -1
        if self.fsync:
            _ = external_call["fsync", Int32](Int32(self.fd))
        self.next_seq += 1
        self.size += len(rec)
        self.live_seqs.append(seq)
        self.live_lens.append(len(rec))
        self.live_bytes += len(rec)
        return seq

    def ack(mut self, seq: Int):
        """The head record `seq` was delivered (or dropped for good)."""
        var ab = List[UInt8]()
        _put(ab, seq, 8)
        _ = self._write_all(self.afd, Span(ab), self.asize)
        self.asize += 8
        if len(self.live_seqs) > 0 and self.live_seqs[0] == seq:
            self.live_bytes -= self.live_lens[0]
            _ = self.live_seqs.pop(0)
            _ = self.live_lens.pop(0)
        if len(self.live_seqs) == 0:
            if self.size > 0:
                _ = external_call["ftruncate", Int32](Int32(self.fd), Int(0))
                self.size = 0
                _ = external_call["ftruncate", Int32](Int32(self.afd), Int(0))
                self.asize = 0
        elif self.size - self.live_bytes > max(1 << 20, self.live_bytes):
            self._rotate()

    def _rotate(mut self):
        """Rewrite the live records into a fresh file (atomic rename)."""
        try:
            var data = List[UInt8]()
            with open(self.qpath, "r") as f:
                data = f.read_bytes()
            var out = List[UInt8]()
            var pos = 0
            var sp = Span(data)
            while pos + HDR <= len(data):
                var n = _get(sp, pos + 12, 4)
                var seq = _get(sp, pos + 4, 8)
                if pos + HDR + n > len(data):
                    break
                if len(self.live_seqs) > 0 and seq >= self.live_seqs[0]:
                    out.extend(List[UInt8](sp[pos : pos + HDR + n]))
                pos += HDR + n
            var tmp = self.qpath + ".tmp"
            var tfd = self._openfd(tmp, O_TRUNC_CREAT_WR)
            var ok = self._write_all(tfd, Span(out), 0)
            _ = external_call["fsync", Int32](Int32(tfd))
            _ = external_call["close", Int32](Int32(tfd))
            if not ok:
                return
            var a = _c(tmp)
            var b = _c(self.qpath)
            var rc = external_call["rename", Int32](
                Int(a.unsafe_ptr()), Int(b.unsafe_ptr())
            )
            _ = a[0]
            _ = b[0]
            if rc != 0:
                return
            _ = external_call["close", Int32](Int32(self.fd))
            self.fd = self._openfd(self.qpath, O_APPEND_CREAT_WR)
            self.size = len(out)
            _ = external_call["ftruncate", Int32](Int32(self.afd), Int(0))
            self.asize = 0
        except:
            self.write_errors += 1

    def close(mut self):
        if self.fd >= 0:
            _ = external_call["close", Int32](Int32(self.fd))
            self.fd = -1
        if self.afd >= 0:
            _ = external_call["close", Int32](Int32(self.afd))
            self.afd = -1
