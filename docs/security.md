# Security review: mojo-otelcol and the SDK

Adversarial review of our own code, done by reading it and by attacking our own
processes on localhost. Defensive scope only. Attack tests live in
`tests/test_sec_server.mojo` (driver `tests/pyref/sec_attack.py`) and
`tests/test_sec_units.mojo`; `grep -r SEC-020 tests/` finds the test for an id.

## Threat model

Assets: the telemetry in flight and on disk (queues, file exporter output), the
credentials in the config (auth tokens, ClickHouse password, proxy credentials),
the host (files, network position, CPU/memory), and the integrity of the config.

Trust boundaries, from least to most trusted:

| Boundary | Trust | Examples |
| --- | --- | --- |
| Network clients of the receivers and extensions | Untrusted | OTLP gRPC/HTTP, OTAP, http_forwarder ingress, health_check, prometheus targets (responses) |
| Servers we call | Semi-trusted | exporters' backends, ClickHouse, resource-detection metadata endpoints, OpAMP server |
| OpAMP remote config | Semi-trusted | only when `accepts_remote_config: true` (off by default) |
| Local config file, environment | Trusted | operator-controlled |
| Local users on the host | Untrusted for secrecy | other accounts reading queue/state files |

In scope: parsers and servers reachable from the network, decompression, outbound
request construction, file creation (modes, names), defaults, supply chain.
Out of scope: the host OS, container escape, physical access, a malicious
operator, TLS library (OpenSSL) vulnerabilities, DoS by raw bandwidth.

A hostile OpAMP server can change the config (add a file exporter to any path,
http_forwarder, filelog of any file). That is inherent to remote config and is
why `accepts_remote_config` defaults to false, like the real extension. Turn it
on only for a server you trust as much as the operator.

## Findings

Severity is for a default or commonly used deployment. "Not vulnerable" rows
record what was attacked and held.

| ID | Area | Finding | Severity | Status | Test |
| --- | --- | --- | --- | --- | --- |
| SEC-001 | HTTP/1.1 | Bare CR, bare LF and NUL inside the request head were accepted (the parser skipped one byte after a bare CR), a parser differential with any front proxy | Medium | Fixed | SEC-001a-d |
| SEC-002 | HTTP/1.1 | Two `Transfer-Encoding` headers were accepted (the first won) | Low | Fixed | SEC-002c |
| SEC-002 | HTTP/1.1 | CL+TE, conflicting/duplicate/signed/hex CL, `TE :` with space, obs-fold, chunk size overflow/junk/huge, bad chunk CRLF, `gzip, chunked`, bad versions | n/a | Not vulnerable | SEC-002a-s |
| SEC-003 | HTTP/1.1 | Chunked trailers had no total size cap: a client could keep a connection and parser busy forever | Medium | Fixed | SEC-003 |
| SEC-004 | HTTP/1.1 | Keep-alive pipelining desync, request-in-body | n/a | Not vulnerable | SEC-004a-b |
| SEC-005 | HTTP/1.1 | Oversized header block, request line, 20000 headers | n/a | Not vulnerable (431) | SEC-005a-c |
| SEC-006/007 | HTTP/1.1 | TRACE reflection, HEAD body, unknown Expect, absolute-form target, CRLF in the path echoed in a response | n/a | Not vulnerable | SEC-006a-d, SEC-007 |
| SEC-008 | HTTP/1.1 | Slowloris (dribbled request head) | n/a | Not vulnerable (dropped at `request_timeout`, 30 s) | SEC-008 |
| SEC-010 | OTAP / Arrow | The uncompressed length of a zstd Arrow buffer was attacker-declared with a 1 GiB cap per buffer and no cumulative cap: a few KB of RLE zstd could force gigabytes | High | Fixed (64 MiB per buffer, 256 MiB per batch) | SEC-010 (units) |
| SEC-010 | Decompression | gzip bomb on HTTP bodies (200 MB of zeros in 200 KB), gRPC gzip (60 MB) and zstd (78 MB) bombs, oversized gRPC message. HTTP client, gRPC client and server paths all use a capped decoder (`gzip_decompress`/`zstd_decompress_capped` with `max_out`) | n/a | Not vulnerable (413 / RESOURCE_EXHAUSTED, RSS flat) | SEC-010a-f |
| SEC-020 | HTTP/2 | No flood accounting: Rapid Reset (CVE-2023-44487), PING, SETTINGS, WINDOW_UPDATE, PRIORITY, empty-DATA and refused-stream floods were processed without limit (CPU, and output frames queued without bound) | High | Fixed: 400 RST/s and 2000 control frames/s per connection, then GOAWAY(ENHANCE_YOUR_CALM); also closes when the peer stops reading replies | SEC-020a-g |
| SEC-020h | HTTP/2 | `SETTINGS_INITIAL_WINDOW_SIZE` could push a stream send window past 2^31-1 | Low | Fixed (FLOW_CONTROL_ERROR); no dedicated test | none |
| SEC-021 | HTTP/2 | CONTINUATION flood (CVE-2024-27983 class), 1-byte CONTINUATION frames | n/a | Not vulnerable (header block capped at 64 KiB) | SEC-021a-c |
| SEC-022-025 | HTTP/2 | Oversized frame, PUSH_PROMISE, even stream ids, stream 0, HPACK bomb (4 KB table entry referenced 50k times), huge table size update, 300 concurrent streams, 4 GB gRPC length prefix | n/a | Not vulnerable | SEC-022a-d, SEC-023a-d, SEC-024, SEC-025 |
| SEC-030 | Decoders | 1M-deep nested JSON, 100k-deep protobuf AnyValue | n/a | Not vulnerable (depth caps: JSON 1000, proto 64, CBOR 64, Arrow 32) | SEC-030a-c |
| SEC-040 | Outbound | CR/LF/NUL in configured headers, URL path/host or method reached the request head of the HTTP client (header injection from config or remote config) | Medium | Fixed (refused before connecting) | SEC-040 (units) |
| SEC-041 | http_forwarder | The ingress request target was appended to the egress URL: `GET @evil:80/x` re-pointed the request (userinfo) and `//host`, absolute-form and `*` produced garbage URLs: SSRF to any host by an ingress client | High | Fixed (only origin-form targets, others 400) | SEC-041a-e |
| SEC-042 | ClickHouse | `ttl` starting with `INTERVAL` was spliced raw into the `CREATE TABLE` DDL | Low (config trust) | Fixed (charset check) | SEC-042 |
| SEC-042 | ClickHouse | Database/table names (`quote_ident` escapes backtick and backslash) and row data (JSONEachRow encoder escapes all strings) | n/a | Not vulnerable | tests/test_clickhouse_encode.mojo |
| SEC-050 | Files | Queue, state and exporter files were created 0644 and directories 0755: telemetry and remote config (which can carry secrets) readable by other local users | Medium | Fixed (`umask 077` at startup; queue files 0600, dirs 0700; matches the real collector) | SEC-050 |
| SEC-051 | Files | Worker stderr/stat files and the effective-config directory used predictable `/tmp/mojo-otelcol-<pid>` names (symlink clobbering by another local user) | Low | Fixed (`mkdtemp`, 0700) | review |
| SEC-060 | OpAMP | `tls.insecure: true` silently disabled certificate verification for wss/https | High | Fixed (only `insecure_skip_verify` does, like configtls) | SEC-060 (units) |
| SEC-070 | Regex | The failure memo allocated `splits x input` bytes (gigabytes for large inputs). ReDoS: the engine is a memoised backtracker, linear in program x input, with an explicit stack | Low | Fixed (cap 256 MiB: no match beyond it). Evil patterns `(a*)*b`, `(a+)+$` on 50k chars: not vulnerable | SEC-070 (units) |
| SEC-080 | Defaults | `health_check` defaulted to `0.0.0.0:13133` (the real collector binds localhost since v0.104). OTLP receivers, zpages, self-telemetry and http_forwarder already default to loopback | Medium | Fixed | SEC-080 |
| SEC-090 | Supply chain | `fetch_otelcol.sh`, `fetch_opampsupervisor.sh` executed unverified downloads; `fetch_clickhouse.sh` fetched the unauthenticated `master` build | High (CI) | Fixed: pinned SHA-256 (GitHub release asset digests), fail closed; ClickHouse pinned to a stable release | scripts |
| SEC-091 | Supply chain | CI installed pixi by piping the `pixi.sh` install script | Medium (CI) | Fixed: pinned release tarball with SHA-256 in all `.rwx/*.yml` | CI |
| SEC-092 | CI | Third-party actions pinned by tag; GitHub Actions workflows (since removed; CI is RWX-only) | Medium (CI) | Fixed: commit SHAs with tag comments; `contents: read`; `persist-credentials: false`. `bump-mojo` keeps `contents` + `pull-requests` write (needs push and PR). No `pull_request_target`, no secrets besides `GITHUB_TOKEN` | workflows |
| SEC-100 | Decompression | No server-wide budget: each HTTP/1 connection could inflate 64 MiB (`max_decoded_bytes`) and there are up to 1024 connections | Medium | Fixed: one in-flight decoded-bytes budget per collector (default 256 MiB, `MOJO_OTELCOL_MAX_INFLIGHT_DECODED_MIB`) shared by the HTTP/1 receivers (request bodies, gunzip capped to what is left), gRPC messages (gzip/zstd likewise) and Arrow batch decompression; over budget is 429 / RESOURCE_EXHAUSTED naming the budget. The poll loop is single threaded, so today the pool is held for one message at a time: it caps the peak at the budget (a single message cannot exceed it) and stays correct if handling ever overlaps. Arrow dictionary batches are not counted | SEC-100a-e (attack), SEC-100 (units) |
| SEC-101 | basicauth | An unknown user returned before any bcrypt work (timing user enumeration), and the per-user lockout let anyone lock a real user out for the window by failing logins as that user | Low | Fixed: unknown users cost one dummy bcrypt of the same cost (shares the `bcrypt_budget`, so no free CPU amplification); a locked user is throttled to one verification per second instead of shut out, so the right password still gets in and a guesser is held to 1 guess/s/user. Chosen over per-source accounting because the peer address does not reach the auth layer. Residual: a locked-out user answers faster than an unknown one when the attempt is throttled, and a known user with a non-bcrypt entry is not equalised | SEC-101 (units) |
| SEC-102 | http_forwarder | Followed redirects across schemes (https to http downgrade, target chosen by the upstream) and echoed the egress URL, including any userinfo, in 502 bodies | Low | Fixed: an https to http redirect is refused (502); userinfo is replaced by `REDACTED` in the 502 body. Redirects to other hosts of the same scheme are still followed like Go's client, and the `authorization`/cookie headers are dropped on a cross-origin hop | SEC-102 (units) |
| SEC-104 | xmlfuncs | GetXML `//a` on a document nested 10000 deep serialised every subtree: about n^2/2 bytes | Low | Fixed: serialisation stops past 16 MiB and GetXML raises | SEC-104 (units) |
| SEC-105 | xmlq | Each distinct `xmlns:pN` added a prefix looked up linearly by every later element: quadratic | Low | Fixed: more than 1024 prefixes in a document is a parse error | SEC-105 (units) |
| SEC-106 | fileglob | `{a,b}` repeated k times expanded to 2^k patterns and k `**` segments matched in O(path^k); the pattern comes from config or OpAMP remote config | Low | Fixed: brace expansion capped at 1024 alternatives; `**` matching memoises failures (polynomial). Filesystem walking with stacked `**` is bounded only by the existing depth limit | SEC-106 (units) |
| SEC-107 | OTTL Format | `%<width>d` / `%.<prec>f` were uncapped: a config string such as `%2000000000s` built a multi-gigabyte pad (and the digit loop could overflow) | Low (config trust) | Fixed: width or precision above 1e6 yields `%!(BADWIDTH)` / `%!(BADPREC)` like Go. Split/Concat output is bounded by input size | SEC-103 (ottl funcs) |

### Reviewed, open (GitHub issues)

| ID | Finding | Severity |
| --- | --- | --- |
| SEC-103 | Follow-up audit, partly done. Reviewed and found sound: htpasswd parsing edge cases and the bcrypt cost bound (`max_bcrypt_cost` 4..16, hashes above it refuse to load; pinned by SEC-103 units), `/debug/*` pages (they list only component ids, counters and runtime stats, no config values or secrets). Still not deeply reviewed or attacked: OTAP decode row/dictionary caps, XML/XPath entity and recursion limits, OTTL loops, filelog globs and symlinks, TLS cipher configuration, hostname verification through CONNECT proxies, SIGHUP reload races, Buf bounds/fd-leak audit, pixi.lock integrity | n/a |

### Behaviour notes

- filelog follows symlinks and does not confine globs to a directory: whoever
  writes the config (or remote config) can read any file the process can read.
- The file exporter writes to any path the config names.
- Passwords in `basicauth` `htpasswd` are compared in constant time except for
  user lookup of non-bcrypt entries (SEC-101). Credentials are not written to logs by the auth code.

## Updating pins

Pinned hashes are the GitHub release asset digests:

```bash
gh api repos/open-telemetry/opentelemetry-collector-releases/releases/tags/vX.Y.Z \
  --jq '.assets[]|"\(.digest) \(.name)"' | grep -E 'contrib_.*(linux|darwin)_(amd64|arm64).tar.gz'
gh api repos/open-telemetry/opentelemetry-collector-releases/releases/tags/cmd/opampsupervisor/vX.Y.Z \
  --jq '.assets[]|"\(.digest) \(.name)"'
gh api repos/ClickHouse/ClickHouse/releases/tags/vX-stable --jq '.assets[]|"\(.digest) \(.name)"'
gh api repos/prefix-dev/pixi/releases/tags/vX.Y.Z --jq '.assets[]|"\(.digest) \(.name)"'
```

Edit the `case` tables in `scripts/fetch_*.sh` and the pixi hash in `.rwx/*.yml`.
A version override without a matching pin needs `OTELCOL_SHA256`,
`OTELCOL_SUPERVISOR_SHA256` or `CLICKHOUSE_SHA256`; with none the scripts fail.
