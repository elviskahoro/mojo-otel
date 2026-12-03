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

Latest stable Mojo (currently 1.2.0), pinned by `pixi.lock`. `mojo = ">=1.2.0"`.
Nightly is a non-blocking canary.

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
