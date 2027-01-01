# mojo-otel

OpenTelemetry in Mojo, in two parts:

- **An SDK and sender** for logs, traces and metrics that speaks the
  [OpenTelemetry Arrow protocol (OTAP)](https://github.com/open-telemetry/otel-arrow)
  and OTLP/HTTP.
- **`mojo-otelcol`, a collector** configured with YAML like the real one: OTLP, OTAP, file and
  Prometheus receivers, processors (including an OTTL implementation), a ClickHouse exporter that
  writes ClickStack's schema, OpAMP remote configuration, and authentication extensions.

There are no Mojo package dependencies. Sockets, TLS (the OpenSSL that ships with the Mojo
toolchain), HTTP/1.1, HTTP/2 with HPACK, gRPC, protobuf, the Arrow IPC reader and writer, a regex
engine and the OTTL interpreter all live in this repo.

## Status

Pre-1.0 and under active development. What "works" means here is concrete: every component is
compared against the real OpenTelemetry Collector (contrib v0.166.0) or a real server, in CI, on
the same inputs.

- **Sender:** logs, traces and metrics over OTAP (dictionary encoding, schema resets, gzip/zstd,
  pipelined batches, retries) and OTLP/HTTP, with a tracer, a meter and a one-call `Telemetry` setup.
- **Collector:** receivers `otlp` (gRPC and HTTP), `otelarrow`, `filelog`, `prometheus`; processors
  `batch`, `memory_limiter`, `resource`, `resourcedetection`, `attributes`, `filter`, `transform`;
  exporters `clickhouse`, `otlphttp`, `otelarrow`, `file`, `debug`; extensions `health_check`,
  `zpages`, `basicauth` (including bcrypt), `bearertokenauth`, `headers_setter`, `http_forwarder`,
  `file_storage` (persistent queue) and `opamp`. OTTL: 131 of 133 functions and 3,164 of 3,204
  differential test statements match the real transform processor
  ([docs/ottl-coverage.md](docs/ottl-coverage.md)).
- **Platforms:** Linux x86_64 and arm64, and macOS arm64 (where `--workers` runs one process,
  because macOS does not balance connections across processes sharing a port).
- **Toolchain:** the newest Mojo nightly (the 1.3 line), pinned in `pixi.lock`. A daily workflow
  opens a PR when a newer nightly exists.
- **Performance:** one process reaches roughly 40 to 70 percent of the real Collector's throughput
  (depending on the scenario) while using several times less memory; `--workers N` scales across
  cores and reaches about the real Collector's rate on 4 workers for OTLP gRPC logs. Numbers,
  method and caveats: [bench/README.md](bench/README.md).
- **Known limits:** delivery is at-least-once (a retry after a lost response can duplicate data);
  there is no background export thread because threads are not safe in Mojo 1.3 here (use
  `Telemetry.tick()`); a few OTTL functions are missing (`ParseSeverity`, `ExtractGrokPatterns`).
  Design notes and decisions: [docs/decisions.md](docs/decisions.md).

| Piece | Where | Verified against |
| --- | --- | --- |
| TCP + TLS 1.2+ (verified, SNI, ALPN), non-blocking server TLS | `src/net.mojo`, `src/server/` | Python HTTPS/gRPC servers and clients, private CA |
| HTTP/1.1 client (keep-alive, gzip, proxy) and server | `src/http/`, `src/server/` | Python `http.server`, `curl`, the real Collector's exporters |
| General HTTP client (`GeneralHttpClient`: ALPN h2/1.1 fallback, h2c opt-in, redirects, streaming bodies, retries, typed error kinds) | `src/http/general.mojo` | Raw Python 1.1/h2/TLS-ALPN servers (`tests/test_http_general.mojo`) |
| HTTP/2, HPACK, gRPC client and server (streaming, concurrent streams, gzip, zstd) | `src/h2/`, `src/grpc/`, `src/server/` | `grpcio`, the real Collector's exporters |
| Protobuf: OTLP and OTAP messages | `src/proto/`, `src/otlp/` | Python `protobuf` and `opentelemetry-proto`, byte for byte |
| Arrow IPC writer and reader | `src/arrow/` | `pyarrow`, and the real Go encoder's output |
| OTAP encoders and decoders (logs, traces, metrics) and gRPC exporters | `src/otap/` | `pyarrow` and the real `otelarrow` receiver and exporter |
| OTLP/HTTP JSON and protobuf exporters (logs, traces, metrics) | `src/otlp/` | the real `otlp` receiver |
| SDK: `Telemetry`, tracer, meter, views, exemplars, logger | `src/sdk/`, `src/telemetry.mojo` | the real Collector's file exporter output |
| Collector `mojo-otelcol` | `src/collector/`, `cmd/mojo-otelcol/` | the real Collector in both directions; a real ClickHouse |
| OpAMP agent | `src/opamp/` | the real `opamp` extension and `opampsupervisor` |
| WebSocket client (RFC 6455 over `net.Conn` via the OpAMP client; a general `http/websocket.mojo` extraction waits for a second consumer, and brotli is deferred — see [docs/decisions.md](docs/decisions.md)) | `src/opamp/ws.mojo` | `tests/test_opamp_e2e.mojo`, `tests/test_opamp_tls.mojo` |

Licensed under Apache-2.0 (see [LICENSE](LICENSE)).

## Use

Install from the Modular community channel (recipe in
[`recipes/mojo-otel/`](recipes/mojo-otel/recipe.yaml), pinned to stable
Mojo 1.3):

```toml
channels = ["conda-forge", "https://conda.modular.com/max", "https://repo.prefix.dev/modular-community"]
[dependencies]
mojo-otel = "*"
```

Then add the installed package to your build's include path
(`mojo build -I "$PREFIX/lib/mojo" ...`, or `-I .pixi/envs/default/lib/mojo`
with pixi):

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

## Python extension

`src/mojo_otel_python.mojo` builds a CPython extension (**3.14 only** today)
exporting one class, `Telemetry`:

```python
import mojo_otel_python
t = mojo_otel_python.Telemetry(endpoint="https://otlp.example.com", service_name="svc",
                               environment="production", headers_text="x-api-key=secret, other=1")
t.log(20, "message")                      # Python logging level
t.record_operation("webhook", 0.2, "ok")  # one span + a count + a duration
t.flush()                                 # POST /v1/{logs,traces,metrics}
```

It speaks OTLP/HTTP with JSON only (no gRPC, no OTAP). `headers_text` is
comma-separated `name=value` pairs. Unlike the Mojo-native SDK, nothing is sent
until `flush()`; each request has a 2 s timeout, is never retried, and a failed
batch is dropped, so telemetry cannot stall its caller.

Build it (output plus bundled libraries, `$ORIGIN` rpath, import check):

```bash
pixi run -e python314 build-python-ext [OUT_DIR] [LIB_DIR]
```

The extension is compiled for a portable CPU baseline (`x86-64-v2` on x86_64,
`generic` on aarch64) so it runs on hosts other than the builder. Override with
`MOJO_OTEL_TARGET_CPU=<cpu>` (e.g. `x86-64-v3`), or `host` for host-tuned code.

The `.rwx/python-ext.yml` and `.rwx/python-ext-arm64.yml` workflows build it on linux x86_64/aarch64 for every relevant PR,
packs a wheel (`scripts/make_wheel.py`) and smoke-tests it in a clean venv. Run it
with `--init release-tag=<tag>` set to attach the wheels and `.sha256` files to a GitHub release.
Every merged Mojo bump (`pixi.lock` on `main`) also publishes to a `wheels-<sha>`
release; the release notes and the wheel `METADATA` record the pinned Mojo version.

**Installing a wheel.** The supported URL form is
`https://github.com/elviskahoro/mojo-otel/releases/download/wheels-<sha>/<file>.whl`
(the `.sha256` file sits next to it). Pin the URL and its hash. Releases are
never deleted, so a pinned URL stays valid; per-SHA releases simply accumulate.
There is no `latest` pointer. Find the newest release with:

```bash
gh release list -R elviskahoro/mojo-otel --limit 1 --json tagName --jq '.[0].tagName'
```

Linux wheels are tagged `manylinux_2_35` (Mojo's runtime needs glibc 2.35, which `auditwheel show` verifies in CI); set `WHEEL_PLAT` to override the
platform tag if it suggests a different one. Wheels stay on GitHub releases, not PyPI,
because they embed a nightly Mojo runtime tied to `pixi.lock`. Only CPython 3.14 is built, and no macOS arm64 wheel: this repo's GitHub runners don't support
macOS, so the build script's Darwin branch stays untested.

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

Run builds, tests and servers in the RWX sandbox only (never as a local workload, and never in an agent's own workspace VM such as Conductor's; see `AGENTS.md`); local use is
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
