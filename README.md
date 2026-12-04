# mojo-otel

An OpenTelemetry sender written in Mojo that speaks the
[OpenTelemetry Arrow protocol (OTAP)](https://github.com/open-telemetry/otel-arrow)
and OTLP/HTTP. No Mojo dependencies: sockets, TLS (the OpenSSL shipped with the
Mojo toolchain), HTTP/1.1, HTTP/2 + HPACK, gRPC, protobuf and the Arrow IPC
writer are all in this repo.

**Status: early.** Logs, traces and metrics work end to end over OTAP, and are
checked against the real OpenTelemetry Collector's `otelarrow` receiver. Dictionary-encoded
columns (Dict(u8) -> Dict(u16) -> plain, with schema resets) are used for
attribute keys/values, scope, severity text, trace/span ids and names.

| Piece | Where | Verified against |
| --- | --- | --- |
| TCP + TLS 1.2+ (verified, SNI, ALPN) | `src/net.mojo` | Python HTTPS/gRPC servers, private CA |
| HTTP/1.1 client | `src/http/` | Python `http.server` (plain + TLS) |
| OTLP/HTTP JSON logs exporter (batching, retry) | `src/otlp/` | Python receiver, JSON parse |
| Arrow IPC stream writer | `src/arrow/` | `pyarrow.ipc.open_stream` |
| protobuf (Arrow service messages) | `src/proto/` | Python `protobuf`, byte for byte |
| HPACK, HTTP/2, gRPC streaming client | `src/h2/`, `src/grpc/` | `grpcio` server, plain + TLS |
| OTAP logs, traces, metrics (gauge, sum, histogram, exponential histogram, summary, exemplars, flags) + gRPC exporters | `src/otap/` | pyarrow, and the **real OpenTelemetry Collector** (`otelarrow` receiver) |
| `Logger` facade over any log exporter | `src/sdk/logger.mojo` | OTLP/HTTP server |

## Use

```mojo
from mojo_otel.telemetry import Telemetry
from mojo_otel.sdk.types import KeyValue

def main() raises:
    var t = Telemetry("localhost", 4317, "my-service")   # OTAP/gRPC endpoint
    t.logger.info("started")

    var span = t.tracer("app").start_span("work")
    span.set_attribute("user", "ada")
    span.end()

    var requests = t.meter("app").counter(t.meters, "requests", "1", "requests", True)
    requests.add(t.meters, 1, List[KeyValue]())

    t.shutdown()   # flushes logs, spans and metrics
```

Use `Telemetry(..., use_tls=True, ca_file="ca.pem")` for TLS. Lower-level pieces:
`OtapLogExporter` / `OtapTraceExporter` / `OtapMetricExporter`, `TracerProvider`
(samplers, W3C propagation), `MeterProvider` (counters, histograms, gauges,
observables, delta/cumulative), and `HttpLogExporter` for OTLP/JSON.

## Collector: `mojo-otelcol`

A collector written in Mojo, driven by a YAML config like the real one. See
[docs/collector.md](docs/collector.md) for the design, config reference and OTTL
grammar.

```yaml
receivers:
  otlp:
    protocols: {grpc: {endpoint: 0.0.0.0:4317}, http: {endpoint: 0.0.0.0:4318}}
  otelarrow:
    protocols: {grpc: {endpoint: 0.0.0.0:4319}}
processors:
  memory_limiter: {limit_mib: 512}
  batch: {}
exporters:
  clickhouse: {endpoint: http://localhost:8123, database: default, create_schema: true}
service:
  pipelines:
    logs: {receivers: [otlp, otelarrow], processors: [memory_limiter, batch], exporters: [clickhouse]}
```

```bash
rwx sandbox exec -- pixi run mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o build/mojo-otelcol
build/mojo-otelcol validate --config config.yaml
build/mojo-otelcol --config config.yaml
```

Receivers: `otlp` (gRPC and HTTP, protobuf and JSON, gzip, TLS), `otelarrow` (gRPC gzip/zstd/zstdarrowN).
Processors: `batch`, `memory_limiter`, `resource`, `attributes`, `filter`,
`transform` (OTTL subset incl. `ParseJSON`, `merge_maps`, `flatten`; the ClickStack `transform` blocks run unmodified). Exporters: `clickhouse` (ClickStack schema),
`otlphttp`, `otelarrow`, `file`, `debug`. Extensions: `health_check` (path, response body, pipeline failure check), `zpages`, `basicauth` / `bearertokenauth` / `headers_setter` (server and client side), `opamp` (OpAMP agent over WebSocket or HTTP: reports health/effective config, applies remote config with rollback; SIGHUP reloads the config file, see docs/collector.md). Checked in
both directions against the real OpenTelemetry Collector and against a real
ClickHouse.

`testdata` can replay OTLP/JSON and protobuf files (`path`, `loop`, `rate`, `timestamps`), and
`service.telemetry` serves Prometheus self metrics (`/metrics`, the real collector's names) and
structured logs; see docs/collector.md.

Benchmarks against the real Collector, fuzz/chaos tests and an opt-in soak are described in
[bench/README.md](bench/README.md), `tests/test_fuzz_*.mojo` and `scripts/soak.sh` (`SOAK=1`).

## Develop

Targets the newest Mojo, the **1.3 nightly line** (stable 1.2.0 is no longer
supported: 1.3 redesigned pointers and allocation). The exact build is pinned by
`pixi.lock`; bump it with `pixi update mojo`.

```bash
pixi install --locked
pixi run test                       # whole suite
rwx sandbox exec -- pixi run test   # same, in the RWX sandbox (Linux, like CI)
pixi run mojo run -I build -I . tests/test_otap_logs.mojo   # one file
```

Run builds, tests and servers in the RWX sandbox only (never as a local workload); local use is
editing, git and the `gh` / `rwx` CLIs:

- `export RWX_ACCESS_TOKEN="$(printenv RWX_ACCESS_TOKEN_<OWNER>)"`, then `rwx sandbox exec -- <cmd>`
  from your own worktree directory (each worktree gets its own sandbox).
- One git worktree per agent: `git worktree add -b <branch> ../mojo-otel-<name> origin/main`; add
  explicit file paths (never `git add -A`) and never switch branches in another agent's directory.
- Long suites: `rwx sandbox background --key suite -- bash -c 'pixi run bash scripts/test.sh > /tmp/suite.log 2>&1; echo done >> /tmp/suite.log'`,
  poll with `rwx sandbox exec -- tail -5 /tmp/suite.log` or `rwx sandbox background logs --key suite --follow`;
  stop with `rwx sandbox background stop --key suite` and `rwx sandbox stop`.
- Tests must be deterministic on 2-CPU containers (poll for conditions, no fixed sleeps). A test that
  needs the built collector references `MOJO_OTELCOL_BIN` (or `pyref.colproc`) and `scripts/test.sh`
  builds the binary for it.

`mojo run` needs `build/mojo_otel -> ../src` (`scripts/test.sh` creates it).
`tests/test_e2e_collector.mojo` downloads the contrib Collector
(`scripts/fetch_otelcol.sh`) and checks what it decodes.

See `docs/decisions.md` for spec notes (including an inconsistency in the OTAP
spec's AnyValue type codes).

## Credits

Design follows [tamnd/mojo.httpx](https://github.com/tamnd/mojo.httpx) for the
TLS approach and [nsalerni/mojo-http2](https://github.com/nsalerni/mojo-http2)
for HTTP/2 structure (both Apache-2.0); code here is newly written. The HPACK
Huffman table is from python-hyper/hpack (MIT).
