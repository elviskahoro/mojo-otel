# Vendored registry snapshot (consumption, not a fork)

This directory is a pinned, byte-for-byte copy of the IncidentIOSS Weaver
registry, consumed — not forked — by mojo-otel:

- Source: https://github.com/SanhedrinTech/incidentio-oss (`telemetry/registry/`)
- Pinned commit: `b001384a9afe283db03b6bb1fd1198559e5dfd1b`
- Registry version: `0.1.0` (trailing component of `schema_url` in `manifest.yaml`)
- Upstream semconv pin: `1.37.0` (via the `schema_url` dependency in `manifest.yaml`)

IncidentIOSS owns the incident semantics here; mojo-otel only generates Mojo
constants from this registry and live-checks its sender against it. To consume
a newer registry, replace this snapshot with the upstream
`telemetry/registry/` contents at the new commit, bump the pin above, and
regenerate (`scripts/telemetry_generate.sh --write`). Never edit the YAML
files in this directory directly — edits belong upstream in incidentio-oss.
