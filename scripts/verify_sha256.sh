#!/usr/bin/env bash
# usage: verify_sha256.sh <file> <expected-sha256>
# SEC-090: fail closed. Used by the fetch_*.sh scripts, whose pinned hashes come
# from the GitHub release asset digests (see docs/security.md "Updating pins").
set -euo pipefail
file="$1"; want="$2"
if [ -z "$want" ]; then echo "verify_sha256: no pinned hash for $file" >&2; exit 1; fi
if command -v sha256sum >/dev/null 2>&1; then got=$(sha256sum "$file" | cut -d' ' -f1)
else got=$(shasum -a 256 "$file" | cut -d' ' -f1); fi
if [ "$got" != "$want" ]; then
  echo "verify_sha256: MISMATCH for $file: got $got, want $want" >&2
  exit 1
fi
