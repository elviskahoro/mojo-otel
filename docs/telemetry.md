# Telemetry schema: Weaver registry, Mojo codegen, live-check

mojo-otel consumes a shared [OTel Weaver](https://github.com/open-telemetry/weaver)
registry instead of defining a second, divergent one. The registry is owned by
IncidentIOSS ([SanhedrinTech/incidentio-oss](https://github.com/SanhedrinTech/incidentio-oss),
`telemetry/registry/`); this repo vendors a **pinned snapshot** at
`telemetry/registry/incidentioss/` (provenance: its `SOURCE.md` — commit
`b001384a9afe283db03b6bb1fd1198559e5dfd1b`, registry version `0.1.0`, upstream
semconv **1.37.0**). The same signal names therefore come out of the Python and
Mojo emitters byte-identical.

Decisions (from issue #97's open questions):

- **Registry format:** Weaver v1 `groups`, same as IncidentIOSS — Weaver
  0.30.0 validates/resolves/diffs/generates against v1 stably; v2
  `definition/2` was still release-candidate at pin time. Revisit on Weaver 1.x.
- **Template-set home:** this repo (`telemetry/templates/mojo/`), vendored by
  anyone who needs Mojo constants. It consumes any registry passed with `-r`,
  so it is not tied to IncidentIOSS beyond the pinned snapshot.
- **Collector-side validation:** stays external (Weaver live-check in CI).
  `mojo-otelcol` gains no validation processor: checking incoming signals
  against a registry is what live-check does, and adding a second enforcement
  point would drift from it. Revisit only if a user needs inline dropping.

## Code generation

Templates live in `telemetry/templates/mojo/` (miniJinja, `weaver.yaml`).
Generated, do-not-edit Mojo constants (checked in):

- `src/incidentioss/attributes.mojo` — attribute-name constants plus
  enum-member value constants (e.g. `INCIDENTIOSS_INCIDENT_EVENT_KIND_TRIGGERED = "triggered"`)
- `src/incidentioss/signals.mojo` — metric-name constants
- `src/incidentioss/events.mojo` — event-name constants
- `src/incidentioss/spans.mojo` — span-name constants

```bash
scripts/telemetry_generate.sh --write   # regenerate in place
scripts/telemetry_generate.sh           # CI freshness check (regenerate + diff)
REGISTRY_DIR=/path/to/incidentio-oss/telemetry/registry \
  scripts/telemetry_generate.sh         # same, against an external registry
```

Each generated file carries a “generated, do not edit” header naming the
registry schema version. **Never install Weaver in the editing VM** — run
these in the RWX sandbox, where Weaver **0.30.0** is pinned with a sha256
check (`.rwx/telemetry.yml`, same pin as IncidentIOSS; bump version + checksum
together):

```bash
export RWX_ACCESS_TOKEN=...   # see AGENTS.md; never print it
rwx sandbox exec -- bash -c 'export WEAVER=/tmp/weaver-x86_64-unknown-linux-gnu/weaver; scripts/telemetry_generate.sh --write'
rwx run .rwx/telemetry.yml --wait
```

## Checks (`.rwx/telemetry.yml`)

- `registry-check` — `weaver registry check` against the snapshot, with the
  upstream Rego policies (tenancy required on every signal; no
  high-cardinality ids on metrics).
- `generate-freshness` — regenerate and diff against the committed constants.
  A registry rename that isn't regenerated fails here.
- `registry-diff` — `weaver registry diff` vs the committed baseline
  (`telemetry/baseline/incidentioss/`, initially identical to the snapshot)
  plus `scripts/telemetry_diff_gate.py`, which fails on any removal (Weaver
  0.30.0's diff itself exits 0 on breaking renames).
- `live-check` — `scripts/telemetry_livecheck.py` builds
  `telemetry/scenario.mojo`, which emits all 10 registry signals (4 events,
  4 counters, 2 spans) through the real SDK + OTLP/HTTP JSON exporters using
  only the generated constants, captures them with a local receiver, converts
  the payloads to Weaver samples (`scripts/otlp_to_weaver.py`), and runs
  `weaver registry live-check --fail-on violation`. Weaver 0.30.0's
  `--fail-on-coverage-below` needs a v2 registry, so the script computes
  coverage itself: threshold **0.5**, current scenario coverage **1.00**.
  Proven both ways: clean exits 0; `LIVECHECK_TAMPER=1` renames
  `incidentioss.installation.id` in every sample and exits 1.

## Semconv compliance of the sender

Checked against upstream semconv **1.37.0** (the registry's pin; no deliberate
different pin):

- `Telemetry` (the one-call facade) now stamps `service.name` plus
  `telemetry.sdk.name=mojo-otel`, `telemetry.sdk.language=mojo`,
  `telemetry.sdk.version=0.1.0` on every resource. Low-level exporters take a
  caller-supplied `Resource`, so stamping is the caller's job there (the
  Python extension stamps only `service.name` — recorded deviation).
- Error attributes: `error.type` is set by `Span.record_error`; the SDK does
  not invent `error.message`/`error.stacktrace` beyond the status message.
- Messaging attributes (`messaging.system`, `messaging.destination.name`)
  are used by the live-check scenario's queue signals via the registry, not
  stamped by the SDK — the SDK is messaging-agnostic.

## Version bumps and deprecations

The registry version is the trailing component of `schema_url` in the
snapshot's `manifest.yaml` (currently `0.1.0`), owned upstream. To consume a
newer registry: replace `telemetry/registry/incidentioss/` with upstream
`telemetry/registry/` at the new commit, update `SOURCE.md`'s pin, recopy
`telemetry/baseline/incidentioss/` in the same change, regenerate, and note
the bump. Removing/renaming a signal or attribute is breaking: the diff gate
fails until the baseline is recopied, and deprecated names in the registry
(`deprecated: renamed|obsoleted`) propagate into the generated constants on
regeneration — call sites using them break at compile time, not silently.
