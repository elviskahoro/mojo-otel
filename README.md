# mojo-otel

An OpenTelemetry sender written in Mojo that speaks the
[OpenTelemetry Arrow protocol (OTAP)](https://github.com/open-telemetry/otel-arrow)
and OTLP/HTTP. No Mojo dependencies: sockets, TLS (the OpenSSL shipped with the
Mojo toolchain), HTTP/1.1, HTTP/2 + HPACK, gRPC, protobuf and the Arrow IPC
writer are all in this repo.

**Status: early.** Logs, traces and metrics work end to end over OTAP, and are
checked against the real OpenTelemetry Collector's `otelarrow` receiver. Not
implemented: CBOR
(map/array) attribute values, dictionary-encoded columns, pipelined batches.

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
from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource

def main() raises:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    var ex = OtapLogExporter("127.0.0.1", 4317, res, batch_size=512)
    var r = LogRecord("hello")
    r.attributes.append(KeyValue("n", AnyValue(1)))
    ex.emit(r^)
    ex.shutdown()
```

Use `OtapLogExporter(..., use_tls=True, ca_file="ca.pem")` for TLS. For
collectors without OTAP, `HttpLogExporter("http://host:4318", res)` sends
OTLP/JSON.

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
