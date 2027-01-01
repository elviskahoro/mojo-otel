# Decisions and spec notes

## AnyValue `type` codes (OTAP)

`docs/otap-spec.md` contradicts itself. The attribute tables in section 5.4
list 1=String, 2=Bool, 3=Int, 4=Double, 5=Bytes, 6=Array, 7=Map. Section 5.5.1
lists 1=str, 2=int, 3=double, 4=bool, 5=map, 6=slice, 7=bytes.

We follow the reference implementation
(`rust/otap-dataflow/crates/pdata/src/otlp/attributes.rs`, `AttributeValueType`)
and section 5.5.1: Empty=0, Str=1, Int=2, Double=3, Bool=4, Map=5, Slice=6,
Bytes=7. AnyValue is not an Arrow union: it is separate `str`/`int`/`double`/
`bool`/`bytes`/`ser` columns selected by `type`.

## Toolchain

Newest Mojo, nightly 1.3 line (`mojo = "*"` on the max-nightly channel), pinned by
`pixi.lock`. Stable 1.2.0 is unsupported: 1.3 replaced `UnsafePointer`/`alloc`
(see `src/mem.mojo`).

### Mojo 1.3 notes

- `alloc` returns an owning `Allocation` (a linear type): hold it as
  `ManagedAllocation` (`Buf` in `src/mem.mojo`). Pass addresses to C as `Int`.
- `String.as_c_string_span()` mutates (adds the NUL); use `mem.cstr(mut s)`.
- A value is destroyed after its last use, i.e. before a C call that only
  received its address: keep it alive with a later use (`_ = x.byte_length()`).
  This broke `connect()` until fixed.
- `String.find` returns `Optional[Int]`.

## Transport layers

- `net.mojo`: libc sockets, TLS via the OpenSSL shipped in `$CONDA_PREFIX`.
  `Conn` takes either a strict single ALPN protocol (legacy) or an ALPN
  preference list (`alpn_list="h2,http/1.1"`); in list mode the handshake
  never fails on mismatch and `Conn.negotiated_alpn` reports the peer's
  selection ("" = none selected).
- `http/`: HTTP/1.1 client, used for OTLP/HTTP (JSON) as a fallback. It now
  also hosts the unified general-purpose client (`http/general.mojo`,
  issue #99): `GeneralHttpClient` is the one call site generated API
  clients use — ALPN-negotiated HTTP/2 with HTTP/1.1 fallback over TLS,
  h2c prior knowledge as a plaintext opt-in, per-origin connection pools
  for both versions, redirects (method rewriting, cross-origin
  `Authorization` stripping, loop cap), streaming request/response bodies
  (`ResponseStream` / `H2ResponseStream`, bounded h2 receive buffering via
  `H2Client.bounded_recv` + `take_on`), granular timeouts/deadline, an
  opt-in idempotent-only retry helper, structured errors via
  `HttpErrorKind` + `http_error_kind` (the codebase still raises
  `Error(String)`), gzip/zstd request compression (`request_compression`),
  and an incremental SSE parser (`SseParser`) over either streaming
  primitive. Placement stays in `mojo_otel.http` rather than a new
  `mojo-http` package: it shares net/h2/TLS/zstd and the OTLP exporters
  keep using the legacy `HttpClient` unchanged. HTTP/3 is a non-goal;
  cookies are the caller's job. The deferred P2 items of issue #99
  (now closed) are promotion decisions, not builds: a full RFC 6455
  WebSocket client already exists at `opamp/ws.mojo`, coupled to OpAMP
  framing, so no second client lives in `http/` — extract its transport
  half into `http/websocket.mojo` (and re-point OpAMP, byte-identical)
  only when a second consumer (a generated mojo-openapi client, a
  warp-server client mode) actually needs one; mojo-warp-server's own
  `wsproto.mojo` is the server half, not such a consumer. Brotli is
  skipped: it is never advertised, zstd already covers request
  compression, and it needs a new pinned dependency — revisit only for
  a named consumer or test corpus, mirroring `src/zstd.mojo`.
  Concurrency is the cooperative
  single-threaded model (h2 multiplexing + the 1.1 pool), no async API.
- `h2/`, `grpc/`, `proto/`: gRPC over HTTP/2 for OTAP, plus the generic
  `open_call` stream machinery the unified client builds on.
- `arrow/`: Arrow IPC stream writer.
- `otap/`: maps SDK data to OTAP tables.

## Metrics: exemplars and METRIC_ATTRS

- Exemplar `parent_id` is quasi-delta encoded exactly as the Go receiver's
  `ExemplarParentIdDecoder` decodes it (equality on `int_value` /
  `double_value`; an exemplar with no value always deltas). Rows are sorted per
  spec 6.4.3 (`ExemplarTable.batch`): no value, then int values ascending, then
  double values ascending, then data point id, so equal values form runs of
  small deltas (a value shared by many data points costs 0/1 per row). Exemplar
  ids (and `*_EXEMPLAR_ATTRS` parents) are assigned after sorting. The order of
  exemplars inside one data point is therefore the value order, not the input
  order (exemplars are a set; verified against the Collector, which keeps row
  order).
- `METRIC_ATTRS` (26) is implemented (`OtapMetricsEncoder.emit_metric_attrs`,
  from `Metric.metadata`) and **on by default**: the Rust otap-dataflow engine
  is the target receiver (decision on issue #4). The Go otelarrow receiver
  (`RelatedDataFrom`) fails the whole batch with an unknown payload type
  (re-tested on contrib v0.167.0 / otel-arrow go v0.60.4; upstream
  open-telemetry/otel-arrow#5005), so set `emit_metric_attrs = False` when
  sending to it. `E2E-GAP-005` (`tests/test_e2e_modelgaps.mojo`) stays as a
  tripwire that fails once the Go receiver accepts it.
- Rust receiver (`scripts/build_dfe.sh`): `E2E-DFE-001`
  (`tests/test_e2e_dfe_metric_attrs.mojo`) checks one `metadata` entry per
  metric with dictionaries on. Two upstream bugs were fixed on the fork branch
  `elviskahoro/otel-arrow@metrics-attrs-fixes` (open-telemetry/otel-arrow#5160
  fixes #5158 and #5159): the file exporter built views over still
  delta-encoded ids (metadata duplicated across metrics), and the exemplar
  `int_value` accessor rejected `Dict(u8/u16)` (spec 5.3.6 allows it). Until
  #5160 is released, `build_dfe.sh` builds the fork.
- Metric type codes follow pmetric (Gauge 1, Sum 2, Histogram 3,
  ExponentialHistogram 4, Summary 5). `flags` is null when 0.

## Dictionary encoding (OTAP spec 4.2, 4.3, 5)

- `Table.payload` (`src/otap/common.mojo`) post-processes a plain batch: columns
  listed in a `DictSpec` list (per payload type, from the "Optimized Encodings"
  column) become `Dictionary<UIntN, T>`. Width: u8 up to 256 distinct values,
  u16 up to 65536, plain above. `str`/`bytes`/`ser`/`body.*` are Dict(u16)
  only (spec). Dictionaries persist across batches as delta dictionaries.
- Integer dictionaries: `Dictionary<UIntN, Int32|Int64>` for `severity_number`
  (Int32, u8/u16), `body.int` and attribute `int` (Int64, u16 only),
  `status.code` (Int32), exemplar `int_value` (Int64, u8/u16). `DictSpec` picks
  them by the column type; values are stored as little-endian bytes
  (`DictValues.integer`, `DictBuilder.integer`, `dict_int_field`), same width
  rules, schema ids and resets as string dictionaries. The real Collector
  decodes them (E2E-IDICT-001).
- Delta cost: `Table` remembers how many entries of each dictionary were sent in
  the current stream; `DictValues.offset` lets it hand the writer only the new
  tail (the writer rejects a tail when a full dictionary is needed), so a batch
  costs O(new entries), not O(dictionary size). `DictBuilder.dictionary()` still
  returns the full dictionary (offset 0).
- EOS: not sent when a stream is abandoned at a schema reset. OTAP streams are
  keyed by schema_id on the receiver; a reset never reuses an id, so the old
  reader is simply never fed again and is freed with the gRPC stream. An EOS
  payload under the old id carries no record and is not defined by the OTAP
  spec; its effect on the Go receiver was not tested, so it is not sent. The
  exporter's `shutdown` closes the gRPC stream, which ends every IPC stream.
- A width change is a schema reset: the `schema_id` is `<base>/<w1>.<w2>...`
  (per-column widths, `p` = plain), a new `StreamWriter` sends a fresh schema,
  dictionaries restart from the current batch. Widths never shrink, so a
  schema_id is never reused (the receiver keys IPC streams by type + id). The
  old stream is simply abandoned (no EOS is sent for it, see below).
- Not dictionary encoded: `span_id` in SPANS (unique per span, a dictionary only
  adds bytes), `parent_id` (quasi-delta), and the Int64 data point values.
- A server must decode a payload before nacking it (the Go receiver does), or
  later delta dictionaries of the same stream cannot be resolved.

## zlib, gzip and HTTP client features

- `src/zlib.mojo` binds the conda `libz.so.1` with `RTLD_NOW | RTLD_DEEPBIND`:
  Mojo's `libLLVMSupport` exports its own zlib, and without DEEPBIND libz's
  internal `deflateInit_ -> deflateInit2_` call binds to it and the deflate
  state is corrupt (`Z_STREAM_ERROR`). Compression uses the 4-arg
  `deflateInit_` and wraps the raw deflate body in a gzip header/CRC-32/ISIZE
  (byte-identical to zlib's windowBits=31 output); decompression uses
  `inflateInit2_(31)` with an output cap.
- gRPC: `compression="gzip"` (channel or `start_call`) sets flag byte 1 and
  `grpc-encoding: gzip`; gzip replies are always decoded.
- HTTP: `HttpClient` reuses one connection per origin and reconnects once if an
  idle connection was closed. `Conn.__init__` ignores SIGPIPE so a write to a
  closed socket is an error, not process death. Proxies: explicit `proxy=` or
  `HTTP(S)_PROXY`/`NO_PROXY`; loopback destinations bypass env proxies (as in
  Go). Retry-After accepts delta-seconds and IMF-fixdate.

## Resource/scope groups, scopes, splitting, empty values, optional columns

- `LogGroup`, `SpanGroup`, `MetricGroup` hold records of one (resource, scope).
  Encoders assign `resource.id` / `scope.id` 0, 1, 2.. per non-empty group
  (delta encoded: 1 on the first row of a later group, else 0) and emit
  RESOURCE_ATTRS and SCOPE_ATTRS keyed by them. `Scope.attributes`,
  `schema_url`, `dropped_attributes_count` and `Resource.schema_url` /
  `dropped_attributes_count` are additive fields.
- `Span.scope` / `Metric.scope` (+ `has_scope`) are set by `Tracer` / `Meter`;
  the exporter traits are unchanged. `emit` routes a scoped item to the group
  of (constructor resource, scope), created on first use (`Scope.same_as`);
  unscoped items go to group 0 (default `mojo-otel` scope).
  `MeterProvider.meter(name, version="")`, `Meter(name, version="")`.
- Span ids are u16: `OtapTraceExporter` splits a sealed batch above 65535
  spans into several BatchArrowRecords (`split_span_groups`,
  `OtapTracesEncoder.encode_all`); `encode` still raises above 65535.
- `AnyValue.empty()` (kind EMPTY): OTAP type 0 with null value columns (never
  quasi-delta encoded), OTLP/JSON `{}`, CBOR null. OTLP has no unsigned 64-bit
  integer, so `AnyValue.from_u64` keeps values above Int64.MAX as a decimal
  string; `AnyValue.INT` and CBOR ints are signed 64-bit (Int64.MIN/MAX verified).
- Optional SPANS columns (dropped_*_count, flags, schema_url,
  resource.schema_url / dropped_attributes_count, scope.dropped_attributes_count)
  appear when first non-zero and then stay (null when zero). The column set is
  part of the base schema id (`spans-v1+<letters>`); `Table.payload` starts a
  fresh IPC stream when the base id changes. Span-level schema_url does not
  exist in OTLP (it is the scope's).

## Implicit span context (#18)

- No globals in Mojo, so the current-span stack lives in the `TracerProvider`'s
  shared state (`_Shared.ctx_stack`); all `Tracer`s of one provider see it.
  Single threaded.
- `Tracer.start_span(name, kind, parent, attributes, links)`: valid `parent`,
  else `tracer.current()`, else a new trace. `start_root_span` forces a new
  trace. `with tracer.in_span("x") as span:` starts a child of the current
  span, makes it current, records a raised error and ends it.
  `with tracer.use_span(ctx):` activates a remote/other context.
  Both pop on exit, including on error.
- Sampler: `Sampler.decide(parent, trace_id, name, kind, attributes, links)`
  returns `DROP`, `RECORD_ONLY_DECISION` or `RECORD_AND_SAMPLE`.
  RECORD_ONLY spans record attributes/events and carry flags 0 (not sampled in
  `traceparent`) but are never exported (`record_only_count()`).
  `Sampler.record_only()`, `Sampler.by_attribute(key, value, decision)`.
  Parent-based drops when the parent is not sampled. `should_sample` (Bool)
  is kept.
- `normalize_tracestate` / `is_valid_tracestate` follow W3C: <= 32 members,
  `key=value` syntax (simple and `tenant@system` keys, value 1..256 printable
  chars without `,`/`=`, no trailing space), no duplicate keys, optional
  whitespace trimmed. `parse_traceparent` / `extract_context` discard an
  invalid `tracestate` (the traceparent still applies), per the spec.

## Background export (#20): cooperative `tick()`, no thread

Investigated raw pthreads (the tui repo's `tea/ffi.mojo` spike; Mojo 1.3 has no
usable stdlib thread/mutex for this). A `BackgroundFlusher` thread is not
safe here:

- `Telemetry` is `Movable` and its exporters are plain fields used directly
  (`t.logger.info(..)`, `reader`, `MeterProvider`). A flusher thread would need
  a stable pointer to them (a move invalidates it) and every emit path would
  need the same mutex; `Logger`/`BatchSpanProcessor`/`MetricReader` are
  generic non-Copyable structs with no lock.
- tui learnings: passing a function value through a generic into
  `pthread_create` crashes the thread when compiled in another module (so the
  spawn must be in each application module); values are destroyed after last
  use (the thread's raw pointer then dangles); `mojo run` can segfault at exit
  with a live thread.
- Exporters block on socket I/O (gRPC/h2 client state), so racing with the
  application thread is not just a counter race.

Implemented instead: `Telemetry(..., background_interval_ms: Int = 0)` plus
`Telemetry.tick(now=0) -> Bool`. When the interval has elapsed since the last
tick it flushes logs and spans and calls `MetricReader.maybe_collect` (the
reader's interval is set from `background_interval_ms`). Call it from the
application's loop/idle point. `0` disables it. A real thread can be added
later behind the same option once the Mojo thread story is stable.

## Delivery semantics of the pipelined OtapStream (#8)

**The OTAP protocol gives no dedupe; delivery is at-least-once.** Read from
the Go receiver (`receiver/otelarrowreceiver/internal/arrow/arrow.go`, v0.166):

- `BatchArrowRecords.batch_id` is only copied into the `BatchStatus` reply
  (`inFlightData.batchID` -> `batchResp.id`). The receiver keeps no table of
  seen ids, per stream or across streams, so a batch resent on a new stream
  (or the same id on the same stream) is processed again.
- `headers` is **HPACK-encoded request metadata** (`hpack.Decoder.Write`), not
  an opaque field. It is decoded into per-request client metadata (auth,
  `grpc-timeout`, propagator fields such as `traceparent`). Undecodable bytes
  break the stream (`Internal: arrow metadata error`); valid extra headers are
  only visible to auth/header-setter extensions. Nothing reads them for
  idempotency, so stamping a per-exporter `batch_id` namespace there would
  be ignored at best and a stream-breaking error at worst. **Not implemented.**
- A nack is a per-batch status; the stream continues. A retryable nack means
  the batch was NOT accepted; resending it cannot duplicate.
- Acks are not durable: the receiver acks after the pipeline consumer
  returns. Observed: with the contrib `file` exporter at its default 1 s write
  buffer, SIGKILL of the Collector lost 2 batches that had already been acked
  (the e2e config sets `flush_interval: 1ms` to measure transport delivery).
  Persistent queues / exporters on the Collector side decide durability.
- SIGTERM on the Collector is graceful: it keeps serving live streams (a
  3.8 s pipelined export finished normally after SIGTERM, 0 reconnects) and
  only ends them when the exporter closes. To cut a stream mid-export the test
  follows SIGTERM by SIGKILL after 100 ms.

**What the client does** (`src/otap/stream.mojo`): a batch whose ack was not
received when the stream broke has an unknown fate. By default it is resent on
the new stream (fresh encoder, schemas re-sent); batches already acked are
never resent. Opt-in `at_most_once=True` (all three exporters) instead drops
those unacked batches (counted in `dropped`) and never resends them; retryable
nacks are still resent (known unprocessed). Counters on the stream and on every
exporter (`OtapLogExporter`, `OtapTraceExporter`, `OtapMetricExporter`):

- `resent`: batches transmitted again after an earlier transmission (nack or
  disconnect).
- `resend_unacked`: batches in flight without an ack when a stream broke
  (unknown fate).
- `duplicates_possible`: of those, the ones resent (at-least-once only); an
  upper bound on duplicate batches (a failed write counts too). It is 0 after
  a clean nack and in `at_most_once` mode.

Consumers that need exactly-once must dedupe downstream (e.g. on trace/span
id, or on (resource, timestamp, body) for logs); duplicates arrive as whole
batches, so a dedupe window of `max_inflight` batches suffices per disconnect.

**Tests.** `tests/test_otap_delivery.mojo` (OTAP-DELIVERY-001..005): pipelined
(max_inflight=8) traces and metrics with nack of batch 5, disconnect, TLS with
delayed acks + disconnect, and `at_most_once`; every record must arrive >= 1
time (`tests/pyref/check_otap_delivery.py`), counters exact. The Python fake
servers `otap_trace_server.py` / `otap_metric_server.py` now take the same
options as `otap_server.py` (`--ack-delay-ms`, `--nack-id`, `--drop-after`) and
store nacked batches too (byte ranges in `nacked.txt`), like the Go receiver.
`tests/test_e2e_delivery.mojo` (OTAP-DELIVERY-009..012, port 14467,
`tests/pyref/otelcol_delivery.yaml`): real Collector SIGTERM+SIGKILLed 40 ms
into the export and restarted 1.2 s later while the exporter keeps sending
(retries 200, backoff <= 100 ms). Logs (40000), traces (10000) and metrics
(4000 batches): all records arrived, **0 duplicates** observed in each (8
batches resent as `duplicates_possible`: the killed receiver had not processed
them), 24 reconnects while the Collector was down.

Limitations: duplicates are counted per batch (an upper bound), not per
record; the e2e relies on timing (kill at 40 ms; it asserts reconnects >= 1)
and on the file exporter's output being truncated at restart (the test copies
the first run's file to `.jsonl.pre`); the e2e takes ~100 s.

### Delivery e2e allows 2% loss after SIGKILL

`tests/test_e2e_delivery.mojo` kills the Collector with SIGKILL mid-export.
The receiver acks a batch before its file exporter has written it, so a few
acked batches can vanish with the process; a CI run lost 1 of 4000 metric
points. The sender cannot prevent that, so the kill scenarios allow
`MAX_LOST_PCT=2` while the graceful SIGTERM scenario stays strict (0 lost).
Unacked batches are resent, so a larger loss still fails the test.

## gRPC zstd (ZSTD-*)

Wire format (Go `internal/otelarrow/compression/zstd`, klauspost): every gRPC
message is one standalone zstd frame (flag byte 1, no dictionary, no state kept
across messages, content size usually absent). Names: the otelarrow exporter
uses `grpc-encoding: zstdarrow<N>` (N = `arrow.zstd.level`, default 5) on the
Arrow streams and plain `zstd` for unary OTLP; the N only selects the encoder,
any decoder reads all of them. Go peers advertise `grpc-accept-encoding` with
every registered name and reply with the request's codec. `src/zstd.mojo`
decodes with a streaming, size-capped loop (frames without a content size and
bombs both bounded by `max_recv_msg_bytes`); empty input decodes to empty.
`grpcio` (C-core) accepts only identity/gzip/deflate, so captures of the real
exporter at its default use `tests/pyref/zstd_capture.mojo` (our GrpcServer).

## Collector OTTL and otlphttp (COL-2xx, COL-3xx)

Semantics were taken from the real transform processor (contrib v0.166) by
differential tests, not from the spec text: `ParseJSON` numbers are doubles,
`flatten` indexes arrays and drops empty containers, `Len` and `Substring` are
byte based, `set(attributes["k"], nil)` stores the empty value while setting
a typed field to nil is an error, indexing a scalar is an error but a missing
key is nil, `log.body.string` is JSON for map bodies (no HTML escaping, unlike
the `String` converter), `merge_maps` strategy is validated at config time.
Our `otlphttp` exporter defaults to protobuf like the real one (it used to
send JSON); `encoding: json` keeps the old behaviour.

### OTTL parity (COL-13xx, COL-14xx, issue #37)

Parity is measured by a generic differential runner (`tests/pyref/ottl_diff.py`, corpus in
`tests/pyref/ottl_corpus/*.yaml`, COL-1390) that batches every entry of a corpus file into one
config per collector (entry i is its own resource group, guarded by `resource.attributes["__case"]`,
so statements cannot interact), sends one OTLP/HTTP request to the real contrib binary and to
mojo-otelcol, and compares the `file` exporter JSON (attribute and kvlist order normalised) plus the
startup accept/reject decision. Known differences carry an `xfail` reason; the pass rate in
`docs/ottl-coverage.md` counts them as failures. Findings that changed the implementation:
conditions of a block are OR-ed (so the harness guards each one); ordering comparisons of unlike
types are false, not errors; `ExtractPatterns` without a match is nil; a bare path is not a
valid `where` condition; `limit`/`truncate_all`/`flatten`/`replace_all_patterns`/`append` literals are
checked when the processor is built; `copy_metric`/`extract_*` append to the group and are visited
again by later statements; `clear` of a nested value sets the empty value; `append` rejects list
values; Go RE2 semantics for `\w \d \s \b` (ASCII) and `$` (end of text only), so the regex
oracle test runs Python `re` in ASCII mode with `$` mapped to `\Z`. Times and durations are ints:
storing a real `time.Time` in an attribute is an error in the real processor, which we do not reproduce.

## Benchmarks, fuzzing and soak (BENCH-nnn, FUZZ-nnn, SOAK-nnn)

`bench/` measures `mojo-otelcol` against the real contrib Collector on the same
pipeline shapes (see `bench/README.md` for the method, numbers and limits).
`tests/test_fuzz_decode.mojo` (in-process mutation fuzzing of every decoder) and
`tests/test_fuzz_collector.mojo` + `tests/pyref/fuzz_driver.py` (chaos against the
running process) found the bugs below; `tests/soak_collector.mojo` is the opt-in
10-minute soak (`SOAK=1`, `scripts/soak.sh`; not part of `pixi run test`).

### Performance changes (behaviour preserving)

- BENCH-050 `otap/common.sort_rows`: a binary-insertion sort that shifted whole
  `Row`s (strings and lists) was 97 % of the CPU of an OTAP -> OTAP pipeline
  with 1000-record batches (O(n^2) copies of 10 000 attribute rows). Now a
  stable merge sort over an index permutation; equal rows keep input order, so
  the output is byte-identical (the OTAP encoder tests compare against pyarrow).
- BENCH-051 dictionary keys (`arrow/dictionary._key`, `otap/common.dkey`) were built
  with `s += chr(byte)` per byte; now one bulk `String(unsafe_from_utf8=...)`
  (keys are only hashed and compared bytewise).
- BENCH-052 ownership instead of deep copies on the receive path: `Engine.dispatch`
  consumes the batch, `_run_from`/`_fanout`/`ExporterSlot.offer` move it,
  `BatchProcessor.absorb` moves records and `_emit` swaps instead of copying the
  buffer. Before, every received record was deep-copied five times.
- BENCH-053 `KeyValue(key=, value=)` move constructor used by the protobuf decoder.
- BENCH-054 `rd_string` validates UTF-8 once (stdlib `String(from_utf8=)`), not twice.
- BENCH-055 `zlib`: per-byte `append` loops replaced by `memcpy`; HTTP client request
  bodies compress at level 1 (`gzip_compress(body, 1)`; the receiver side is
  unaffected, only the sender's CPU/size trade-off).
- BENCH-056 `json_string` / `go_json_string`: bulk copy when nothing needs escaping.
- BENCH-057 `ready_map`: the servers looked up each connection's `revents` with a
  linear scan of the shared poll list (quadratic in the number of connections).

### Bugs found by fuzzing (each has a regression test)

| ID | Bug | Fix | Regression |
| --- | --- | --- | --- |
| FUZZ-105 | OTLP/JSON `[1}`: the flow parser made no progress and grew a list forever (OOM kill); unbounded nesting overflowed the stack | no-progress check; depth limit 1000 (`yaml._Flow`) | `test_fuzz_decode` regressions + `fuzz_driver` nested-depth |
| FUZZ-110 | Arrow IPC node length near 2^63 made `length * width` wrap, so the "buffer too small" checks passed and column reads ran off the end (assert abort under `mojo run`, OOB read in a build) | lengths and null counts must be in `[0, 2^31-1]` (`arrow/reader._read_array`, `_load_cursor`) | `test_fuzz_decode` (seed 1, metrics kind found it in < 200 iterations) |
| FUZZ-120 | HPACK integer with a 9-byte continuation wrapped negative and passed the length checks | reject values above 31 bits (`hpack.decode_int`) | `test_fuzz_decode` regressions |
| FUZZ-121 | HPACK bomb: a 16 KiB header block of 1-byte references to a 4 KiB dynamic-table entry expanded to 64 MiB of headers | decoded header list capped at `max_header_bytes` (`HpackDecoder.max_list`) | `test_fuzz_decode` regressions, `fuzz_driver` h2-attacks |
| FUZZ-122 | control-frame replies (PING/SETTINGS acks, RST) are outside DATA flow control: a peer that floods them and never reads grew the write buffer without bound | connection dropped above 16 MiB pending (`MAX_PENDING_WRITE`) | `fuzz_driver` h2-attacks (asserts the server closes the connection) |
| FUZZ-123 | an HTTP/2 connection that never sent the client preface was only reaped by the 120 s idle timeout | closed after `handshake_timeout_ms` (10 s) | `fuzz_driver` half-open |
| FUZZ-124 | soft `RLIMIT_NOFILE` 1024 < `max_conns` + other fds: `accept` failed with EMFILE forever while the listener stayed readable (busy loop) | soft limit raised to the hard limit at listen time (`raise_nofile_limit`) | `fuzz_driver` many-conns (needs `ulimit -n 1024` to show the old failure) |
| FUZZ-125 | after the peer closed, a connection holding a partial HTTP/2 frame was kept until the 120 s idle timeout (fd and slot pinned per abandoned request) | closed at EOF once nothing complete is left to process | `fuzz_driver` random-bytes / truncated (fd count back at baseline) |
| FUZZ-130 | OTLP/JSON string escape `😀` (a valid surrogate pair) or a lone `\ud800` called `chr()` on a surrogate: the collector process aborted | pairs joined, lone surrogates and `\U` values above U+10FFFF become U+FFFD (`yaml._unescape_double`) | `test_fuzz_decode` regressions, `fuzz_driver` invalid-utf8 |
| FUZZ-131 | servers share one poll list per turn; a connection closed by an earlier server frees its fd number, a later server's `accept` reuses it and the new connection inherited the old fd's stale `revents` (RST -> POLLERR) and was killed at once: a valid call got gRPC UNAVAILABLE "Socket closed" (seen in CI with 2 CPUs, never on a 4-CPU sandbox) | connections accepted in a turn ignore the turn's `revents` (`n_polled` in `HttpServer.service` / `GrpcServer.service`) | `test_server_poll_reuse` SRV-140; `fuzz_driver` check_valid |
| FUZZ-132 | at `max_conns` a new (valid) client was refused while half-open connections held the slots | longest-idle half-open connection (HTTP: never served a request; h2: no preface) is evicted instead; established clients are never evicted; listen backlog 256 -> 1024 | `test_server_poll_reuse` SRV-141/142 |
| TEST-001 | a test that failed before its cleanup left the collector running; it inherited `mojo run`'s crashpad socket (fd 250), so `modular-crashpad-handler` never exited and held the task's stdout pipe: CI sat 21 min after the last line | `scripts/test.sh` runs each file in its own session, kills the group and sweeps every process carrying the run's marker; the collector child closes inherited fds; `test_fuzz_collector` kills the collector on failure | by construction (see scripts/test.sh) |
| SOAK-001 | `debug` exporter kept every line it printed (every batch's JSON with `detailed`) | keeps the last 256 | by inspection (soak uses `debug basic`) |

Known limits (not fixed): HTTP/2 connections with an open stream that never
progresses are only bounded by `max_conns` (idle streams are not timed out, so a
slow-loris of 1024 half-open gRPC calls blocks new connections until they close);
there is no global cap on memory held by in-flight messages (use
`memory_limiter`; per message the cap is `max_recv_msg_size_mib`); the OTAP
decoder bounds each message but a stream's dictionaries are bounded only by the
per-message size and 65 536 entries per column.

## SDK model gaps found by the decoders (#31)

Verified against the real Collector (contrib v0.166.0,
`tests/test_e2e_modelgaps.mojo`, `tests/pyref/otelcol_modelgaps.yaml`) and by
the seeded round-trip property test (`tests/test_roundtrip_property.mojo`,
generators in `tests/pyref/rand_models.mojo`).

- **Absent ids.** The model has one representation of "no trace / span id":
  the empty list. The real Collector (pdata `TraceID.IsEmpty`) treats an absent,
  empty and all-zero id identically on every wire format (file exporter JSON
  omits all three). So every decoder (OTAP, OTLP protobuf, OTLP/JSON in)
  normalises an all-zero id to empty (`sdk.types.norm_id`), and the encoders
  omit an id that is not set (`id_is_set`): protobuf and JSON write no field,
  LOGS `trace_id` / `span_id`, SPANS `parent_span_id` and exemplar ids are null.
  The Go receiver rejects a null or short SPANS / SPAN_LINKS `trace_id` /
  `span_id` ("invalid trace id length"), so for those required columns an
  absent id is sent as zero bytes (what the Go exporter sends) and read back as
  absent. The `netrecv.mojo` `clean_otap_ids` workaround is gone. A span or link
  without ids now decodes (it used to raise "span without a trace_id").
- **Span end before start.** SPANS stores `start_time_unix_nano` and
  `duration_time_unix_nano` (an Int64 Duration). A negative duration is
  representable and the real otelarrow receiver (`end = start + duration`,
  wrapping) restores the exact end, so nothing is clamped: the encoder writes
  `end - start` as a signed (wrapping) difference and the decoder adds it back.
  Verified through the real receiver (E2E-GAP-004) including times near 2^64.
- **Logs.** `event_name`, `flags` and `dropped_attributes_count` are optional
  LOGS columns that appear when first non-empty and then stay (null when
  empty); the column set is part of the base schema id (`logs-v1+<letters>`,
  n = event_name, f = flags, a = dropped attributes), so adding one starts a new
  IPC stream like the SPANS optional columns. The real receiver and exporter
  both carry them. ClickHouse rows get `EventName` (ClickStack seed schema).
- **Resource / scope extras in LOGS and UNIVARIATE_METRICS.** `resource.schema_url`,
  `resource.dropped_attributes_count`, `scope.dropped_attributes_count` and the
  top-level `schema_url` (the scope's) were dropped by the logs and metrics
  encoders; they are now optional columns with the same rules (`RootCols` in
  `otap/common.mojo`, letters u r d s).
- **Events and links.** SPAN_EVENTS `dropped_attributes_count`, SPAN_LINKS
  `dropped_attributes_count` and `flags` are optional columns (base ids
  `span-events-v1+d`, `span-links-v1+d|f|df`). Link ids are sorted and delta
  encoded on the normalised id, so zero and absent ids are one group.
- **Histogram sum presence.** `HistogramDataPoint.has_sum` /
  `ExpHistogramDataPoint.has_sum` (default True). OTLP `sum` is optional:
  protobuf, JSON and OTAP (null) keep an absent sum absent; the old heuristic
  "write when non-zero or count > 0" is gone.
- **JSON doubles.** `otlp_json_in` parsed decimals digit by digit and was an
  ulp off for many values; it now uses a correctly rounded conversion. An absent
  double (the Collector omits zeros, e.g. summary `quantile` 0) reads as 0.
  A `body` of `{}` is an empty body value, not the empty string.
- **kvlist order** is not significant when comparing against the Collector (its
  map does not keep it); `canon` sorts kvlist entries.
- **Go encoder limits** (real exporter -> our decoder, not our bugs): attributes
  whose value is empty (`{}`) are dropped by the Go encoder, and empty bytes
  nested in an array / map arrive as null (CBOR). Tests avoid them for that
  direction only.

## macOS arm64 port (historical; CI is RWX-only now, so macOS is no longer exercised, `.rwx/platforms.yml` covers linux arm64)

- **Variadic C calls**: on Apple arm64 the variadic arguments of `fcntl`/`open`
  go on the stack, but `external_call` passes them in registers, so
  `fcntl(fd, F_SETFL, O_NONBLOCK)` silently did nothing and large transfers hung.
  `server/sock.mojo` `_fcntl` and `pqueue.mojo` pass six dummy register arguments so
  the real value lands in the ninth (stack) slot. Linux keeps the plain call.
- Linux-only symbols have macOS branches: `open64`/`pwrite64` -> `open`/`pwrite`,
  `getrandom` -> `getentropy`, `readlink /proc/self/exe` -> `_NSGetExecutablePath`,
  `/proc/self/statm` -> `proc_pidinfo`, `MemTotal` -> `sysctl hw.memsize`,
  `struct utsname` fields are 256 bytes, `SOCK_NONBLOCK`/`prctl` absent.
- `--workers N` (N > 1) falls back to one process with a warning on macOS
  (`SO_REUSEPORT` does not balance connections there). `test_collector_workers` and
  `test_opamp_workers` print `SKIP` and pass on macOS.
- `scripts/test.sh` runs on bash 3.2 / BSD userland: no `mapfile`, `timeout`,
  `/proc`; per-file session via `setsid` or python3/perl, a bash watchdog, and an
  environment sweep through `ps -E`. `TEST_ONLY` selects files by substring.
- Test portability: the gzip OS byte differs between macOS and Linux zlib, so
  `test_zlib` normalizes it before comparing with python's output.

## Collector: bcrypt, http_forwarder, COL-602 (COL-15xx, COL-16xx)

- **bcrypt in basicauth** is implemented in pure Mojo (`bcrypt.mojo`, Blowfish tables generated from the hex
  digits of pi by `scripts/gen_blowfish_tables.py`, not pasted). Semantics follow Go's `x/crypto/bcrypt` as
  measured against the real collector: only the first 72 password bytes count (a 73-byte password is accepted
  when its 72-byte prefix matches), `$2a$`/`$2b$`/`$2y$` are equivalent. python `bcrypt` joined `pixi.toml` as a
  test-only pypi dependency (it generates the vectors and the htpasswd files fed to the real collector).
- **Protecting the poll loop**: bcrypt cost 10 is ~40 ms and everything runs on one loop, so a verified-credential
  cache, a per-user failure lockout, a global compute budget and a cost cap (default 12, hard 16) were added
  (numbers in docs/collector.md). Lockout is per user, not per client address, because the receiver handlers do not
  receive the peer address; the cost is that a known user name can be locked out of uncached logins for one
  window. The cache check comes first, so established clients are unaffected. Plumbing the peer address
  through `HttpHandler`/`GrpcHandler` would allow per-address limits; left as a follow-up.
- **http_forwarder** reuses the `HealthCheck` extension server (mode `MODE_FORWARD`) and a new
  `HttpClient.request()` (any method, caller's headers, no gzip decoding, HEAD aware, retry on a stale
  keep-alive connection only, never after a timeout, so a request is not sent twice). Behaviour was
  fixed by probing the real extension first: base path of `egress.endpoint` ignored, `Via` set on both legs,
  configured headers replace (not append), redirects followed, hop-by-hop headers forwarded by the Collector but
  stripped here (deliberate, listed in docs/collector.md).
- **COL-602 "no worker left" flake.** The assertion was `pgrep -x mojo-otelcol | wc -l == 0`, a machine-wide
  count. The supervisor `waitpid`s every worker before it exits (`run_supervisor` leaves its loop only when
  `alive == 0`), so once `kill -0 <supervisor>` fails no worker of that run can exist; the only way the line fails is a
  mojo-otelcol process that is not this run's (another test shard or earlier leaked collector in the same
  sandbox, a developer's own run), which is exactly what happens when an agent runs two things in one sandbox.
  20 runs of the file on 2 pinned CPUs with 8 busy-loop jobs (plus 12 on 4 CPUs) did not reproduce a failure, which is
  consistent with that reading and rules out a supervisor ordering or reaping race. The test now records the pids of
  its own four workers before SIGTERM and asserts that exactly those are gone, with a bounded 30 s poll (strict, not
  weakened); COL-606 checks only processes whose command line names its own config.
