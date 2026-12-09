#!/usr/bin/env bash
# Download the single-binary ClickHouse server to build/clickhouse/clickhouse
# (gitignored, ~500 MB). Used by tests/test_e2e_clickhouse.mojo.
# SEC-090: a pinned stable release, verified against a pinned SHA-256 (fails
# closed). Previously this fetched the unauthenticated `master` build. To bump,
# update CH_VER and the hashes from the release asset digests:
#   gh api repos/ClickHouse/ClickHouse/releases/tags/v<ver>-stable \
#     --jq '.assets[]|"\(.digest) \(.name)"' | grep -E 'common-static-.*tgz$|clickhouse-macos'
# CLICKHOUSE_URL + CLICKHOUSE_SHA256 override (a raw binary; hash is mandatory).
set -euo pipefail
CH_VER="${CH_VER:-26.9.51.8}"
dir="build/clickhouse"
mkdir -p "$dir"
if [ -x "$dir/clickhouse" ]; then exit 0; fi
case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
esac
os=$(uname -s | tr A-Z a-z)
base="https://github.com/ClickHouse/ClickHouse/releases/download/v${CH_VER}-stable"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
verify="$(dirname "$0")/verify_sha256.sh"
if [ -n "${CLICKHOUSE_URL:-}" ]; then
  curl -fsSL --retry 3 -o "$tmp/clickhouse" "$CLICKHOUSE_URL"
  bash "$verify" "$tmp/clickhouse" "${CLICKHOUSE_SHA256:-}"
elif [ "$os" = darwin ]; then
  name=clickhouse-macos; sha=6ffd38d08ba6be2a3eee6eb225a1fd4011b14226a1fb72bbb7b54a493fec6e6b
  if [ "$arch" = arm64 ]; then name=clickhouse-macos-aarch64; sha=aa80b963612735696e9a9c68bd1ba38a703eb1359ba38cdbea8b976987c0822d; fi
  [ "$CH_VER" = 26.9.51.8 ] || sha="${CLICKHOUSE_SHA256:-}"
  curl -fsSL --retry 3 -o "$tmp/clickhouse" "$base/$name"
  bash "$verify" "$tmp/clickhouse" "$sha"
else
  tgz="clickhouse-common-static-${CH_VER}-${arch}.tgz"
  case "$arch" in
    amd64) sha=4d036d0e19f19c74d2c92770f360c9b5a5ccd4dfefcea30ec4b6843a40d1ad17 ;;
    arm64) sha=51d6e0d69364fa883fe6ef4e4bdd077df5714b3415898d463ac64f10f5f48aa5 ;;
  esac
  [ "$CH_VER" = 26.9.51.8 ] || sha="${CLICKHOUSE_SHA256:-}"
  curl -fsSL --retry 3 -o "$tmp/ch.tgz" "$base/$tgz"
  bash "$verify" "$tmp/ch.tgz" "$sha"
  tar xzf "$tmp/ch.tgz" -C "$tmp" "clickhouse-common-static-${CH_VER}/usr/bin/clickhouse"
  mv "$tmp/clickhouse-common-static-${CH_VER}/usr/bin/clickhouse" "$tmp/clickhouse"
fi
chmod +x "$tmp/clickhouse"
mv "$tmp/clickhouse" "$dir/clickhouse"
