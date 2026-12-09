"""Shared OTAP gRPC stream (OTAP-STREAM-*): connect, send, ack, retry,
reconnect and schema reset for the log, metric and trace exporters.

`OtapStream.send_all` takes a list of sealed batches (via an `OtapSource`
that can encode batch i on demand) and delivers each exactly once to the
counters. Up to `max_inflight` batches are sent before their acks are read
(1 = lock-step); acks are matched by batch_id. On a transport failure or a
retryable nack the stream is dropped (after draining outstanding acks on a
nack), a new stream is opened, the source is reset (fresh encoder, schemas
re-sent) and every not-yet-acked batch is re-encoded and resent. Retries use
exponential backoff with jitter.

Delivery semantics (see docs/decisions.md, "Delivery semantics"): the default
is at-least-once. A batch whose ack was not received when the stream broke has
an unknown fate (the server may have processed it); it is resent and counted
in `duplicates_possible`. A retryable nack means the server did NOT accept the
batch, so resending it cannot duplicate. `at_most_once=True` instead drops
(counts in `dropped`) every unacked batch after a disconnect and never resends
it. The protocol has no server-side dedupe: batch_id is only echoed in the ack
and `headers` carries HPACK request metadata, not an idempotency key.
"""

from std.ffi import external_call

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.h2.hpack import Header
from mojo_otel.collector.util import mono_ms
from mojo_otel.proto.arrow import (
    BatchArrowRecords,
    BatchStatus,
    STATUS_ABORTED,
    STATUS_CANCELED,
    STATUS_DEADLINE_EXCEEDED,
    STATUS_OK,
    STATUS_RESOURCE_EXHAUSTED,
    STATUS_UNAVAILABLE,
)


def _retryable(code: Int) -> Bool:
    return (
        code == STATUS_UNAVAILABLE
        or code == STATUS_RESOURCE_EXHAUSTED
        or code == STATUS_DEADLINE_EXCEEDED
        or code == STATUS_ABORTED
        or code == STATUS_CANCELED
    )


trait OtapSource:
    """Encodes sealed batches; owns the per-stream encoder state."""

    def reset(mut self):
        """A new stream was opened: start a fresh encoder (schema reset)."""
        ...

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        ...


struct OtapStream(Movable):
    var host: String
    var port: Int
    var use_tls: Bool
    var ca_file: String
    var verify: Bool
    var path: String
    var max_retries: Int
    var max_inflight: Int
    var backoff_base_us: Int
    var backoff_max_us: Int
    var channel: Optional[GrpcChannel]
    var exported: Int
    var dropped: Int
    var reconnects: Int
    var compression: String  # "" or "gzip"
    var rng: UInt64
    var at_most_once: Bool
    var metadata: List[Header]  # request headers (headers:, basic auth)
    var timeout_secs: Int
    var max_lifetime_ms: Int  # 0: streams live until broken
    var started_ms: Int
    var unimplemented: Bool  # the server has no Arrow service (UNIMPLEMENTED)
    var rotations: Int
    var resent: Int  # batches sent again after an earlier send (any cause)
    var resend_unacked: Int  # batches whose ack was missing when a stream broke
    var duplicates_possible: Int  # of those, resent (server may hold a copy)

    def __init__(
        out self,
        host: String,
        port: Int,
        path: String,
        use_tls: Bool = False,
        ca_file: String = "",
        verify: Bool = True,
        max_retries: Int = 3,
        max_inflight: Int = 1,
        backoff_base_us: Int = 1000,
        backoff_max_us: Int = 50000,
        compression: String = "",
        at_most_once: Bool = False,
    ):
        self.at_most_once = at_most_once
        self.metadata = List[Header]()
        self.timeout_secs = 30
        self.max_lifetime_ms = 0
        self.started_ms = 0
        self.unimplemented = False
        self.rotations = 0
        self.resent = 0
        self.resend_unacked = 0
        self.duplicates_possible = 0
        self.host = host
        self.port = port
        self.path = path
        self.use_tls = use_tls
        self.ca_file = ca_file
        self.verify = verify
        self.max_retries = max_retries
        self.max_inflight = max_inflight if max_inflight > 0 else 1
        self.backoff_base_us = backoff_base_us
        self.backoff_max_us = backoff_max_us
        self.compression = compression
        self.channel = None
        self.exported = 0
        self.dropped = 0
        self.reconnects = 0
        self.rng = UInt64(88172645463325252 + port)

    def _backoff(mut self, attempt: Int):
        """Sleep base*2^(attempt-1) capped at max, with jitter in [d/2, d]."""
        if self.backoff_base_us <= 0:
            return
        var d = self.backoff_base_us
        for _ in range(attempt - 1):
            d *= 2
            if d >= self.backoff_max_us:
                break
        if d > self.backoff_max_us:
            d = self.backoff_max_us
        self.rng = self.rng * 6364136223846793005 + 1442695040888963407
        var j = Int((self.rng >> 33) % UInt64(d // 2 + 1))
        _ = external_call["usleep", Int32](UInt32(d - j))

    def rotate_if_old(mut self):
        """max_stream_lifetime: close the stream gracefully (half-close, wait
        for the server's status) so the server sees a clean end; the next send
        opens a fresh stream."""
        if (
            self.max_lifetime_ms > 0
            and self.channel
            and mono_ms() - self.started_ms >= self.max_lifetime_ms
        ):
            try:
                self.channel.value().close_send()
                self.channel.value().wait_status()
            except:
                pass
            self._drop_stream()
            self.rotations += 1

    def _drop_stream(mut self):
        if self.channel:
            self.channel.value().close()
        self.channel = None

    def _ensure[S: OtapSource](mut self, mut src: S) raises:
        if self.channel:
            return
        var ch = GrpcChannel(
            self.host,
            self.port,
            self.use_tls,
            self.verify,
            self.ca_file,
            timeout_secs=self.timeout_secs,
            compression=self.compression,
        )
        ch.start_call(self.path, 0, self.metadata)
        self.started_ms = mono_ms()
        self.channel = Optional(ch^)
        src.reset()

    def send_all[S: OtapSource](mut self, mut src: S, sizes: List[Int]) raises:
        """Deliver batches 0..len(sizes)-1; sizes[i] is batch i's record count
        for the exported/dropped counters."""
        self.rotate_if_old()
        var n = len(sizes)
        var done = List[Bool]()
        for _ in range(n):
            done.append(False)
        var sent_before = List[Bool]()  # sent on some stream already
        var unknown = List[Bool]()  # sent, ack missing when a stream broke
        for _ in range(n):
            sent_before.append(False)
            unknown.append(False)
        var remaining = n
        var attempt = 0
        while remaining > 0:
            var failed = False
            var progress = False
            var inflight_idx = List[Int]()
            try:
                self._ensure(src)
                var ptr = 0
                var inflight_id = List[Int64]()
                var stop_sending = False
                while True:
                    while not stop_sending and len(inflight_idx) < self.max_inflight:
                        while ptr < n and done[ptr]:
                            ptr += 1
                        if ptr >= n:
                            break
                        var bar = src.encode_batch(ptr)
                        var msg = bar.encode()
                        # Track before the write: a failed write may still
                        # have reached the server (unknown fate).
                        inflight_idx.append(ptr)
                        inflight_id.append(bar.batch_id)
                        if sent_before[ptr]:
                            self.resent += 1
                            if unknown[ptr]:
                                self.duplicates_possible += 1
                                unknown[ptr] = False
                        sent_before[ptr] = True
                        ptr += 1
                        self.channel.value().send_message(Span(msg))
                    if len(inflight_idx) == 0:
                        break
                    var reply = List[UInt8]()
                    if not self.channel.value().recv_message(reply):
                        failed = True
                        break
                    var st = BatchStatus.decode(Span(reply))
                    var pos = -1
                    for k in range(len(inflight_id)):
                        if inflight_id[k] == st.batch_id:
                            pos = k
                            break
                    if pos < 0:
                        failed = True
                        break
                    var idx = inflight_idx.pop(pos)
                    _ = inflight_id.pop(pos)
                    if st.status_code == STATUS_OK:
                        done[idx] = True
                        remaining -= 1
                        self.exported += sizes[idx]
                        progress = True
                    elif _retryable(st.status_code):
                        failed = True
                        stop_sending = True  # drain the other acks, then reset
                    else:
                        done[idx] = True
                        remaining -= 1
                        self.dropped += sizes[idx]
                        progress = True
            except:
                failed = True
            if not failed:
                break
            if self.channel and self.channel.value().status_code == 12:
                # UNIMPLEMENTED: no Arrow endpoint; the caller may downgrade
                self.unimplemented = True
                self._drop_stream()
                break
            self._drop_stream()
            # Batches still in flight have no ack: the server may or may not
            # have processed them.
            for k in range(len(inflight_idx)):
                var u = inflight_idx[k]
                self.resend_unacked += 1
                if self.at_most_once:
                    done[u] = True
                    remaining -= 1
                    self.dropped += sizes[u]
                else:
                    unknown[u] = True
            if remaining == 0:
                self.reconnects += 1
                break
            attempt = 0 if progress else attempt + 1
            if attempt > self.max_retries:
                for i in range(n):
                    if not done[i]:
                        self.dropped += sizes[i]
                break
            self.reconnects += 1
            self._backoff(attempt)

    def shutdown(mut self):
        if self.channel:
            try:
                self.channel.value().close_send()
                # graceful: wait for the server's status so it has seen the end
                # of the stream before the connection is closed
                self.channel.value().wait_status()
            except:
                pass
        self._drop_stream()
