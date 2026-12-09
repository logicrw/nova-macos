#!/bin/bash
# Build C++ Stage-1 distillation utilities (mine_librime_cands & score_teacher_gguf).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
NOVA_LM="$(cd "$HERE/../.." && pwd)"
NOVA_MACOS="$(cd "$NOVA_LM/.." && pwd)"
BIN="$HERE/bin"
mkdir -p "$BIN"

GGML_PREFIX="${GGML_PREFIX:-/opt/homebrew/opt/ggml}"
RIME_LIB="$NOVA_MACOS/build-release/Build/Products/Release/Squirrel.app/Contents/Frameworks"
if [ ! -f "$RIME_LIB/librime.1.dylib" ]; then
  RIME_LIB="$NOVA_MACOS/lib"
fi

echo "Building mine_librime_cands..."
"${CXX:-c++}" -O2 -std=c++17 \
  -I"$NOVA_MACOS" \
  "$HERE/mine_librime_cands.cc" \
  "$RIME_LIB/librime.1.dylib" -Wl,-rpath,"$RIME_LIB" \
  -o "$BIN/mine_librime_cands"

echo "Building score_teacher_gguf..."
"${CXX:-c++}" -O2 -std=c++17 \
  -DACCELERATE_NEW_LAPACK -framework Accelerate \
  -I"$NOVA_LM" -I"$GGML_PREFIX/include" \
  "$HERE/score_teacher_gguf.cc" \
  -L"$GGML_PREFIX/lib" -Wl,-rpath,"$GGML_PREFIX/lib" \
  -lggml -lggml-base \
  -o "$BIN/score_teacher_gguf"

echo "Built: $BIN/mine_librime_cands and $BIN/score_teacher_gguf"
