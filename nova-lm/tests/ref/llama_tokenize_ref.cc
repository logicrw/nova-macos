// Dev-only ground-truth harness: token IDs from libllama (llama.cpp), vocab_only.
//
//   c++ -O2 -std=c++17 llama_tokenize_ref.cc -I/opt/homebrew/opt/llama.cpp/include -I/opt/homebrew/opt/ggml/include \
//     -L/opt/homebrew/opt/llama.cpp/lib -L/opt/homebrew/opt/ggml/lib \
//     -Wl,-rpath,/opt/homebrew/opt/llama.cpp/lib -Wl,-rpath,/opt/homebrew/opt/ggml/lib -lllama -lggml -o llama_tokenize_ref
//   ./llama_tokenize_ref model.gguf cases.tsv > goldens/tokenizer-<kind>.tsv
#include <llama.h>

#include <cstdio>
#include <fstream>
#include <string>
#include <vector>

static std::string unescape(const std::string &s) {
  std::string out;
  for (size_t i = 0; i < s.size(); ++i) {
    if (s[i] == '\\' && i + 1 < s.size()) {
      char c = s[++i];
      if (c == 't') out += '\t';
      else if (c == 'r') out += '\r';
      else if (c == 'n') out += '\n';
      else if (c == '\\') out += '\\';
      else { out += '\\'; out += c; }
    } else out += s[i];
  }
  return out;
}

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: %s model.gguf cases.tsv\n", argv[0]); return 2; }
  llama_log_set([](ggml_log_level lvl, const char *t, void *) { if (lvl >= GGML_LOG_LEVEL_ERROR) fputs(t, stderr); }, nullptr);
  llama_backend_init();
  llama_model_params mp = llama_model_default_params();
  mp.vocab_only = true;
  llama_model *model = llama_model_load_from_file(argv[1], mp);
  if (!model) { fprintf(stderr, "load failed\n"); return 1; }
  const llama_vocab *vocab = llama_model_get_vocab(model);
  std::ifstream in(argv[2]);
  std::string line;
  while (std::getline(in, line)) {
    std::string text = unescape(line);
    int n = -llama_tokenize(vocab, text.c_str(), (int)text.size(), nullptr, 0, false, false);
    if (n < 0) n = 0;
    std::vector<llama_token> ids(n);
    if (n > 0) {
      int m = llama_tokenize(vocab, text.c_str(), (int)text.size(), ids.data(), n, false, false);
      if (m < 0) { fprintf(stderr, "tokenize failed\n"); return 1; }
      ids.resize(m);
    }
    printf("%s\t", line.c_str());
    for (size_t i = 0; i < ids.size(); ++i) printf("%s%d", i ? "," : "", (int)ids[i]);
    printf("\n");
  }
  llama_model_free(model);
  return 0;
}
