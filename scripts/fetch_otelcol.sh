#!/usr/bin/env bash
# Download the contrib OpenTelemetry Collector (has the otelarrow receiver) to
# build/otelcol/otelcol-contrib. Used by tests/test_e2e_collector.mojo.
# SEC-090: the tarball is verified against a pinned SHA-256 (fails closed). To
# bump OTELCOL_VERSION, update the hashes below from the release asset digests:
#   gh api repos/open-telemetry/opentelemetry-collector-releases/releases/tags/vX.Y.Z \
#     --jq '.assets[]|"\(.digest) \(.name)"' | grep contrib_
set -euo pipefail
ver="${OTELCOL_VERSION:-v0.166.0}"
dir="build/otelcol"
mkdir -p "$dir"
if [ -x "$dir/otelcol-contrib" ]; then exit 0; fi
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; esac
os=$(uname -s | tr A-Z a-z)
case "$ver/${os}_${arch}" in
  v0.166.0/linux_amd64) sha=928cb39c115d428c53211818b7e33cd8b26810b8896dc74e0bd13b8d1457c391 ;;
  v0.166.0/linux_arm64) sha=595e0f99e24d6e161f6fb4a0deea28ac18c4b93c5a4ee482fd3c0f85cbf15582 ;;
  v0.166.0/darwin_amd64) sha=7cfc362e71824d6103b8a2486b04223e50268083f6519568eb399bfc2c4358cd ;;
  v0.166.0/darwin_arm64) sha=b7d9e47c0a09572eebc314ddebcea8773608bd3910d06164c57eb46bbc09adad ;;
  *) sha="${OTELCOL_SHA256:-}" ;;
esac
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/${ver}/otelcol-contrib_${ver#v}_${os}_${arch}.tar.gz"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 -o "$tmp/o.tgz" "$url"
bash "$(dirname "$0")/verify_sha256.sh" "$tmp/o.tgz" "$sha"
tar xzf "$tmp/o.tgz" -C "$dir" otelcol-contrib
