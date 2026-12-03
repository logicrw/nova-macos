#include "tree_lm.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

using nova_lm::TreeLM;

static int checks = 0;

static void expect(bool cond, const std::string &msg) {
  ++checks;
  if (!cond) {
    fprintf(stderr, "FAIL: %s\n", msg.c_str());
    std::exit(1);
  }
}

static std::vector<std::vector<int>> load_seqs(const std::string &path) {
  std::vector<std::vector<int>> seqs;
  std::ifstream in(path);
  expect(in.good(), "open seqs " + path);
  std::string line;
  while (std::getline(in, line)) {
    if (line.empty()) continue;
    std::vector<int> s;
    std::stringstream ss(line);
    std::string item;
    while (std::getline(ss, item, ',')) s.push_back(std::stoi(item));
    seqs.push_back(std::move(s));
  }
  return seqs;
}

// golden[seq_idx][pos] = (tok, logp)
static std::map<int, std::map<int, std::pair<int, double>>> load_golden(const std::string &path) {
  std::map<int, std::map<int, std::pair<int, double>>> g;
  std::ifstream in(path);
  expect(in.good(), "open golden " + path);
  std::string line;
  while (std::getline(in, line)) {
    if (line.empty()) continue;
    int seq, pos, tok;
    double lp;
    expect(sscanf(line.c_str(), "%d\t%d\t%d\t%lf", &seq, &pos, &tok, &lp) == 4, "parse golden line");
    g[seq][pos] = {tok, lp};
  }
  return g;
}

static void check_dense(const std::string &name, const std::string &gguf, const std::string &golden_path,
                        const std::vector<std::vector<int>> &seqs, const std::string &backend_dir) {
  TreeLM lm;
  expect(lm.load(gguf, 2, 256, backend_dir), name + ": load failed");
  expect(!lm.is_hybrid(), name + ": expected !is_hybrid()");
  auto golden = load_golden(golden_path);
  double max_err = 0.0;

  for (int si = 0; si < (int)seqs.size(); ++si) {
    const auto &s = seqs[si];
    if (s.size() < 2) continue;
    lm.truncate(0);
    int p = -1;
    std::vector<int> nodes;
    for (int t : s) {
      p = lm.add(p, t);
      expect(p >= 0, name + ": add failed");
      nodes.push_back(p);
    }
    lm.flush();
    for (int pos = 1; pos < (int)s.size(); ++pos) {
      float got = lm.logp(nodes[pos - 1], s[pos]);
      auto [gtok, want] = golden[si][pos];
      expect(gtok == s[pos], name + ": golden tok mismatch");
      double err = std::fabs((double)got - want);
      if (err > max_err) max_err = err;
      char buf[256];
      snprintf(buf, sizeof buf, "%s seq=%d pos=%d got=%.6f want=%.6f err=%.6g", name.c_str(), si, pos, got, want, err);
      expect(err < 1e-3, buf);
    }
  }

  // Branching prefix-tree check: two candidates sharing a common prefix in ONE flush.
  {
    const auto &s = seqs[3];  // length 12
    lm.truncate(0);
    int root = -1;
    for (int i = 0; i < 4; ++i) root = lm.add(root, s[i]);
    // Branch A: rest of s; Branch B: altered tail
    int pa = root;
    std::vector<int> na{root};
    for (size_t i = 4; i < s.size(); ++i) { pa = lm.add(pa, s[i]); na.push_back(pa); }
    int pb = root;
    std::vector<int> alt = {s[4], (s[5] + 7) % lm.vocab_size(), (s[6] + 13) % lm.vocab_size()};
    for (int t : alt) pb = lm.add(pb, t);
    lm.flush();
    for (size_t i = 4; i < s.size(); ++i) {
      float got = lm.logp(na[i - 4], s[i]);
      double want = golden[3][(int)i].second;
      expect(std::fabs((double)got - want) < 1e-3, name + ": branching prefix mismatch");
    }
  }
  printf("  %-18s ok (max_err=%.2e)\n", name.c_str(), max_err);
}

static void check_hybrid(const std::string &name, const std::string &gguf, const std::string &golden_path,
                         const std::vector<std::vector<int>> &seqs, const std::string &backend_dir) {
  TreeLM lm;
  expect(lm.load(gguf, 2, 256, backend_dir), name + ": load failed");
  expect(lm.is_hybrid(), name + ": expected is_hybrid()");
  expect(lm.add(-1, 0) == -1, name + ": add() must fail on hybrid");
  auto golden = load_golden(golden_path);
  double max_err = 0.0;

  // Test every sequence by splitting at k = min(4, len-1) into context + candidate,
  // plus a single-token context (k=1) to verify the whole sequence sum.
  for (int si = 0; si < (int)seqs.size(); ++si) {
    const auto &s = seqs[si];
    if (s.size() < 2) continue;
    for (size_t split : {size_t(1), std::min(s.size() - 1, size_t(5))}) {
      std::vector<int> ctx(s.begin(), s.begin() + split);
      std::vector<int> cand(s.begin() + split, s.end());
      expect(lm.set_hybrid_context(ctx), name + ": set_hybrid_context failed");
      std::vector<float> scores;
      expect(lm.score_hybrid_candidates({cand}, &scores), name + ": score_hybrid_candidates failed");
      double want = 0.0;
      for (size_t pos = split; pos < s.size(); ++pos) want += golden[si][(int)pos].second;
      double err = std::fabs((double)scores[0] - want);
      if (err > max_err) max_err = err;
      char buf[256];
      snprintf(buf, sizeof buf, "%s seq=%d split=%zu got=%.6f want=%.6f err=%.6g",
               name.c_str(), si, split, scores[0], want, err);
      expect(err < 2e-3, buf);
    }
  }

  // LCP multi-candidate batching + idempotent context reuse + context switching.
  {
    const auto &s5 = seqs[5];  // length 40
    const auto &s6 = seqs[6];  // length 33
    std::vector<int> ctx(s5.begin(), s5.begin() + 6);
    std::vector<int> cand_a(s5.begin() + 6, s5.begin() + 20);
    std::vector<int> cand_b = cand_a;
    cand_b[5] = (cand_b[5] + 11) % lm.vocab_size();
    std::vector<int> cand_c(cand_a.begin(), cand_a.begin() + 5);  // shorter than LCP + 1

    expect(lm.set_hybrid_context(ctx), name + ": ctx1");
    expect(lm.set_hybrid_context(ctx), name + ": ctx1 idempotent");
    std::vector<float> batch_scores, single_a, single_b, single_c;
    expect(lm.score_hybrid_candidates({cand_a, cand_b, cand_c}, &batch_scores), name + ": batch");
    expect(lm.score_hybrid_candidates({cand_a}, &single_a), name + ": single_a");
    expect(lm.score_hybrid_candidates({cand_b}, &single_b), name + ": single_b");
    expect(lm.score_hybrid_candidates({cand_c}, &single_c), name + ": single_c");
    expect(std::fabs(batch_scores[0] - single_a[0]) < 1e-4, name + ": LCP batch[0] != single");
    expect(std::fabs(batch_scores[1] - single_b[0]) < 1e-4, name + ": LCP batch[1] != single");
    expect(std::fabs(batch_scores[2] - single_c[0]) < 1e-4, name + ": LCP batch[2] != single");

    // Switch to another context and switch back -> identical scores.
    std::vector<int> ctx2(s6.begin(), s6.begin() + 4);
    std::vector<float> tmp, again;
    expect(lm.set_hybrid_context(ctx2), name + ": ctx2");
    expect(lm.score_hybrid_candidates({std::vector<int>(s6.begin() + 4, s6.begin() + 12)}, &tmp), name + ": ctx2 score");
    expect(lm.set_hybrid_context(ctx), name + ": restore ctx1");
    expect(lm.score_hybrid_candidates({cand_a, cand_b, cand_c}, &again), name + ": restore ctx1 score");
    for (int i = 0; i < 3; ++i)
      expect(std::fabs(again[i] - batch_scores[i]) < 1e-5, name + ": ctx switch roundtrip mismatch");
  }
  printf("  %-18s ok (max_err=%.2e)\n", name.c_str(), max_err);
}

int main(int argc, char **argv) {
  if (argc < 4) {
    fprintf(stderr, "usage: %s fixtures_dir goldens_dir backend_dir\n", argv[0]);
    return 2;
  }
  const std::string fdir = argv[1], gdir = argv[2], bdir = argv[3];
  auto seqs = load_seqs(fdir + "/arch-seqs.tsv");
  for (const char *m : {"tiny-gpt2", "tiny-llama2", "tiny-qwen2", "tiny-qwen3"}) {
    check_dense(m, fdir + "/" + m + ".gguf", gdir + "/arch-" + m + ".tsv", seqs, bdir);
  }
  for (const char *m : {"tiny-qwen35", "tiny-qwen35-fused"}) {
    check_hybrid(m, fdir + "/" + m + ".gguf", gdir + "/arch-" + m + ".tsv", seqs, bdir);
  }
  printf("PASS: %d arch checks (gpt2, llama, qwen2, qwen3, qwen35, qwen35-fused)\n", checks);
  return 0;
}
