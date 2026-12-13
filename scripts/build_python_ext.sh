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
# Must run inside the python314 pixi environment (CONDA_PREFIX set).
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-build/python_ext}"
libs="${2:-$out/libs}"
: "${CONDA_PREFIX:?run via: pixi run -e python314 build-python-ext}"

mkdir -p build "$out" "$libs"
ln -sfn ../src build/mojo_otel
mojo build -I build -I . src/mojo_otel_python.mojo --emit shared-lib \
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
