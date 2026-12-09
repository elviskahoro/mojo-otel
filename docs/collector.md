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
`extensions`, `workers`, `telemetry` (`metrics`, `logs`: see "Self telemetry")). Component ids `type` or `type/name`; pipeline ids
`logs|traces|metrics[/name]`. `${env:VAR}`, `${VAR}`, `${env:VAR:-default}`, `$$` are expanded in
scalars. Unused components are warnings; undefined references, unknown types/keys are errors.
Not supported: connectors, anchors, multi-document YAML.

| Component | Options |
| --- | --- |
| receiver `otlp` | `protocols.grpc` / `protocols.http`: `endpoint`, `tls.cert_file`/`key_file`, grpc `max_recv_msg_size_mib`. HTTP: POST `/v1/{logs,traces,metrics}`, protobuf or JSON (all five metric kinds, exemplars, flags, min/max, metadata, `eventName`; validated against the real collector, COL-300), gzip bodies. gRPC unary `Export` |
| receiver `otelarrow` | `protocols.grpc` as above; OTAP `Arrow{Logs,Traces,Metrics}` bidi streams plus plain OTLP unary. gRPC messages may be identity, `gzip`, `zstd` or `zstdarrow1`..`zstdarrow10` (the Go otelarrow exporter's default is `zstdarrow5`: one zstd frame per message); replies use the request's codec; decompressed size capped by `max_recv_msg_size_mib` |
| receiver `testdata` | generator: `logs`, `traces`, `metrics` (counts), `records_per_batch`, `interval`. File input (exclusive with the counts): `path` / `paths` (globs), `signal` (`logs`/`traces`/`metrics`/`auto`), `loop` (N or `forever`), `interval`, `rate` (records/s), `timestamps` (`keep`/`rewrite_now`), `format`, `framing`. See "testdata file input" |
| receiver `filelog` | `include`, `exclude` (globs `*` `**` `?` `[a-z]` `{a,b}`), `start_at` (`end` default, `beginning`), `poll_interval` (200ms), `fingerprint_size` (1000), `encoding` (`utf-8`, `utf-16le`, `utf-16be`, `latin1`), `multiline.line_start_pattern` / `line_end_pattern`, `force_flush_period` (500ms), `max_log_size` (1MiB), `max_concurrent_files` (1024), `include_file_name` (true), `include_file_path`, `include_file_name_resolved`, `include_file_path_resolved`, `include_file_record_number`, `attributes`, `resource`, `operators`, `offset_file`. See "filelog and prometheus receivers" below |
| receiver `prometheus` | `config.scrape_configs[]`: `job_name`, `scrape_interval` (1m), `scrape_timeout` (10s), `metrics_path`, `scheme`, `static_configs[].targets` / `labels`, `honor_labels`, `honor_timestamps`, `basic_auth`, `bearer_token`, `authorization`, `tls_config` (`ca_file`, `insecure_skip_verify`) |
| processor `batch` | `send_batch_size`, `send_batch_max_size`, `timeout` |
| processor `memory_limiter` | `check_interval`, `limit_mib`, `spike_limit_mib`, `limit_percentage`, `spike_limit_percentage` (RSS from /proc/self/statm; refuses at limit-spike) |
| processor `resource`, `attributes` | `actions` (or `attributes`): `key`, `action` insert/update/upsert/delete/hash (SHA-256), `value`, `from_attribute` |
| processor `filter` | OTTL: `logs.log_record`, `traces.span`/`spanevent`, `metrics.metric`/`datapoint` (drop when true, `error_mode`); include/exclude: `logs`, `spans`, `metrics` with `match_type`, `severity_texts`, `bodies`, `severity_number.min`, `record_attributes`, `resource_attributes`, `span_names`, `services`, `attributes`, `metric_names` |
| processor `transform` | `log_statements`, `trace_statements`, `metric_statements` (context blocks with `context` log/span/spanevent/metric/datapoint/resource/scope, `error_mode`, `conditions`, `statements`), `error_mode` |
| exporter `debug` | `verbosity` basic/normal/detailed |
| exporter `file` | `path` (one OTLP/JSON request per line, appended), `format: json` |
| exporter `otlphttp` | `endpoint` (`/v1/<signal>` is appended; a path prefix is kept), `logs_endpoint` / `traces_endpoint` / `metrics_endpoint` (full URLs), `encoding` (`proto` default like the real exporter, or `json`), `compression` (`gzip`/`none`; no zstd/snappy), `headers` (map), `tls.ca_file`, `tls.insecure_skip_verify` (`tls.insecure` accepted, no effect; no client certs). Checked against the real collector in both encodings (COL-301..303). Not implemented: `timeout`, `auth`, `proxy_url` options, partial-success handling |
| exporter `otelarrow` | `endpoint` host:port, `tls.insecure`, `tls.ca_file`, `compression` (`none` default, `gzip`, `zstd`, `zstdarrowN`; unlike the Go exporter the default is off) |
| exporter `clickhouse` | `endpoint` (http[s]), `database`, `username`, `password`, `table_prefix`, `logs_table_name`, `traces_table_name`, `ttl` (`INTERVAL ..` or duration), `create_schema`, `async_insert`, `compression`, `timeout`, `batch_size` |
| any exporter | `sending_queue` (`enabled`, `queue_size`), `retry_on_failure` (`enabled`, `initial_interval`, `max_interval`, `max_elapsed_time`) |
| extension `health_check` | `endpoint` (default 127.0.0.1:13133, like the real collector since v0.104), `path`, `response_body` (`{healthy, unhealthy}` or one string), `check_collector_pipeline` (`enabled`, `interval` 5m, `exporter_failure_threshold` 5); GET answers 200 JSON, or 503 while the pipelines fail |
| extension `zpages` | `endpoint` (default 127.0.0.1:55679): `/debug/servicez`, `/debug/pipelinez`, `/debug/extensionz`, `/debug/runtime` (HTML, or JSON with `?format=json`) |
| extension `http_forwarder` | `ingress` (`endpoint` default localhost:6060, `tls.cert_file`/`key_file`, `max_request_body_size` 20 MiB), `egress` (`endpoint` http[s]://host:port required, `headers`, `timeout` 10s, `tls.ca_file`, `tls.insecure_skip_verify`); see "http_forwarder" |
| extensions `basicauth`, `bearertokenauth`, `headers_setter` | authenticators, see "Authenticator extensions"; referenced by `auth: {authenticator: id}` |
| extension `opamp` | OpAMP agent (client): `server.ws` or `server.http` with `endpoint` (`ws://`, `wss://`, `http://`, `https://`), `headers`, `tls.ca_file`, `tls.insecure_skip_verify`, `polling_interval` (http, 30s); `instance_uid`, `state_dir`, `capabilities`, `agent_description`, `heartbeat_interval`, `backoff`. See "OpAMP" below |

## Scaling across cores: `--workers N` (COL-600..COL-609)

One process is one `poll` loop is one core, and threads are unsafe here, so the collector scales
with processes: `mojo-otelcol --config c.yaml --workers 4` or `service: {workers: 4}` (`auto` = one
per online CPU; default 1; integer 1..256; the CLI flag wins over the config). Needs the built
binary (not `mojo run`) and Linux.

Supervisor (`src/collector/supervisor.mojo`): the process you start. It touches no telemetry. It
`fork`+`execv`s `/proc/self/exe` N times as `--worker-id i --workers N` (nothing of the Mojo runtime
is used between fork and exec), then

- workers bind every receiver port with `SO_REUSEPORT` (env `MOJO_OTELCOL_REUSEPORT=1`, read by
  `tcp_listen`); the kernel balances accepted *connections* across workers, so one long-lived
  connection (a gRPC stream, an OTAP stream) stays on its worker. Few connections balance badly;
  use at least ~4x as many client connections as workers;
- a worker that exits non-zero or on a signal is restarted with backoff (100 ms doubling to 5 s,
  reset after 10 s of uptime; a `warning:` line is printed). A worker that exits 0 (for example
  `--exit-when-done` finished) is not restarted, and the supervisor exits when all workers are done;
- a worker that cannot start on its first launch (bad component settings, a port held by a socket
  without SO_REUSEPORT) exits 78; the supervisor prints `error: worker i failed to start: ...` once,
  terminates the others and exits 1;
- SIGTERM/SIGINT are forwarded as SIGTERM to every worker (each drains its pipelines as in single
  mode), the supervisor waits (SIGKILL after 30 s) and exits 0 if every worker exited cleanly,
  else 1. Workers also die with the supervisor (`PR_SET_PDEATHSIG`);
- `health_check` is served by the supervisor only (workers skip it): 200
  `{"status":"Server available","workers":N,"workers_up":N,"restarts":R,...}` when all N workers are
  running, 503 `Server not ready` otherwise;
- `--stats` prints the sum over workers (workers write tab-separated counters to
  `/tmp/mojo-otelcol-<pid>.w<i>.g<n>.stats` at exit; the supervisor merges them and adds `"workers"` and
  `"restarts"`). Counters of a worker that was killed are lost.

Per-worker state (nothing is shared):

| Component | With N workers |
| --- | --- |
| `batch` | one batch per worker: N partial batches, so batches are ~N times smaller at low load and every worker waits `timeout` independently |
| `memory_limiter` | applied to each worker's own RSS: the limit is per worker (total up to N x `limit_mib`); `limit_percentage` is a percentage of machine memory per worker. Divide `limit_mib` by N yourself if you want a total budget |
| exporters | one instance and sending queue per worker (N ClickHouse inserts / N upstream connections in parallel) |
| `file` exporter | `<path>.worker-<i>` per worker (no shared appends); concatenate to merge. Not applied when workers = 1 |
| `testdata` and other single-instance receivers (`receiver_single_instance` in `receiver_registry.mojo`) | worker 0 only |
| `health_check` | supervisor only |

Failure semantics: when a worker is killed (SIGKILL, OOM), data it had accepted and acknowledged but
not yet exported (batch processor, exporter queue) is lost; its connections reset, and clients that
retry on connection errors reconnect to a live worker and resend, so nothing they did not get an
ack for is lost (COL-605). Limits: Linux only (macOS `SO_REUSEPORT` does not load-balance, so
workers > 1 is unsupported there); a second collector group started with workers on the same ports
silently shares them (that is what SO_REUSEPORT does for the same uid); the workers re-read
the config file, which must stay in place; no hot reload.

## testdata file input (COL-1000..COL-1009)

`testdata` replays files as if they had just been received. OTLP/JSON: the real collector's `file`
exporter output (one request per line) or a plain request body (also pretty-printed); the signal of
each request comes from its `resourceLogs` / `resourceSpans` / `resourceMetrics` key (`signal:` filters).
Protobuf (`.pb`, `.bin`, or `format: proto`): one `Export*ServiceRequest` per file, or with
`framing: delimited` (or a `.pbd` file) a stream of varint-length-prefixed requests; protobuf has no
signal marker, so `signal` is required. Each request is one batch, emitted every `interval`; `rate`
adds a delay of `records / rate` seconds per batch. `loop: N` replays the files N times, `forever`
until stopped (otherwise the receiver finishes, and `--exit-when-done` exits). `timestamps:
rewrite_now` sets log/span/metric times to the current time keeping durations. Files are loaded at
start (a missing glob match is an error); order is the sorted file name, then file order. Checked
against the real collector's `otlpjsonfile` receiver on the same files: identical `file` exporter
output (tests/pyref/td_diff.py; the real receiver adds `log.file.name` unless `include_file_name:
false`).

## Self telemetry (COL-1100..COL-1119)

```yaml
service:
  telemetry:
    metrics: {level: normal, address: "127.0.0.1:8888"}   # none (default when absent) | basic | normal | detailed
    logs: {level: info, encoding: json, output_paths: [stderr, /var/log/otelcol.log]}
```

**Metrics**: Prometheus text at `GET /metrics` on `address` (default `127.0.0.1:8888`; the real
collector's `readers: [{pull: {exporter: {prometheus: {host, port}}}}]` shape is accepted too). Names
follow the real collector's default Prometheus reader (no `_total` / unit suffixes):
`otelcol_receiver_{accepted,refused,failed}_{log_records,spans,metric_points}{receiver,transport}`,
`otelcol_exporter_{sent,send_failed,enqueue_failed}_{...}{exporter}`,
`otelcol_exporter_queue_size` / `_queue_capacity{exporter,data_type}`,
`otelcol_processor_batch_batch_send_size` (histogram), `_timeout_trigger_send`, `_batch_size_trigger_send`,
`_metadata_cardinality`, `otelcol_process_{uptime,cpu_seconds,memory_rss,runtime_heap_alloc_bytes,
runtime_total_sys_memory_bytes}`, `target_info`. Levels: `basic` = process, receiver, exporter and queue
metrics; `normal` adds the batch processor; `detailed` adds `otelcol_processor_{incoming,outgoing}_items`.
`tests/pyref/tel_diff.py` runs the same pipeline and traffic through the real collector and ours
and compares family names, types, label keys and receiver/exporter counter values.
Differences: the real otlphttp exporter adds `server_address`, `server_port`, `url_path` labels to
`exporter_sent_*` (ours only `exporter`); not implemented: `otelcol_exporter_in_flight_requests`,
`otelcol_exporter_enqueue_size[_bytes]`, `otelcol_processor_batch_batch_send_size_bytes`,
`otelcol_process_runtime_total_alloc_bytes` (no allocator counter), `http_server_*`/`rpc_server_*`
instrumentation; `runtime_heap_alloc_bytes` / `total_sys_memory_bytes` are VmData / VmSize from
`/proc/self/status`; `failed` receiver counters are always 0 (ours counts refusals only); receivers
that are not network receivers use `transport=""`. Series appear when first used, as in the real
collector. Counters are per process: with `workers` > 1 only worker 0 serves `/metrics` (its own counts).

**Logs**: off unless a `logs` section exists (the binary's own stderr lines are unchanged). JSON lines
are `{"level","ts","msg","resource":{service.instance.id,service.name,service.version},<fields>}`
like the real collector's (without `caller`); `console` is `ts<TAB>level<TAB>msg<TAB>{fields}`.
`output_paths`: `stderr` (default), `stdout` or file paths (appended). Messages: `Configuration
loaded`, `Starting mojo-otelcol...`, `Starting extension` / `Starting receiver` (`otelcol.component.kind`,
`otelcol.component.id`), `Everything is ready. Begin running and processing data.`, `Exporting failed.
Will retry the request after interval.` / `Exporting failed. Dropping data.` (`exporter`, `error`,
`dropped_items`), `Dropping data because the sending queue is full`, `Data refused by the pipeline`
(`receiver`, `refused_items`, `reason`), `Starting shutdown...`, `Stopped receiver`, `Shutdown complete.`
(checked against the real collector's field shape by tests/pyref/tel_logs_check.py).

## Authenticator extensions (COL-1200..COL-1219)

| Extension | Settings | Notes |
| --- | --- | --- |
| `basicauth` | server: `htpasswd: {file, inline}`; client: `client_auth: {username, password}` | htpasswd entries: plain text, `{SHA}` (base64 SHA-1), `$apr1$` (Apache MD5), bcrypt (`$2a$`/`$2b$`/`$2y$`, `htpasswd -B`, Go bcrypt). See "bcrypt" below |
| `bearertokenauth` | `scheme` (Bearer), `token`, `tokens`, `filename` | server accepts any listed token; client sends the first |
| `headers_setter` | `headers: [{key, value or default_value, action}]` | static values only; `from_context` / `from_attribute` are rejected. Client side only |

Receivers: `protocols.http.auth.authenticator` / `protocols.grpc.auth.authenticator` (otlp, otelarrow):
HTTP 401 with `WWW-Authenticate`, gRPC UNAUTHENTICATED. Exporters (otlphttp, otelarrow): `auth:
{authenticator: id}` adds the headers to every request. The same credential matrix (plain, SHA,
apr1, wrong, unknown user, missing header, wrong scheme, bad base64, empty password) is sent to the
real collector and to ours: accept/reject and gRPC status are identical, and the client headers are
byte-identical (tests/pyref/ext_check.py). The extension must be defined in `extensions`; listing it in
`service.extensions` is customary. `pprof` is Go specific, the substitute is `zpages` `/debug/runtime`
(pid, RSS, CPU seconds, open fds, uptime).

### bcrypt htpasswd entries (COL-1500..COL-1504)

`src/collector/bcrypt.mojo` is a pure Mojo EksBlowfish (cost 4..31, the bcrypt base64 alphabet,
`$2a$`/`$2b$`/`$2y$`; `$2x$` and malformed hashes are rejected at startup). As in Go and OpenBSD only the first
72 bytes of a password count. It is checked against known vectors, against python `bcrypt` hashes (random
costs, empty, unicode and 72-byte passwords; `tests/pyref/bcrypt_vectors.py`) and, through the real
collector's basicauth (`ext_check.py`), on HTTP and gRPC with `$2y$`/`$2a$`/`$2b$` entries, wrong passwords,
a 73-byte password and repeated logins: accept/reject is identical. Cost 10 takes about 40 ms of CPU on a
sandbox core (cost 12 about 160 ms); the collector runs everything on one poll loop, so the verifier is bounded:

| `htpasswd.` setting | Default | Meaning |
| --- | --- | --- |
| `max_bcrypt_cost` | 12 (4..16) | an entry above it is rejected at startup (a hostile or careless htpasswd file cannot make every login cost seconds). Raise it explicitly if you need to |
| cache (`cache_ttl`) | 5m | a verified credential is remembered (256 entries, keyed by a SHA-256 of user, password and hash; no plain text kept) and repeated requests cost one hash of the credential, not a bcrypt run |
| `max_failures` / `failure_window` | 10 / 60s | after that many failed bcrypt checks of one user inside the window, the user is locked out for the rest of the window: further attempts are answered 401 without computing. Cached credentials still pass |
| `bcrypt_budget` | 500ms | at most this much bcrypt compute per second in total; uncached attempts beyond it are answered 401 without computing |
| unknown users | | never computed (no entry), plain/`{SHA}`/`$apr1$` entries are not limited |

Consequences, by design: a flood of wrong passwords makes at most `max_failures` + the budget of bcrypt
runs per window, so unrelated traffic stalls for at most one bcrypt run (tens of ms) at a time
(COL-1504 floods 36k bad logins in 4 s while cached requests and health checks keep being answered; worst
observed 195 ms under a 6-thread flood on 2 busy CPUs). The limiter is keyed by user name, not client address
(the HTTP/gRPC handler API does not carry the peer address): an attacker who knows a user name can lock that user
out of *uncached* logins for up to `failure_window` (a user whose credential is cached keeps working, and the
first successful login clears the count). Counters live in the process: with `--workers N` each worker has its own.

## http_forwarder (COL-1600..COL-1606)

```yaml
extensions:
  http_forwarder:
    ingress: {endpoint: localhost:6060, max_request_body_size: 20971520}
    egress: {endpoint: http://upstream:8080, headers: {X-Env: prod}, timeout: 10s, tls: {ca_file: ca.pem}}
```

Every ingress request is replayed to the egress origin with the same method, path (including percent
escapes and `;params`), raw query, headers and body; the upstream status, headers and body are returned.
`egress.headers` replace same-named request headers; `Via: HTTP/1.1 <request Host>` is set on both the request
and the response; the upstream `Host` is the egress host; `egress.endpoint`'s own path is ignored. 3xx answers
are followed (up to 10 hops, `Referer` added, method becomes GET for 301/302/303, credentials dropped across origins) as
the Collector's Go client does. gzip responses are passed through untouched. Unreachable upstream or timeout:
502 with `GET "<url>": <error>`. Compared with the real collector with the same config, a python upstream and the
same requests (`tests/pyref/fwd_check.py`: 18 request shapes, status/headers/body and what the upstream saw are identical).

Documented differences:

- hop-by-hop request headers (`Connection` and the headers it lists, `Keep-Alive`, `TE`, `Trailer`,
  `Transfer-Encoding`, `Upgrade`, `Proxy-Authorization`...) are stripped; the Collector forwards them;
- a request body is buffered (up to `ingress.max_request_body_size`) and sent with `Content-Length`, an empty
  PUT/POST sends `Content-Length: 0` (the Collector sends chunked); no streaming of request or response bodies;
  responses are limited to 64 MiB;
- a body over the cap is answered 413 and the connection closed (the client may see a reset); the Collector answers 502;
- the answer to HEAD carries `Content-Length: 0` (the Collector echoes the upstream's);
- the 502 text is ours (`recv failed or timed out`, `connect ... failed`), the Collector's is Go's error text;
- `timeout` is per socket read, not a total deadline, and rounds up to whole seconds;
- the forwarder runs on the shared poll loop and the egress call is blocking: a slow upstream delays the
  receivers up to `timeout`. Keep `timeout` small, or run the forwarder in its own collector;
- `ingress` supports `endpoint`, `tls.cert_file`/`key_file` and `max_request_body_size` only, `egress` client
  certificates (`tls.cert_file`/`key_file`) are rejected at startup, other confighttp options (cors,
  auth, compression, `read_timeout`...) are not read. With `--workers N` only worker 0 serves the ingress port;
- `Accept-Encoding` is passed as the client sent it (no transparent decoding), proxies from the environment apply as for exporters.

## OTTL

Parity with the contrib transform processor (v0.166.0) is measured, not assumed: `docs/ottl-coverage.md`
lists every real function and context path with its status (generated by `tests/pyref/ottl_inventory.py`,
checked by COL-1391) and the pass rate of the differential corpus (COL-1390).

```
statement := editor "(" args ")" [ "where" condition ]
args      := value {"," value} | named args (`flatten(attrs, depth=1)`, `copy_metric(name="x")`)
condition := or;  or := and {"or" and};  and := not {"and" not}
not       := "not" not | cmp;  cmp := math [("=="|"!="|"<"|"<="|">"|">=") math]
math      := term {("+"|"-") term};  term := value {("*"|"/") value}
value     := literal | path | converter "(" args ")" ["[" key "]"...] | "[" values "]" | "{" "k": value, ... "}" | "(" condition ")"
```

Contexts (`context:` in `log_statements`, `trace_statements`, `metric_statements`): `log`, `resource`, `scope`
(logs); `span`, `spanevent`, `resource`, `scope` (traces); `metric`, `datapoint`, `resource`, `scope` (metrics).
Block options: `context`, `error_mode` (`ignore`, `silent`, `propagate`), `conditions` (OR-ed), `statements`.
`filter` takes `logs.log_record`, `traces.span` / `traces.spanevent`, `metrics.metric` / `metrics.datapoint`
conditions (drop when true, `error_mode`) beside the older `include`/`exclude` forms.

Editors: `set append clear delete_key delete_index delete_matching_keys keep_keys keep_matching_keys merge_maps
flatten stringify_all truncate_all limit replace_pattern replace_all_patterns replace_match replace_all_matches`;
metric context: `convert_gauge_to_sum convert_sum_to_gauge extract_sum_metric extract_count_metric copy_metric
scale_metric`. Converters: type tests (`IsString IsMap IsList IsBool IsInt IsDouble IsEmpty IsRootSpan IsMatch`),
conversion (`Int Double Bool String ParseInt ParseJSON ParseKeyValue ToKeyValueString`), strings (`Len Concat Split
Trim TrimPrefix TrimSuffix HasPrefix HasSuffix Substring ToLowerCase ToUpperCase ToSnakeCase ToCamelCase
ConvertCase ExtractPatterns Format Index`), collections (`Keys Values Sort Coalesce ContainsValue`), encoding and
hashes (`Base64Encode Decode SHA1 SHA256 MD5 FNV`), math (`Log`), time (`Now Duration Hours Minutes Seconds
Milliseconds Microseconds Nanoseconds Year Month Day Hour Minute Second Nanosecond Weekday Unix UnixSeconds
UnixMilli UnixMicro UnixNano`), ids (`TraceID SpanID`). Constants: `SEVERITY_NUMBER_*` (log), `SPAN_KIND_*` and
`STATUS_CODE_*` (span, spanevent), `AGGREGATION_TEMPORALITY_*` and `METRIC_DATA_TYPE_*` (metric, datapoint). Paths
follow the context READMEs (`log.body[...]`, `span.trace_state["k"]`, `datapoint.value_double`, `metric.metadata`,
`spanevent.event_index`, `resource.*`, `instrumentation_scope.*`, `<ctx>.cache`).

Behaviour follows the real processor (the corpus runs identical batches through both and compares the JSON):
numbers from `ParseJSON` are doubles and `null` is the empty value; `flatten` indexes arrays (`a.b.0`) and drops
empty maps and lists; `Len`/`Substring` count bytes; `set(attr["k"], nil)` stores the empty value but
`set(log.severity_text, nil)` is an error; indexing a missing key is nil, indexing a scalar is an error;
ordering comparisons of incompatible types are false; `ExtractPatterns` without a match is nil;
`log.body.string` renders map/list bodies as JSON. Statements are checked when the processor is built, and all
bad statements are reported in one error.

Differences and limits (details and per-function notes in `docs/ottl-coverage.md`): map key order from `ParseJSON`
is insertion order (the real collector's is random); times and durations are plain ints of nanoseconds; the
converters still missing are `ParseSeverity` and `ExtractGrokPatterns` (not planned). XML, the user-agent, CIDR, flow-id and
log-format (CEF, CLF, ELF, LEEF) converters, XXH3/XXH128 and the histogram editors are implemented and checked against the real
processor (`UserAgent` uses the uap-core tables, XML an XPath 1.0 subset; see the notes in the coverage document). The regex engine (`regex.mojo`) is a backtracking VM with Go RE2 semantics (leftmost-first, lazy
quantifiers, ASCII `\d \w \s \b`, `$` at the end of the text only, `(?i) (?s) (?m)` including scoped
`(?i:...)` and `(?-i)`, POSIX classes, approximate `\p{L}`-style classes); it is checked against Python `re`
(configured as RE2, COL-060) and against the real collector (`regex_re2.yaml`). `resourcedetection` is not implemented.

## filelog and prometheus receivers

Both run on the poll loop (a scrape or a file read blocks it for its duration) and, with workers > 1,
only in worker 0. Checked against the real collector (contrib 0.166.0) with the same config, the
`file` exporter output compared as JSON (observed time dropped, attribute and kvlist order
normalised): `tests/pyref/fl_diff.py` (COL-440..449, scenarios in `tests/pyref/fl_scenarios.py`) and
`tests/pyref/prom_diff.py` (COL-520..539).

**filelog.** Files are identified by a fingerprint of their first `fingerprint_size` bytes, as in the
real receiver: a rename keeps the offset, a copy-truncate does not re-read the copy, a file
truncated in place restarts at 0, and a file that appears later is read from its start (`start_at`
only applies to files present at the first poll). Entries are trimmed of surrounding whitespace and
empty lines are dropped (but counted by `log.file.record_number`). An unterminated last line (or
multiline entry) is emitted after `force_flush_period` without growth. Offsets are committed only
when the pipeline accepted the batch; a refused batch is read again after one second. `offset_file`
persists `<fingerprint hex> <offset> <records>` per file (written at most once a second and at
shutdown) so a restart resumes; there is no `storage` extension (the key is accepted and ignored).
A file that cannot be opened (permissions) is skipped and retried on every poll.

Operators (`operators:` list, run in order; `on_error: send` (default) or `drop`): `regex_parser`
(`regex` with named groups, `parse_from` body, `parse_to` attributes), `json_parser` (numbers become
doubles as in the real receiver), `move`, `copy`, `add` (literal values), `remove` (a field or
`all`), `severity_parser`, with the shared `timestamp` block (`parse_from`, `layout_type`
`strptime` (default; `%Y %y %m %d %e %H %I %M %S %L %f %N %b %B %a %A %p %j %s %z %Z %T %F %R %D`),
`gotime` or `epoch` (`s ms us ns s.ns`), `layout`) and `severity` block (`parse_from`, `preset`,
`mapping` with names, ints, `Nxx` and `{min,max}`; default preset: trace/debug/info/warn/error/fatal
(+ `2`..`4`), `warning`, `err`, and 1..24). Fields: `body`, `body.x.y`, `attributes.k`,
`attributes["k.x"]`, `resource.k`. Output matches the real receiver: scope
`.../receiver/filelogreceiver`, attributes `log.file.name` (default), `log.file.path`,
`log.file.name_resolved`, `log.file.path_resolved`, `log.file.record_number`.

Not supported: `if` expressions, `recombine`/`filter`/`router` and other operators, `ordering_criteria`,
`delete_after_read`, `header`, `compression`, `storage` extensions, `include_file_owner_*`,
EXPR values in `add`,
time zones other than UTC / explicit offsets (`location`). Timestamps without a year parse as 1970.
Throughput: 1.2M records / 100 MB through filelog to `nop` in about 1.3 s after start (sandbox,
COL-452).

**prometheus.** `receivers.prometheus.config.scrape_configs` (or `scrape_configs` directly).
Scrapes are blocking and sequential (one target per tick, no keep-alive, timeout rounded up to whole
seconds); the first scrape is at startup. Text exposition 0.0.4 plus the OpenMetrics subset
(`# EOF`, `# UNIT`); counters become monotonic cumulative sums, gauges/untyped gauges, histograms
explicit-bounds histograms (cumulative buckets converted to per-bucket counts), summaries summaries,
with `prometheus.type` metadata, `# HELP` as description, `# UNIT` as unit. `job`/`instance` become
`service.name` / `service.instance.id` (plus `server.port`, `url.scheme`, `target_info` labels) on
the resource; a scraped label clashing with a target label becomes `exported_<name>` unless
`honor_labels`; `otel_scope_*` labels set the scope. Synthetic series per scrape: `up`,
`scrape_duration_seconds`, `scrape_samples_scraped`, `scrape_samples_post_metric_relabeling`,
`scrape_series_added`; a failed scrape (down, timeout, HTTP error, malformed text) emits only
those with `up` 0. Not supported: relabeling, service discovery, `params`, proxies, `sample_limit`,
exemplars, native histograms, `_created` series, the stale marker.

## Validation rule

Every component is checked against the real OpenTelemetry Collector
(contrib, `scripts/fetch_otelcol.sh`; tests `tests/test_collector_*.mojo`, COL-nnn ids) in both directions: the real collector's
exporters send into ours, and ours send into its receivers. ClickHouse is
checked against a real ClickHouse server binary.

## Out of scope for now

Full OTTL (a small subset only), tail sampling, OpAMP packages / connection-settings offers / own telemetry (the messages are parsed and ignored).

## Persistent sending queue and resource detection

`sending_queue.storage: file_storage/<id>` persists undelivered batches (OTLP
protobuf records with CRC, append-only `<exporter>.queue` plus `<exporter>.ack`,
see `src/collector/pqueue.mojo`). Extension `file_storage`: `directory`,
`create_directory`, `fsync` (default false), `timeout` (accepted), and
`max_bytes` (extension: bound on the queue file; appends beyond it are refused).
With `workers > 1` each worker uses `<directory>/worker-<i>/`. The extension
must be listed in `service.extensions`. Unacked batches are replayed in order on
start (at-least-once); torn tails are truncated, CRC-bad records skipped; on
SIGTERM undelivered batches stay on disk. `retry_on_failure` now honours
`multiplier` (default 1.5) and `randomization_factor` (default 0.5).
`num_consumers` is ignored (single loop). Tests: `tests/test_collector_pqueue.mojo` (COL-700..708).

`resourcedetection` processor: detectors `env`, `system`, `docker`, `ec2`,
`gcp`, `azure`; `override`, `timeout`, `attributes`, `fail_on_missing_metadata`,
`system.hostname_sources`, `<detector>.resource_attributes`. Cloud detectors
accept an `endpoint` override (extension, for fake metadata servers). `env` and
`system` output was diffed against otelcol-contrib 0.166 (`tests/pyref/rd_diff.sh`);
OTEL_SERVICE_NAME is ignored as in the real detector. The cloud and docker
detectors are implemented but not exercised against real or fake servers yet.

`otelarrow` exporter options: `arrow.{num_streams, disable_downgrade,
max_stream_lifetime (default 30s), prioritizer (fifo|leastloaded[N]),
wait_for_reconnect, zstd}`, `compression` (none|gzip|zstd), `headers`,
`timeout`, `keepalive` (accepted, unused), `tls`, `auth.authenticator:
basicauth/<id>` (extension `basicauth` with `client_auth.{username,password}`
sent as `Authorization: Basic`), plus the engine's `sending_queue` /
`retry_on_failure` / `storage`. One Arrow stream set per signal, `num_streams`
streams each; sends are synchronous, so `fifo` always picks stream 0 and
`leastloaded` rotates (no parallel speed-up). A stream older than
`max_stream_lifetime` is half-closed and its status awaited before reopening.
UNIMPLEMENTED from the server downgrades to unary OTLP gRPC unless
`disable_downgrade`. `wait_for_reconnect` retries 10x longer before failing a
batch back to the engine. Tests: `tests/test_collector_otelarrow_exp.mojo`
(COL-900..904, vs the real otelarrow receiver and a plain OTLP gRPC server);
resource detection: `tests/test_collector_resdetect.mojo` (COL-810..818, fake
ec2/gcp/azure servers and a fake docker unix socket in `tests/pyref/meta_server.py`);
COL-709 in `tests/test_collector_pqueue.mojo` replays through gzip and zstd.

## OpAMP (OPAMP-001..OPAMP-401)

`extensions: opamp` makes mojo-otelcol an OpAMP agent. It behaves like the contrib
`opamp` extension (reports to the server) plus the part the contrib
`opampsupervisor` plays (takes remote configuration and applies it), in one process.

```yaml
extensions:
  opamp:
    server:
      ws:                      # or `http:`; the endpoint scheme picks the transport
        endpoint: wss://opamp.example.com/v1/opamp   # ws:// wss:// http:// https://
        headers: {Authorization: "Bearer ${env:OPAMP_TOKEN}"}
        tls: {ca_file: /etc/ca.pem}                  # insecure_skip_verify; no client certs
        # polling_interval: 30s                      # http only
    instance_uid: 0192f3a2-...                        # optional; default: generated and persisted
    state_dir: /var/lib/mojo-otelcol                  # instance_uid, remote_config.yaml/.hash (default ./mojo-otelcol-state)
    heartbeat_interval: 30s
    capabilities:
      reports_effective_config: true                  # default true
      reports_health: true                            # default true
      reports_heartbeat: true                         # default true
      accepts_remote_config: false                    # default false (the contrib extension has no such option)
      reports_remote_config: false
    agent_description:
      identifying_attributes: {}                      # extra / overriding attributes
      non_identifying_attributes: {team: infra}
    backoff: {initial_interval: 1s, max_interval: 60s}  # reconnect (+ up to 25% jitter)
service:
  extensions: [opamp]
```

**Transports.** WebSocket (RFC 6455 client over `net.Conn`, TLS for `wss`): upgrade
handshake with `Sec-WebSocket-Accept` verified, masked frames, ping/pong, close
handshake, fragmented messages, every payload preceded by the varint header `0`. HTTP:
`POST` of `application/x-protobuf` every `polling_interval` (a change, such as a remote
config status, is sent at once), `Opamp-Instance-Uid` header, keep-alive, `Retry-After`
honoured on 429/503. A lost connection is retried with exponential backoff; telemetry keeps
flowing meanwhile. On SIGTERM an `AgentDisconnect` (with `StatusStopping` health) is sent.

**Messages** (`src/opamp/proto.mojo`, byte-exact against Python protobuf generated from the real
`opamp.proto`, `tests/pyref/gen`): AgentToServer (instance_uid, sequence_num from 0, agent_description,
capabilities, health, effective_config, remote_config_status, agent_disconnect, flags,
custom_capabilities) and ServerToAgent (error_response with retry_info, remote_config,
flags `ReportFullState`, capabilities, agent_identification, command, custom_capabilities;
`connection_settings`, `packages_available`, `custom_message` are parsed and ignored).
The first message after (re)connecting, and any after `ReportFullState`, is a full report;
later messages carry what changed. `instance_uid` is 16 bytes (UUIDv7), persisted in
`state_dir`; the server may replace it (`agent_identification`).

**Description** like the contrib collector: identifying `service.name` (`mojo-otelcol`),
`service.version`, `service.instance.id`; non-identifying `os.type`, `os.description`,
`host.name`, `host.arch`. **Health** is a tree: `extensions` -> `extension:<id>`, and
`pipeline:<id>` -> `receiver:<id>`, `processor:<id>`, `exporter:<id>`.

**Remote config** (`accepts_remote_config: true`): every file of the AgentConfigMap
is YAML (or JSON); the default file (`""`) first, then the others by name, are merged
into one remote config, which is merged into the base config file exactly as the
opampsupervisor merges (maps recursively, scalars and lists replace). The `opamp` extension
always comes from the base file. The result is checked (YAML, structure, references, component
settings), then applied; the hash is echoed in `RemoteConfigStatus`: APPLYING, then APPLIED or
FAILED with the error text. The last good remote config is persisted atomically
(`state_dir/remote_config.yaml`, `.hash`) and re-applied at startup before the server is
reached; a config whose hash was already processed is not applied twice.

- `workers: 1`: validation first (a rejected config never touches the running pipelines), then
  the running collector is stopped (listeners closed, queues drained), the new one started and,
  if that fails (for instance a port in use), the previous config is started again (rollback)
  and FAILED reported. Receivers are rebound, not handed over: ports are unbound for the length
  of the drain.
- `workers > 1`: the supervisor process runs the agent and validates; the new config is written
  to `state_dir/effective-N.yaml` and workers are restarted one at a time (each gets 0.5 s to
  prove it started). A worker that cannot start it (exit 78) aborts the roll: the workers
  already restarted return to the previous config, FAILED is reported.
- **SIGHUP** re-reads the config file (and re-applies the remote config on top); a bad file is
  refused and logged, the running config stays.

**Differences from the contrib implementations** (v0.166.0, `tests/test_opamp_compare.mojo`):
- No `available_components`, `package_statuses` (opamp-go sends it empty), packages, connection
  settings, own telemetry, restart command. The real extension also reports `ReportsAvailableComponents`
  (capability bit 0x4000): ours does not.
- `service.instance.id` equals the instance uid; the real extension uses a separate random UUID.
- The real WebSocket client sends the effective config in a second message; ours puts it in the full report.
- The real extension does not apply remote config at all (the supervisor does); capabilities `accepts_remote_config`
  / `reports_remote_config` are our additions. The supervisor reports the collector's resolved
  effective config; ours reports the merged config text (env references unexpanded, no defaults added).
- A rejected or failing config is rolled back here; the real supervisor leaves the agent crashed
  and reports FAILED ("Agent exited unexpectedly").
- HTTP: ours sends a final POST with `AgentDisconnect`; the real client sends none.
- Not implemented: client certificates (`tls.cert_file`), proxies, `Content-Encoding: gzip` requests.

**Limitations.** One loop thread: connecting and HTTP exchanges block the collector for at most
5 s (an unreachable server that drops packets stalls receivers that long; a refused connection
is instant). Config bodies are limited to 64 MiB. Multi-worker mode does not report per-worker health.
Run `scripts/fetch_otelcol.sh scripts/fetch_opampsupervisor.sh` to enable the comparison test.
