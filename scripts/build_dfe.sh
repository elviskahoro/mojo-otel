#!/usr/bin/env bash
# Build the Rust OTel-Arrow dataflow engine (df_engine) from a pinned
# open-telemetry/otel-arrow tag to build/dfe/df_engine. It replaces the Go
# otelcol-contrib otelarrow receiver for OTAP e2e tests (the Go receiver rejects
# METRIC_ATTRS, issue #4). Needs git, a C toolchain and protoc-free cargo build.
set -euo pipefail
tag="${DFE_TAG:-rust/otap-dataflow/v0.70.0}"
dir="build/dfe"
mkdir -p "$dir"
if [ -x "$dir/df_engine" ]; then exit 0; fi
if ! command -v cargo >/dev/null 2>&1; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi
if ! command -v cargo >/dev/null 2>&1; then
  # rustup's host is not reachable from the RWX sandbox; conda-forge is.
  export PATH="$HOME/.pixi/bin:$PATH"
  pixi global install rust cmake protobuf compilers pkg-config openssl
  export PATH="$HOME/.pixi/bin:$PATH"
fi
src="$dir/src"
if [ ! -d "$src/.git" ]; then
  git clone --depth 1 --branch "$tag" https://github.com/open-telemetry/otel-arrow.git "$src"
fi
(cd "$src/rust/otap-dataflow" && cargo build --release --bin df_engine)
cp "$src/rust/otap-dataflow/target/release/df_engine" "$dir/df_engine"
