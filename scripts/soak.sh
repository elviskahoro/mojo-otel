#!/usr/bin/env bash
# SOAK-001: opt-in 10-minute soak (not part of `pixi run test` or CI).
#   rwx sandbox exec -- bash scripts/soak.sh          # SOAK_SECS=600 by default
set -euo pipefail
export PATH="$HOME/.pixi/bin:$PATH"
cd "$(dirname "$0")/.."
mkdir -p build && ln -sfn ../src build/mojo_otel
[ -x build/mojo-otelcol ] || pixi run mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o build/mojo-otelcol
[ -x build/loadgen_otap ] || pixi run mojo build -I build -I . bench/loadgen_otap.mojo -o build/loadgen_otap
export SOAK=1 MOJO_OTELCOL_BIN="$PWD/build/mojo-otelcol"
exec pixi run mojo run -I build -I . tests/soak_collector.mojo
