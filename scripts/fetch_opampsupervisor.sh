#!/usr/bin/env bash
# Download the contrib opampsupervisor to build/opampsupervisor/opampsupervisor
# (used by tests/test_opamp_compare.mojo). Same release as scripts/fetch_otelcol.sh.
# SEC-090: verified against a pinned SHA-256 (fails closed); update the pins from
#   gh api repos/open-telemetry/opentelemetry-collector-releases/releases/tags/cmd/opampsupervisor/vX.Y.Z \
#     --jq '.assets[]|"\(.digest) \(.name)"'
set -euo pipefail
ver="${OTELCOL_VERSION:-v0.166.0}"
dir="build/opampsupervisor"
mkdir -p "$dir"
if [ -x "$dir/opampsupervisor" ]; then exit 0; fi
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
os=$(uname -s | tr A-Z a-z)
case "$ver/${os}_${arch}" in
  v0.166.0/linux_amd64) sha=d8a6dab6d7333471d1ae7298597a5233ba1ebb23c6beb400007a8d08a13663de ;;
  v0.166.0/linux_arm64) sha=fe629a86498a90a2bfe395930bfedd342d018b01b22b4ae07fcf49e7961dfc6e ;;
  v0.166.0/darwin_amd64) sha=c8de1e4d10dc70615468469d6fd42c9086249649c60cac660729bca53c673f5d ;;
  v0.166.0/darwin_arm64) sha=f9a87f585a43ca2554802a0e90c84286ef6f37a36ef7387dc658e12ee508aab7 ;;
  *) sha="${OTELCOL_SUPERVISOR_SHA256:-}" ;;
esac
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/cmd/opampsupervisor/${ver}/opampsupervisor_${ver#v}_${os}_${arch}"
curl -fsSL --retry 3 -o "$dir/opampsupervisor.part" "$url"
bash "$(dirname "$0")/verify_sha256.sh" "$dir/opampsupervisor.part" "$sha" || { rm -f "$dir/opampsupervisor.part"; exit 1; }
chmod +x "$dir/opampsupervisor.part"
mv "$dir/opampsupervisor.part" "$dir/opampsupervisor"
