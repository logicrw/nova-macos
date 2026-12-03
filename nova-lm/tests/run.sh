#!/bin/bash
# Usage: GGML_PREFIX=/path/to/ggml bash nova-lm/tests/run.sh [backend-dir]
set -euo pipefail
cd "$(dirname "$0")"
: "${GGML_PREFIX:?Set GGML_PREFIX to the ggml install prefix}"
backend=${1:-$GGML_PREFIX/lib}
validation_dir=$(mktemp -d)
trap 'rm -rf "$validation_dir"' EXIT
python3 make_fixture.py "$validation_dir"
flags=()
if [[ $(uname -s) == Darwin ]]; then
  flags=(-DACCELERATE_NEW_LAPACK -framework Accelerate)
  backend=${1:-$GGML_PREFIX/libexec}
else
  flags=(-Wl,--no-as-needed -lggml-cpu -ldl)
fi
"${CXX:-c++}" -O2 -std=c++17 -Werror -I.. -I"$GGML_PREFIX/include" test_context.cc \
  -L"$GGML_PREFIX/lib" -Wl,-rpath,"$GGML_PREFIX/lib" "${flags[@]}" -lggml -lggml-base \
  -o "$validation_dir/test_context"
"$validation_dir/test_context" "$validation_dir/tiny-llama.gguf" "$validation_dir/tokenizer-goldens.tsv" "$backend"
bash "$(dirname "$0")/run_tokenizer.sh"
bash "$(dirname "$0")/run_arch.sh" "${1:-}"
