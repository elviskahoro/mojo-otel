#!/usr/bin/env bash
# Download the single-binary ClickHouse server to build/clickhouse/clickhouse
# (gitignored, ~200 MB). Used by tests/test_e2e_clickhouse.mojo.
# CLICKHOUSE_URL overrides the download URL (default: the master build).
set -euo pipefail
dir="build/clickhouse"
mkdir -p "$dir"
if [ -x "$dir/clickhouse" ]; then exit 0; fi
case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=aarch64 ;;
esac
os=$(uname -s | tr A-Z a-z)
case "$os" in darwin) path="macos"; [ "$arch" = aarch64 ] && path="macos-aarch64" ;; *) path="$arch"; [ "$arch" = aarch64 ] && path="aarch64" ;; esac
url="${CLICKHOUSE_URL:-https://builds.clickhouse.com/master/${path}/clickhouse}"
curl -fsSL --retry 3 -o "$dir/clickhouse.tmp" "$url"
chmod +x "$dir/clickhouse.tmp"
mv "$dir/clickhouse.tmp" "$dir/clickhouse"
