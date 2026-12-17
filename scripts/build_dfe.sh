#!/usr/bin/env bash
# Build the Rust OTel-Arrow dataflow engine (df_engine) from a pinned
# open-telemetry/otel-arrow tag to build/dfe/df_engine. It replaces the Go
# otelcol-contrib otelarrow receiver for OTAP e2e tests (the Go receiver rejects
# METRIC_ATTRS, issue #4). Needs git, a C toolchain and protoc-free cargo build.
set -euo pipefail
# Fork branch = v0.70.0 + fixes for otel-arrow#5158 / #5159, dictionary-encoded
# Spans.parent_span_id, and null-aware exemplar parent-id decoding (dict int_value).
# Once they are released
# upstream, use DFE_REPO=https://github.com/open-telemetry/otel-arrow.git and
# DFE_TAG=rust/otap-dataflow/vX.Y.Z.
tag="${DFE_TAG:-metrics-attrs-fixes}"
dir="build/dfe"
repo="${DFE_REPO:-https://github.com/elviskahoro/otel-arrow.git}"
mkdir -p "$dir"
# Rebuild when the pinned branch/tag moved since the cached binary was built.
want="$(git ls-remote "$repo" "$tag" 2>/dev/null | head -1 | cut -f1)"
if [ -x "$dir/df_engine" ] && { [ -z "$want" ] || [ "$(cat "$dir/.sha" 2>/dev/null)" = "$want" ]; }; then exit 0; fi
rm -f "$dir/df_engine"  # keep src/ (and its cargo target/) so rebuilds are incremental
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
if [ -d "$src/.git" ]; then
  git -C "$src" fetch --depth 1 "$repo" "$tag"
  git -C "$src" checkout -q --force FETCH_HEAD
else
  git clone --depth 1 --branch "$tag" "$repo" "$src"
fi
(cd "$src/rust/otap-dataflow" && cargo build --release --bin df_engine)
cp "$src/rust/otap-dataflow/target/release/df_engine" "$dir/df_engine"
if [ -n "$want" ]; then echo "$want" > "$dir/.sha"; fi
