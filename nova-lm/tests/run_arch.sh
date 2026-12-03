#!/bin/bash
# Usage: GGML_PREFIX=/path/to/ggml bash nova-lm/tests/run_arch.sh [backend-dir]
#
# Regenerating goldens (dev-only, requires Homebrew llama.cpp):
#   d=$(mktemp -d)
#   python3 make_arch_fixtures.py "$d"
#   c++ -O2 -std=c++17 ref/llama_logprob_ref.cc -I/opt/homebrew/opt/llama.cpp/include -I/opt/homebrew/opt/ggml/include \
#     -L/opt/homebrew/opt/llama.cpp/lib -L/opt/homebrew/opt/ggml/lib \
#     -Wl,-rpath,/opt/homebrew/opt/llama.cpp/lib -Wl,-rpath,/opt/homebrew/opt/ggml/lib -lllama -lggml -o "$d/ref"
#   for m in tiny-gpt2 tiny-llama2 tiny-qwen2 tiny-qwen3 tiny-qwen35 tiny-qwen35-fused; do
#     "$d/ref" "$d/$m.gguf" "$d/arch-seqs.tsv" > "goldens/arch-$m.tsv"
#   done
set -euo pipefail
cd "$(dirname "$0")"
: "${GGML_PREFIX:?Set GGML_PREFIX to the ggml install prefix}"
backend=${1:-$GGML_PREFIX/lib}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 make_arch_fixtures.py "$tmp"
flags=()
if [[ $(uname -s) == Darwin ]]; then
  flags=(-DACCELERATE_NEW_LAPACK -framework Accelerate)
  backend=${1:-$GGML_PREFIX/libexec}
else
  flags=(-Wl,--no-as-needed -lggml-cpu -ldl)
fi
"${CXX:-c++}" -O2 -std=c++17 -Werror -I.. -I"$GGML_PREFIX/include" test_arch.cc \
  -L"$GGML_PREFIX/lib" -Wl,-rpath,"$GGML_PREFIX/lib" "${flags[@]}" -lggml -lggml-base \
  -o "$tmp/test_arch"
"$tmp/test_arch" "$tmp" goldens "$backend"
