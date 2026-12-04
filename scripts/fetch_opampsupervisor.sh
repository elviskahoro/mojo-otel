#!/usr/bin/env bash
# Download the contrib opampsupervisor to build/opampsupervisor/opampsupervisor
# (used by tests/test_opamp_compare.mojo). Same release as scripts/fetch_otelcol.sh.
set -euo pipefail
ver="${OTELCOL_VERSION:-v0.166.0}"
dir="build/opampsupervisor"
mkdir -p "$dir"
if [ -x "$dir/opampsupervisor" ]; then exit 0; fi
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
os=$(uname -s | tr A-Z a-z)
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/cmd/opampsupervisor/${ver}/opampsupervisor_${ver#v}_${os}_${arch}"
curl -fsSL --retry 3 -o "$dir/opampsupervisor.part" "$url"
chmod +x "$dir/opampsupervisor.part"
mv "$dir/opampsupervisor.part" "$dir/opampsupervisor"
