// Dev-only ground-truth harness: per-position log-probs from libllama (llama.cpp), CPU only.
//
//   c++ -O2 -std=c++17 llama_logprob_ref.cc -I/opt/homebrew/opt/llama.cpp/include -I/opt/homebrew/opt/ggml/include \
//     -L/opt/homebrew/opt/llama.cpp/lib -Wl,-rpath,/opt/homebrew/opt/llama.cpp/lib -lllama -o llama_logprob_ref
//   ./llama_logprob_ref model.gguf seqs.tsv > goldens/arch-<model>.tsv
//
// seqs.tsv: one sequence per line, comma separated token ids. Output lines:
//   seq_idx<TAB>pos<TAB>token<TAB>logp      (pos >= 1; logp = log softmax(logits[pos-1])[token[pos]])
// Every sequence is decoded in one batch from an empty context with logits for every position.
#include <llama.h>

#include <cmath>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: %s model.gguf seqs.tsv\n", argv[0]); return 2; }
  llama_log_set([](ggml_log_level lvl, const char *t, void *) { if (lvl >= GGML_LOG_LEVEL_ERROR) fputs(t, stderr); }, nullptr);
  llama_backend_init();
  ggml_backend_dev_t cpu_devs[2] = {ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU), nullptr};
  llama_model_params mp = llama_model_default_params();
  mp.devices = cpu_devs;
  mp.n_gpu_layers = 0;
  llama_model *model = llama_model_load_from_file(argv[1], mp);
  if (!model) { fprintf(stderr, "load failed\n"); return 1; }
  const int V = llama_vocab_n_tokens(llama_model_get_vocab(model));
  llama_context_params cp = llama_context_default_params();
  cp.n_ctx = 512;
  cp.n_batch = 512;
  cp.n_ubatch = 512;
  cp.n_seq_max = 1;
  cp.offload_kqv = false;
  cp.op_offload = false;
  llama_context *ctx = llama_init_from_model(model, cp);
  if (!ctx) { fprintf(stderr, "context failed\n"); return 1; }
  std::ifstream in(argv[2]);
  std::string line;
  int seq = 0;
  while (std::getline(in, line)) {
    if (line.empty()) continue;
    std::vector<llama_token> toks;
    std::stringstream ss(line);
    std::string item;
    while (std::getline(ss, item, ',')) toks.push_back(std::stoi(item));
    const int n = (int)toks.size();
    llama_memory_clear(llama_get_memory(ctx), true);
    llama_batch b = llama_batch_init(n, 0, 1);
    b.n_tokens = n;
    for (int i = 0; i < n; i++) {
      b.token[i] = toks[i]; b.pos[i] = i; b.n_seq_id[i] = 1; b.seq_id[i][0] = 0; b.logits[i] = true;
    }
    if (llama_decode(ctx, b)) { fprintf(stderr, "decode failed for sequence %d\n", seq); return 1; }
    for (int pos = 1; pos < n; pos++) {
      const float *lg = llama_get_logits_ith(ctx, pos - 1);
      double mx = lg[0];
      for (int k = 1; k < V; k++) mx = std::max(mx, (double)lg[k]);
      double sum = 0;
      for (int k = 0; k < V; k++) sum += std::exp((double)lg[k] - mx);
      printf("%d\t%d\t%d\t%.8g\n", seq, pos, toks[pos], (double)lg[toks[pos]] - mx - std::log(sum));
    }
    llama_batch_free(b);
    seq++;
  }
  llama_free(ctx);
  llama_model_free(model);
  return 0;
}
