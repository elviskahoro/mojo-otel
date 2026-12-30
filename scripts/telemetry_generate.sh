#!/usr/bin/env bash
# Regenerate Mojo constants from a Weaver registry and fail if the committed
# copies differ. The registry is consumed, not forked: by default it is the
# pinned IncidentIOSS snapshot in telemetry/registry/incidentioss/ (see its
# SOURCE.md); pass REGISTRY_DIR=/path/to/telemetry/registry to generate from
# an external checkout instead (same output must result for the same version).
#
# Usage:
#   scripts/telemetry_generate.sh            # freshness check (CI)
#   scripts/telemetry_generate.sh --write    # regenerate in place
# Weaver is pinned at 0.30.0 in .rwx/telemetry.yml; locally WEAVER=/path/to/weaver.
set -euo pipefail
cd "$(dirname "$0")/.."
WEAVER="${WEAVER:-weaver}"
REGISTRY_DIR="${REGISTRY_DIR:-telemetry/registry/incidentioss}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
"$WEAVER" registry generate -r "$REGISTRY_DIR" -t telemetry/templates mojo "$tmp/mojo" >/dev/null

if [[ "${1:-}" == "--write" ]]; then
  cp "$tmp/mojo/attributes.mojo" src/incidentioss/attributes.mojo
  cp "$tmp/mojo/signals.mojo" src/incidentioss/signals.mojo
  cp "$tmp/mojo/events.mojo" src/incidentioss/events.mojo
  cp "$tmp/mojo/spans.mojo" src/incidentioss/spans.mojo
  echo "generated Mojo constants in src/incidentioss/ from $REGISTRY_DIR"
  exit 0
fi

fail=0
check() { # generated committed
  if ! diff -u "$2" "$1" >/dev/null; then
    echo "STALE: $2 differs from registry output (run scripts/telemetry_generate.sh --write)" >&2
    fail=1
  fi
}
check "$tmp/mojo/attributes.mojo" src/incidentioss/attributes.mojo
check "$tmp/mojo/signals.mojo" src/incidentioss/signals.mojo
check "$tmp/mojo/events.mojo" src/incidentioss/events.mojo
check "$tmp/mojo/spans.mojo" src/incidentioss/spans.mojo
[[ $fail -eq 0 ]] && echo "telemetry generated files are fresh"
exit $fail
