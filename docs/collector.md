# mojo-otelcol: collector design

Goal: a collector in Mojo that receives telemetry (OTLP gRPC/HTTP, OTAP), runs
it through processors, and exports it (ClickHouse for ClickStack, OTLP, OTAP,
debug/file), driven by a YAML config, as one binary `mojo-otelcol`.

## Constraints that shape the design

- **No threads, no dynamic dispatch.** Mojo 1.3 has no safe threading for our
  non-Copyable generic structs and no trait objects. So: one single-threaded
  `poll()` reactor, and components wired with generics or tagged unions
  (`Variant`) selected from the config at startup.
- **One data model.** The SDK types are the pipeline model: `LogGroup`,
  `SpanGroup`, `MetricGroup` (resource + scope + items). A `Batch` holds the
  three lists. Receivers decode into it, exporters encode from it.
- **Reuse the sender side.** Exporters to OTLP/OTAP reuse `src/otap/*`,
  `src/otlp/*`; the decoders are the inverse of our encoders.

## Layout

| Dir | Contents |
| --- | --- |
| `src/server/` | poll reactor, non-blocking TCP/TLS server sockets, HTTP/1.1 server, HTTP/2 + gRPC server (unary and bidi streams) |
| `src/otlp/proto*.mojo` | OTLP protobuf decode/encode of Export{Logs,Traces,Metrics}ServiceRequest/Response to/from the SDK model |
| `src/otap/decode/` | Arrow IPC stream reader, OTAP tables to SDK model (delta, quasi-delta, dictionaries, schema resets) |
| `src/clickhouse/` | ClickHouse exporter (ClickStack schema) |
| `src/collector/` | config (YAML subset), `Batch`, component registry, pipelines, processors, extensions, `cmd/mojo-otelcol/main.mojo` |

## Interfaces

- `Batch`: `logs: List[LogGroup]`, `spans: List[SpanGroup]`, `metrics: List[MetricGroup]`.
- Exporter: `def consume(mut self, mut batch: Batch) raises` (+ `flush`, `shutdown`).
- Processor: `def process(mut self, mut batch: Batch) raises`.
- Servers expose `fds()` (descriptors + interest) and `service(ready)`; the
  main loop gathers all fds, calls `poll`, and dispatches. Handlers are
  generic parameters (`HttpHandler`, `GrpcHandler` traits).
- OTAP decode is stateful per gRPC stream (`OtapDecodeState`).

## Validation rule

Every component is checked against the real OpenTelemetry Collector
(contrib, `scripts/fetch_otelcol.sh`) in both directions: the real collector's
exporters send into ours, and ours send into its receivers. ClickHouse is
checked against a real ClickHouse server binary.

## Out of scope for now

OpAMP, full OTTL (a small subset only), tail sampling, persistent queues.
