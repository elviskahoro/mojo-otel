#!/usr/bin/env bash
# Build the CPython extension (mojo_otel_python) and bundle its runtime libraries.
#
#   pixi run -e python314 build-python-ext [OUT_DIR] [LIB_DIR]
#
# OUT_DIR (default build/python_ext)      receives mojo_otel_python.so
# LIB_DIR (default OUT_DIR/libs)          receives the shared libraries the .so
#                                         needs from the pixi env; the .so gets an
#                                         $ORIGIN-relative RUNPATH to LIB_DIR when
#                                         LIB_DIR sits inside OUT_DIR (patchelf, Linux).
#
# MOJO_OTEL_TARGET_CPU selects the CPU baseline (mojo build --target-cpu). The
# default is a portable baseline, NOT the build host's CPU, so the .so does not
# SIGILL on hosts lacking e.g. AVX-512. Set to "native" to opt in to the host CPU.
#   x86_64 default: x86-64-v3   aarch64 default: generic
# Must run inside the python314 pixi environment (CONDA_PREFIX set).
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-build/python_ext}"
libs="${2:-$out/libs}"
: "${CONDA_PREFIX:?run via: pixi run -e python314 build-python-ext}"

if [ -z "${MOJO_OTEL_TARGET_CPU:-}" ]; then
  case "$(uname -m)" in
  x86_64) MOJO_OTEL_TARGET_CPU=x86-64-v3 ;;
  arm64 | aarch64) MOJO_OTEL_TARGET_CPU=generic ;;
  esac
fi
cpu_args=()
if [ -n "${MOJO_OTEL_TARGET_CPU:-}" ] && [ "$MOJO_OTEL_TARGET_CPU" != native ]; then
  cpu_args=(--target-cpu "$MOJO_OTEL_TARGET_CPU")
fi

mkdir -p build "$out" "$libs"
ln -sfn ../src build/mojo_otel
mojo build -I build -I . src/mojo_otel_python.mojo --emit shared-lib \
  "${cpu_args[@]}" \
  -o "$out/mojo_otel_python.so"

so="$out/mojo_otel_python.so"
case "$(uname -s)" in
Linux)
  # Keep only libraries that resolve inside the pixi env (not system libc etc.).
  ldd "$so" | awk '/=>/ {print $3}' | grep -F "$CONDA_PREFIX/" | while read -r lib; do
    cp -L "$lib" "$libs/"
  done || true
  rel="$(python3 -c 'import os,sys;print(os.path.relpath(sys.argv[1],sys.argv[2]))' \
    "$libs" "$out")"
  if [ "$rel" = "." ]; then origin='$ORIGIN'; else origin="\$ORIGIN/$rel"; fi
  patchelf --set-rpath "$origin" "$so"
  ;;
Darwin)
  otool -L "$so" | awk 'NR>1 {print $1}' | grep -F "$CONDA_PREFIX/" | while read -r lib; do
    cp -L "$lib" "$libs/"
    install_name_tool -change "$lib" "@loader_path/$(basename "$lib")" "$so"
  done || true
  ;;
esac

# Import check in a clean interpreter, with no LD_LIBRARY_PATH.
env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH PYTHONPATH="$out" \
  python -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import mojo_otel_python as m; assert m.Telemetry; print("import ok")' "$out"
