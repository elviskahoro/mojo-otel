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

## Interfaces (as built)

- `Batch` (`collector/batch.mojo`): `logs: List[LogGroup]`, `spans: List[SpanGroup]`, `metrics: List[MetricGroup]`.
- Exporter (`exporters.mojo`): `consume(batch) raises` (return only when delivered; a failed
  consume must leave no partial state, the pipeline retries the same batch), `flush`,
  `shutdown`. Registered in `ExporterVariant` / `build_exporter` / `exp_consume`.
- Processor (`processors.mojo`): `process(batch, now_ms, out)` (push 0..n batches, raise to
  refuse), `tick(now_ms, out)`, `next_deadline_ms()`, `drain(out)`. `ProcessorVariant`.
- Receiver (`receivers.mojo`): `start`, `fds(out: List[PollFd])`, `service(ready, inbox)`,
  `complete(token, accepted, msg)`, `tick`, `next_deadline_ms`, `finished`, `shutdown`.
  Network receivers (`netrecv.mojo`) answer inline: their handlers hold the `Engine` address
  (set by `Collector.start` via `bind`) and call `Engine.dispatch(rx, batch, now)`, which returns
  `(accepted, message)`; refused -> gRPC UNAVAILABLE / HTTP 503 + `Retry-After` / OTAP
  `BatchStatus` UNAVAILABLE; undecodable -> INVALID_ARGUMENT / 400. The collector must not be
  moved after `start`.
- Extension (`extensions.mojo`): `start`, `fds`, `service`, `shutdown`.
- Engine (`engine.mojo`): pipelines, exporter slots (sending queue, retry), self-metrics.
  `Collector` (`pipeline.mojo`) = receivers + extensions + engine + the poll loop.
- The main loop gathers `PollFd`s from every receiver and extension plus a stop descriptor,
  `poll`s with a timeout bounded by the earliest timer (batch timeout, exporter retry), services
  receivers, then runs timers. SIGINT/SIGTERM: `sigset` handlers write a byte to fd 250, the
  write end of a socketpair whose read end is polled (`signalfd` cannot be used: Mojo runtime
  threads do not block the signals). Shutdown drains pipelines in order.

## Config reference (supported options)

Top level: `receivers`, `processors`, `exporters`, `extensions`, `service` (`pipelines`,
`extensions`, `telemetry` (ignored)). Component ids `type` or `type/name`; pipeline ids
`logs|traces|metrics[/name]`. `${env:VAR}`, `${VAR}`, `${env:VAR:-default}`, `$$` are expanded in
scalars. Unused components are warnings; undefined references, unknown types/keys are errors.
Not supported: connectors, anchors, multi-document YAML.

| Component | Options |
| --- | --- |
| receiver `otlp` | `protocols.grpc` / `protocols.http`: `endpoint`, `tls.cert_file`/`key_file`, grpc `max_recv_msg_size_mib`. HTTP: POST `/v1/{logs,traces,metrics}`, protobuf or JSON (all five metric kinds, exemplars, flags, min/max, metadata, `eventName`; validated against the real collector, COL-300), gzip bodies. gRPC unary `Export` |
| receiver `otelarrow` | `protocols.grpc` as above; OTAP `Arrow{Logs,Traces,Metrics}` bidi streams plus plain OTLP unary. gRPC messages may be identity, `gzip`, `zstd` or `zstdarrow1`..`zstdarrow10` (the Go otelarrow exporter's default is `zstdarrow5`: one zstd frame per message); replies use the request's codec; decompressed size capped by `max_recv_msg_size_mib` |
| receiver `testdata` | `logs`, `traces`, `metrics` (counts), `records_per_batch`, `interval` |
| processor `batch` | `send_batch_size`, `send_batch_max_size`, `timeout` |
| processor `memory_limiter` | `check_interval`, `limit_mib`, `spike_limit_mib`, `limit_percentage`, `spike_limit_percentage` (RSS from /proc/self/statm; refuses at limit-spike) |
| processor `resource`, `attributes` | `actions` (or `attributes`): `key`, `action` insert/update/upsert/delete/hash (SHA-256), `value`, `from_attribute` |
| processor `filter` | OTTL: `logs.log_record`, `traces.span`, `metrics.metric`/`datapoint` (drop when true); include/exclude: `logs`, `spans`, `metrics` with `match_type`, `severity_texts`, `bodies`, `severity_number.min`, `record_attributes`, `resource_attributes`, `span_names`, `services`, `attributes`, `metric_names` |
| processor `transform` | `log_statements`, `trace_statements`, `metric_statements` (context blocks with `context` log/span/metric/datapoint, `error_mode`, `conditions`, `statements`), `error_mode` |
| exporter `debug` | `verbosity` basic/normal/detailed |
| exporter `file` | `path` (one OTLP/JSON request per line, appended), `format: json` |
| exporter `otlphttp` | `endpoint` (`/v1/<signal>` is appended; a path prefix is kept), `logs_endpoint` / `traces_endpoint` / `metrics_endpoint` (full URLs), `encoding` (`proto` default like the real exporter, or `json`), `compression` (`gzip`/`none`; no zstd/snappy), `headers` (map), `tls.ca_file`, `tls.insecure_skip_verify` (`tls.insecure` accepted, no effect; no client certs). Checked against the real collector in both encodings (COL-301..303). Not implemented: `timeout`, `auth`, `proxy_url` options, partial-success handling |
| exporter `otelarrow` | `endpoint` host:port, `tls.insecure`, `tls.ca_file`, `compression` (`none` default, `gzip`, `zstd`, `zstdarrowN`; unlike the Go exporter the default is off) |
| exporter `clickhouse` | `endpoint` (http[s]), `database`, `username`, `password`, `table_prefix`, `logs_table_name`, `traces_table_name`, `ttl` (`INTERVAL ..` or duration), `create_schema`, `async_insert`, `compression`, `timeout`, `batch_size` |
| any exporter | `sending_queue` (`enabled`, `queue_size`), `retry_on_failure` (`enabled`, `initial_interval`, `max_interval`, `max_elapsed_time`) |
| extension `health_check` | `endpoint` (default 0.0.0.0:13133), `path`; GET answers 200 JSON |

## OTTL subset

```
statement := editor "(" args ")" [ "where" condition ]
args      := value {"," value} | named args (`flatten(attrs, depth=1)`)
condition := or;  or := and {"or" and};  and := not {"and" not}
not       := "not" not | cmp;  cmp := value [("=="|"!="|"<"|"<="|">"|">=") value]
value     := literal | path | converter "(" args ")" | "[" values "]" | "(" condition ")"
```

Editors: `set`, `delete_key`, `delete_matching_keys`, `keep_keys`, `merge_maps`
(`insert`/`update`/`upsert`), `flatten` (`prefix`, `depth`), `truncate_all`, `limit`
(`priority_keys`), `replace_pattern`, `replace_all_patterns` (`key`/`value`), `replace_match`,
`replace_all_matches` (`*` and `?` globs). Converters: `IsString IsMap IsList IsBool IsInt
IsDouble Len IsMatch ConvertCase ToLowerCase ToUpperCase Substring ExtractPatterns Concat Split
Trim TrimPrefix TrimSuffix String Int Double ParseJSON`. Constants `SEVERITY_NUMBER_*`. Paths:
`log.{body,body.string,severity_text,severity_number,attributes,cache,...}` (`log.body[...]`
indexes map bodies), `span.*`, `metric.*`, `datapoint.*`, `resource.*`, `scope.*`. Block options:
`context`, `error_mode` (`ignore`, `silent`, `propagate`), `conditions`, `statements`.

Behaviour follows the real transform processor (checked by feeding identical logs through both,
COL-206/207; the full ClickStack `transform` and `transform/session_id` blocks run unmodified in
`tests/pyref/clickstack_like.yaml`):
numbers from `ParseJSON` are doubles and `null` is the empty value; `flatten` indexes arrays
(`a.b.0`) and drops empty maps and lists; `Len`/`Substring` count bytes; `set(attr["k"], nil)`
stores the empty value but `set(log.severity_text, nil)` is an error; indexing a missing key is
nil, indexing a scalar is an error; `ExtractPatterns` without a match is an error;
`log.body.string` renders map/list bodies as JSON.

Differences and limits: map key order from `ParseJSON` is insertion order (the real collector's
is random); `ToUpperCase`/`ToLowerCase`/`ConvertCase` map Latin-1/Extended-A, Greek and
Cyrillic only; no `function=` arguments, hashing, time/duration functions, `Format`, `Join`
(not an OTTL function; use `Concat`), `[...]`/`{...}` globs. The regex engine (`regex.mojo`) is a backtracking VM with `. [] \d\w\s\b * + ? {n,m}
(?:) (?P<n>) | ^ $ (?i)`, checked against Python `re`. `resourcedetection` is not implemented.

## Validation rule

Every component is checked against the real OpenTelemetry Collector
(contrib, `scripts/fetch_otelcol.sh`; tests `tests/test_collector_*.mojo`, COL-nnn ids) in both directions: the real collector's
exporters send into ours, and ours send into its receivers. ClickHouse is
checked against a real ClickHouse server binary.

## Out of scope for now

OpAMP, full OTTL (a small subset only), tail sampling, persistent queues.
