#!/bin/bash
# Usage: GGML_PREFIX=/path/to/ggml bash nova-lm/tests/run_tokenizer.sh
#
# Regenerating goldens (dev-only, requires Homebrew llama.cpp):
#   d=$(mktemp -d)
#   python3 make_tokenizer_fixture.py "$d"
#   c++ -O2 -std=c++17 ref/llama_tokenize_ref.cc -I/opt/homebrew/opt/llama.cpp/include -I/opt/homebrew/opt/ggml/include \
#     -L/opt/homebrew/opt/llama.cpp/lib -L/opt/homebrew/opt/ggml/lib \
#     -Wl,-rpath,/opt/homebrew/opt/llama.cpp/lib -Wl,-rpath,/opt/homebrew/opt/ggml/lib -lllama -lggml -o "$d/ref"
#   "$d/ref" "$d/tiny-bytebpe.gguf" "$d/tokenizer-cases.tsv" > goldens/tokenizer-bytebpe.tsv
#   "$d/ref" "$d/tiny-spm.gguf" "$d/tokenizer-cases.tsv" > goldens/tokenizer-spm.tsv
set -euo pipefail
cd "$(dirname "$0")"
: "${GGML_PREFIX:?Set GGML_PREFIX to the ggml install prefix}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 make_tokenizer_fixture.py "$tmp"
"${CXX:-c++}" -O2 -std=c++17 -Werror -I.. -I"$GGML_PREFIX/include" test_tokenizer.cc \
  -L"$GGML_PREFIX/lib" -Wl,-rpath,"$GGML_PREFIX/lib" -lggml -lggml-base \
  -o "$tmp/test_tokenizer"
"$tmp/test_tokenizer" \
  "$tmp/tiny-bytebpe.gguf" goldens/tokenizer-bytebpe.tsv \
  "$tmp/tiny-spm.gguf" goldens/tokenizer-spm.tsv
