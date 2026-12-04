#!/usr/bin/env bash
# BENCH-030: re-runnable benchmark. Run inside the RWX sandbox from the repo root:
#   rwx sandbox exec -- bash bench/run.sh [--records N] [--impl ours|real|ours,real] [--scenarios ...] [--tag NAME]
# Builds build/mojo-otelcol and build/loadgen_otap, fetches the real Collector and
# ClickHouse, then runs bench/run.py (results in bench/results/<tag>.json).
set -euo pipefail
export PATH="$HOME/.pixi/bin:$PATH"
cd "$(dirname "$0")/.."
mkdir -p build && ln -sfn ../src build/mojo_otel
[ -x build/mojo-otelcol ] && [ -z "${REBUILD:-}" ] || pixi run mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o build/mojo-otelcol
[ -x build/loadgen_otap ] && [ -z "${REBUILD:-}" ] || pixi run mojo build -I build -I . bench/loadgen_otap.mojo -o build/loadgen_otap
bash scripts/fetch_otelcol.sh
bash scripts/fetch_clickhouse.sh
pixi run python3 bench/run.py "$@"
