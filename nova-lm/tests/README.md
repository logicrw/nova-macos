# Llama and mixed text regression tests

Requires Python 3, a C++17 compiler and ggml 1.1.1 (including its CPU backend).
From the repository root:

```sh
GGML_PREFIX=/path/to/ggml bash nova-lm/tests/run.sh
```

On Homebrew macOS, use `GGML_PREFIX="$(brew --prefix ggml)" CXX=clang++`.
An optional first argument selects the backend directory.

`make_fixture.py` uses only the Python standard library. It writes a small,
deterministic F32 GGUF with two Llama layers, four query heads, two KV heads,
RoPE, tied output embeddings and no auxiliary heads. It also writes eight
independently computed Python BPE/token-span cases. Generated files and the
compiled binary live in a temporary directory and are removed on exit.

The C++ test exercises normalization, commit separators, clipping identifiers at
character and token budgets, BOS selection, non-monotone BPE, Unicode offsets,
branched versus independent sequential scores, KV reuse/reset, capacity failure
and absent heads. Assertions remain active in optimized builds.

For an external tiny Supernova GGUF using its full vocabulary, compile
`test_context.cc` with the same flags and supply its model, independent Python
token/span TSV, and backend directory. The fixture must have no auxiliary heads;
the test explicitly checks that they are disabled.

This test is an inference/integration check, not a language-quality evaluation.
Llama support expects full-head NeoX RoPE, no attention/FFN biases, and the
Supernova ASCII identifier BPE vocabulary/merges. Arbitrary third-party Llama
variants and byte-level GPT-2 BPE tokenizers are outside this contract. Existing
Nova v1 GGUF files keep their legacy character-tokenizer path.
