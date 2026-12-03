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
"""

from std.ffi import external_call

from mojo_otel.grpc.client import GrpcChannel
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
    ):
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

    def _drop_stream(mut self):
        if self.channel:
            self.channel.value().close()
        self.channel = None

    def _ensure[S: OtapSource](mut self, mut src: S) raises:
        if self.channel:
            return
        var ch = GrpcChannel(
            self.host, self.port, self.use_tls, self.verify, self.ca_file,
            compression=self.compression,
        )
        ch.start_call(self.path)
        self.channel = Optional(ch^)
        src.reset()

    def send_all[S: OtapSource](mut self, mut src: S, sizes: List[Int]) raises:
        """Deliver batches 0..len(sizes)-1; sizes[i] is batch i's record count
        for the exported/dropped counters."""
        var n = len(sizes)
        var done = List[Bool]()
        for _ in range(n):
            done.append(False)
        var remaining = n
        var attempt = 0
        while remaining > 0:
            var failed = False
            var progress = False
            try:
                self._ensure(src)
                var ptr = 0
                var inflight_idx = List[Int]()
                var inflight_id = List[Int64]()
                var stop_sending = False
                while True:
                    while (
                        not stop_sending and len(inflight_idx) < self.max_inflight
                    ):
                        while ptr < n and done[ptr]:
                            ptr += 1
                        if ptr >= n:
                            break
                        var bar = src.encode_batch(ptr)
                        var msg = bar.encode()
                        self.channel.value().send_message(Span(msg))
                        inflight_idx.append(ptr)
                        inflight_id.append(bar.batch_id)
                        ptr += 1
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
            self._drop_stream()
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
            except:
                pass
        self._drop_stream()
