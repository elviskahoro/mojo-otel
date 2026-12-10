"""Per gRPC stream OTAP decoder state (OTAP-DEC-*) and payload collection.

An Arrow IPC stream is identified by (payload type, schema_id) (spec 4.4). The
state keeps one `IpcReader` per such pair: schemas and dictionaries persist
across batches; a new schema_id for a payload type starts a fresh reader (a
schema reset). To bound memory only the newest `KEEP` readers of each payload
type are kept (schema ids are never reused by well-behaved senders).
"""

from mojo_otel.arrow.reader import IpcReader, RecordBatch
from mojo_otel.proto.arrow import (
    ArrowPayload,
    BatchArrowRecords,
    BatchStatus,
    STATUS_OK,
    STATUS_INVALID_ARGUMENT,
)

comptime KEEP = 4


struct OtapDecodeState(Movable):
    """Decoder state of one gRPC stream (one signal). Not shared between
    streams: batch ids, schemas and dictionaries are per stream."""

    var readers: List[IpcReader]
    var types: List[Int]
    var ids: List[String]
    var resets: Int  # schema resets seen (a payload type got a new schema_id)
    var batches: Int  # BatchArrowRecords decoded successfully
    var budget_addr: Int  # SEC-100: shared decoded-bytes budget, 0 = none

    def __init__(out self):
        self.readers = List[IpcReader]()
        self.types = List[Int]()
        self.ids = List[String]()
        self.resets = 0
        self.batches = 0
        self.budget_addr = 0

    def _index(mut self, ptype: Int, schema_id: String) -> Int:
        var count = 0
        var oldest = -1
        for i in range(len(self.readers)):
            if self.types[i] == ptype:
                if self.ids[i] == schema_id:
                    return i
                count += 1
                if oldest < 0:
                    oldest = i
        if count > 0:
            self.resets += 1
        if count >= KEEP:
            # Drop the oldest reader of this payload type.
            _ = self.readers.pop(oldest)
            _ = self.types.pop(oldest)
            _ = self.ids.pop(oldest)
        var rd = IpcReader()
        rd.budget_addr = self.budget_addr
        self.readers.append(rd^)
        self.types.append(ptype)
        self.ids.append(schema_id)
        return len(self.readers) - 1

    def read_payload(
        mut self, ptype: Int, schema_id: String, record: List[UInt8]
    ) raises -> List[RecordBatch]:
        """Feed one payload's IPC bytes to its stream reader."""
        var i = self._index(ptype, schema_id)
        return self.readers[i].read(record)


struct Payloads(Movable):
    """Record batches of one BatchArrowRecords, by payload type."""

    var types: List[Int]
    var batches: List[RecordBatch]

    def __init__(out self):
        self.types = List[Int]()
        self.batches = List[RecordBatch]()

    def find(self, ptype: Int) -> Int:
        for i in range(len(self.types)):
            if self.types[i] == ptype:
                return i
        return -1


def read_payloads(
    bar: BatchArrowRecords, mut state: OtapDecodeState, allowed: List[Int]
) raises -> Payloads:
    """Read every payload into `state` (all of them, even after an error, so
    that the delta dictionaries of the stream stay in step), then raise the
    first error. A payload without a record batch (schema only) is skipped; a
    type may appear once; types outside `allowed` are rejected."""
    var out = Payloads()
    var err = String("")
    for p in range(len(bar.arrow_payloads)):
        ref pl = bar.arrow_payloads[p]
        var ok = False
        for k in range(len(allowed)):
            if allowed[k] == pl.type:
                ok = True
        try:
            var bs = state.read_payload(pl.type, pl.schema_id, pl.record)
            if not ok:
                raise Error("payload type " + String(pl.type) + " not allowed here")
            if out.find(pl.type) >= 0:
                raise Error("payload type " + String(pl.type) + " sent twice")
            if len(bs) > 1:
                raise Error("payload type " + String(pl.type) + " has several batches")
            if len(bs) == 1:
                out.types.append(pl.type)
                out.batches.append(bs[0].copy())
        except e:
            if err.byte_length() == 0:
                err = String(e)
            if err.byte_length() == 0:
                err = String("decode error")
    if err.byte_length() > 0:
        raise Error(err)
    state.batches += 1
    return out^


def status_ok(bar: BatchArrowRecords) -> BatchStatus:
    """The OK BatchStatus for a decoded batch."""
    var s = BatchStatus()
    s.batch_id = bar.batch_id
    s.status_code = STATUS_OK
    return s^


def status_invalid(bar: BatchArrowRecords, message: String) -> BatchStatus:
    """The INVALID_ARGUMENT BatchStatus for a batch that failed to decode."""
    var s = BatchStatus()
    s.batch_id = bar.batch_id
    s.status_code = STATUS_INVALID_ARGUMENT
    s.status_message = message
    return s^
