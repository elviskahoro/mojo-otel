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
- `http/`: HTTP/1.1 client, used for OTLP/HTTP (JSON) as a fallback.
- `h2/`, `grpc/`, `proto/`: gRPC over HTTP/2 for OTAP.
- `arrow/`: Arrow IPC stream writer.
- `otap/`: maps SDK data to OTAP tables.

## Metrics: exemplars and METRIC_ATTRS

- Exemplar `parent_id` is quasi-delta encoded exactly as the Go receiver's
  `ExemplarParentIdDecoder` decodes it (equality on `int_value` /
  `double_value`; an exemplar with no value always deltas). Rows stay in data
  point order instead of being sorted by value, so exemplars of one data point
  keep their input order.
- `METRIC_ATTRS` (26) is implemented (`OtapMetricsEncoder.emit_metric_attrs`,
  from `Metric.metadata`) but off by default: the Go otelarrow receiver
  (`RelatedDataFrom`) fails the whole batch with an unknown payload type.
- Metric type codes follow pmetric (Gauge 1, Sum 2, Histogram 3,
  ExponentialHistogram 4, Summary 5). `flags` is null when 0.

## Dictionary encoding (OTAP spec 4.2, 4.3, 5)

- `Table.payload` (`src/otap/common.mojo`) post-processes a plain batch: columns
  listed in a `DictSpec` list (per payload type, from the "Optimized Encodings"
  column) become `Dictionary<UIntN, T>`. Width: u8 up to 256 distinct values,
  u16 up to 65536, plain above. `str`/`bytes`/`ser`/`body.*` are Dict(u16)
  only (spec). Dictionaries persist across batches as delta dictionaries.
- A width change is a schema reset: the `schema_id` is `<base>/<w1>.<w2>...`
  (per-column widths, `p` = plain), a new `StreamWriter` sends a fresh schema,
  dictionaries restart from the current batch. Widths never shrink, so a
  schema_id is never reused (the receiver keys IPC streams by type + id). The
  old stream is simply abandoned (no EOS is sent for it).
- Not dictionary encoded: `span_id` in SPANS (unique per span, a dictionary only
  adds bytes), integer columns (`severity_number`, `status.code`), `parent_id`.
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
