#!/usr/bin/env bash
# Download the contrib OpenTelemetry Collector (has the otelarrow receiver) to
# build/otelcol/otelcol-contrib. Used by tests/test_e2e_collector.mojo.
set -euo pipefail
ver="${OTELCOL_VERSION:-v0.166.0}"
dir="build/otelcol"
mkdir -p "$dir"
if [ -x "$dir/otelcol-contrib" ]; then exit 0; fi
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
os=$(uname -s | tr A-Z a-z)
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/${ver}/otelcol-contrib_${ver#v}_${os}_${arch}.tar.gz"
curl -fsSL --retry 3 "$url" | tar xz -C "$dir" otelcol-contrib
