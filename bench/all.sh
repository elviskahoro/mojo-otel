#!/usr/bin/env bash
# BENCH-032: the full before / after / real-collector comparison used in bench/README.md.
# "before" builds the binary from git HEAD in a temporary worktree (pass BASE_REF to change).
#   rwx sandbox exec -- bash bench/all.sh        # ~40 min
set -euo pipefail
export PATH="$HOME/.pixi/bin:$PATH"
cd "$(dirname "$0")/.."
ROOT=$PWD
mkdir -p build bench/results && ln -sfn ../src build/mojo_otel
bash scripts/fetch_otelcol.sh; bash scripts/fetch_clickhouse.sh
rm -rf /tmp/bench_base; git worktree prune
git worktree add -f /tmp/bench_base "${BASE_REF:-HEAD}" >/dev/null 2>&1
mkdir -p /tmp/bench_base/build && ln -sfn ../src /tmp/bench_base/build/mojo_otel
pixi run mojo build -I /tmp/bench_base/build -I /tmp/bench_base /tmp/bench_base/cmd/mojo-otelcol/main.mojo -o build/mojo-otelcol-base
pixi run mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o build/mojo-otelcol
pixi run mojo build -I build -I . bench/loadgen_otap.mojo -o build/loadgen_otap
MOJO_OTELCOL_BIN=$ROOT/build/mojo-otelcol-base pixi run python3 bench/run.py --impl ours --records 1000000 --otap-records 60000 --tag before
MOJO_OTELCOL_BIN=$ROOT/build/mojo-otelcol pixi run python3 bench/run.py --impl ours --records 1000000 --otap-records 1000000 --tag after
pixi run python3 bench/run.py --impl real --records 1000000 --otap-records 1000000 --tag real
pixi run python3 bench/table.py
