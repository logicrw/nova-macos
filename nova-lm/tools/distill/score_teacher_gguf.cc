// Calibrated GGUF Teacher Soft-Label Scorer & Candidate Pool Builder for Stage-1 Distillation.
//
// Expands each mined row (`mine_librime_cands` JSONL) with:
//   gold U rime_cands (real librime 500k dict hard negatives) U student code-constrained beam (w=20)
// Computes exact student baseline scores `sM` (with reading penalty + optional clause-end eos_lp),
// optionally filters easy rows by `margin`, and scores the retained candidate pool with a local
// Qwen3 GGUF teacher using the exact production Stage-2 recipe:
//   [BOS, '\n'] + up to 180-char context + sum_tok log P_T(tok) + 0.55 * eos_lp_T
//
// Usage:
//   score_teacher_gguf <shared_dir> <teacher.gguf> <backend_dir> <mined.jsonl> <out.jsonl>
//                      [--max-cands 20] [--beam 20] [--max-margin 3.5] [--easy-keep 0.10]
//                      [--ctx-chars 180] [--eos-w 0.55] [--student-eos-w 0.25] [--seed 42]
#include "mixed_tokenizer.h"
#include "nova_context_helpers.h"
#include "tree_lm.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <random>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using std::string;
using std::u32string;
using std::vector;

static constexpr float kUnseen = -20.f;

static u32string decode_u8(const string &s) {
  u32string out;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    int n = c < 0x80 ? 1 : c < 0xe0 ? 2 : c < 0xf0 ? 3 : 4;
    char32_t cp = n == 1 ? c : c & (0x7f >> n);
    for (int k = 1; k < n && i + k < s.size(); k++) cp = (cp << 6) | (s[i + k] & 0x3f);
    out.push_back(cp);
    i += n;
  }
  return out;
}

static string encode_u8(const u32string &s) {
  string out;
  for (char32_t c : s) {
    if (c < 0x80) out += (char)c;
    else if (c < 0x800) { out += (char)(0xc0 | (c >> 6)); out += (char)(0x80 | (c & 0x3f)); }
    else if (c < 0x10000) {
      out += (char)(0xe0 | (c >> 12)); out += (char)(0x80 | ((c >> 6) & 0x3f)); out += (char)(0x80 | (c & 0x3f));
    } else {
      out += (char)(0xf0 | (c >> 18)); out += (char)(0x80 | ((c >> 12) & 0x3f));
      out += (char)(0x80 | ((c >> 6) & 0x3f)); out += (char)(0x80 | (c & 0x3f));
    }
  }
  return out;
}

static string json_escape(const string &s) {
  string out;
  out.reserve(s.size() + 8);
  for (unsigned char c : s) {
    if (c == '"') out += "\\\"";
    else if (c == '\\') out += "\\\\";
    else if (c == '\n') out += "\\n";
    else if (c == '\r') out += "\\r";
    else if (c == '\t') out += "\\t";
    else if (c < 0x20) {
      char buf[8];
      snprintf(buf, sizeof buf, "\\u%04x", (unsigned)c);
      out += buf;
    } else {
      out += (char)c;
    }
  }
  return out;
}

static vector<string> split_ch(const string &s, char sep) {
  vector<string> out;
  size_t from = 0;
  for (size_t at; (at = s.find(sep, from)) != string::npos; from = at + 1)
    out.push_back(s.substr(from, at - from));
  out.push_back(s.substr(from));
  return out;
}

static u32string norm_cls(const u32string &s) {
  u32string out = s;
  for (char32_t &c : out) {
    if (c == U'地' || c == U'得') c = U'的';
    else if (c == U'她' || c == U'它') c = U'他';
  }
  return out;
}

static bool is_han(char32_t c) {
  return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) || (c >= 0x20000 && c <= 0x2FA1F);
}

// Minimal JSON string field parser for flat mine_librime_cands JSONL rows.
static bool parse_json_str(const string &s, size_t *pos, string *out) {
  if (*pos >= s.size() || s[*pos] != '"') return false;
  ++(*pos);
  out->clear();
  while (*pos < s.size()) {
    char c = s[(*pos)++];
    if (c == '"') return true;
    if (c == '\\' && *pos < s.size()) {
      char e = s[(*pos)++];
      if (e == '"' || e == '\\' || e == '/') out->push_back(e);
      else if (e == 'n') out->push_back('\n');
      else if (e == 'r') out->push_back('\r');
      else if (e == 't') out->push_back('\t');
      else if (e == 'u' && *pos + 4 <= s.size()) {
        unsigned cp = strtoul(s.substr(*pos, 4).c_str(), nullptr, 16);
        *pos += 4;
        *out += encode_u8(u32string(1, (char32_t)cp));
      }
    } else {
      out->push_back(c);
    }
  }
  return false;
}

struct MinedRow {
  string id, ctx, gold, code, s1_pred;
  vector<string> rime_cands;
};

static bool parse_mined_row(const string &line, MinedRow *row) {
  size_t p = 0;
  auto skip_ws = [&] { while (p < line.size() && (line[p] == ' ' || line[p] == '\t')) ++p; };
  skip_ws();
  if (p >= line.size() || line[p] != '{') return false;
  ++p;
  while (p < line.size()) {
    skip_ws();
    if (p < line.size() && line[p] == '}') return !row->gold.empty() && !row->code.empty();
    string key;
    if (!parse_json_str(line, &p, &key)) return false;
    skip_ws();
    if (p >= line.size() || line[p] != ':') return false;
    ++p;
    skip_ws();
    if (key == "rime_cands") {
      if (p >= line.size() || line[p] != '[') return false;
      ++p;
      while (p < line.size()) {
        skip_ws();
        if (line[p] == ']') { ++p; break; }
        string elem;
        if (!parse_json_str(line, &p, &elem)) return false;
        row->rime_cands.push_back(std::move(elem));
        skip_ws();
        if (p < line.size() && line[p] == ',') ++p;
      }
    } else {
      string val;
      if (!parse_json_str(line, &p, &val)) return false;
      if (key == "id") row->id = std::move(val);
      else if (key == "ctx") row->ctx = std::move(val);
      else if (key == "gold") row->gold = std::move(val);
      else if (key == "code") row->code = std::move(val);
      else if (key == "s1_pred") row->s1_pred = std::move(val);
    }
    skip_ws();
    if (p < line.size() && line[p] == ',') ++p;
  }
  return false;
}

struct ReadingTables {
  std::unordered_map<string, u32string> rare;
  std::unordered_map<string, float> reading;
  std::unordered_map<string, vector<std::pair<int, char32_t>>> allowed;
  std::unordered_map<u32string, vector<string>> word_readings;
  std::unordered_set<char32_t> polyphone_chars;

  bool is_rare(const string &code, char32_t c) const {
    auto it = rare.find(code);
    return it != rare.end() && it->second.find(c) != u32string::npos;
  }
  float reading_lp(const string &code, char32_t c) const {
    auto it = reading.find(code + encode_u8(u32string(1, c)));
    return it == reading.end() ? 0.f : it->second;
  }
};

struct StudentModel {
  nova_lm::MixedTokenizer tok;
  nova_lm::TreeLM lm;
  std::unordered_map<char32_t, int> vocab;
  vector<int> punct_ids;
  int cls = 0, unk = 0;

  StudentModel(const string &path, const string &backend_dir) : tok(path) {
    if (!lm.load(path, 6, 4096, backend_dir, false, false, true, true)) {
      fprintf(stderr, "FATAL: failed to load student model %s\n", path.c_str());
      exit(1);
    }
    const auto &toks = lm.tokens();
    for (int i = 0; i < (int)toks.size(); ++i) {
      if (toks[i] == "[CLS]") cls = i;
      else if (toks[i] == "[UNK]") unk = i;
      else {
        if (toks[i] == "[SEP]" || toks[i] == "<|endoftext|>") punct_ids.push_back(i);
        u32string t = decode_u8(toks[i]);
        if (t.size() == 1) vocab.emplace(t[0], i);
      }
    }
    cls = nova_lm::context_helpers::root_token(tok, lm.arch() != "gpt2");
    for (char32_t pc : {U'，', U'。', U'？', U'！', U'；', U'：', U'、', U',', U'.', U'”', U'）'}) {
      auto it = vocab.find(pc);
      if (it != vocab.end() && std::find(punct_ids.begin(), punct_ids.end(), it->second) == punct_ids.end())
        punct_ids.push_back(it->second);
    }
    fprintf(stderr, "Loaded Student %s | backend=%s gpu=%d\n", path.c_str(), lm.backend_name().c_str(), (int)lm.is_gpu());
  }

  int token_id(char32_t c) const {
    char32_t lc = (c >= U'A' && c <= U'Z') ? (c + 32) : c;
    auto it = vocab.find(lc);
    return it == vocab.end() ? unk : it->second;
  }
};

static u32string strip_ctx_ws(const string &ctx_u8, size_t max_chars) {
  u32string raw = decode_u8(ctx_u8), clean;
  clean.reserve(raw.size());
  for (char32_t c : raw) {
    if (c == U' ' || c == U'\t' || c == U'\n' || c == U'\r' || c == U'\ufffc' || c == U'\u200b' || c == U'\ufeff')
      continue;
    clean.push_back(c);
  }
  if (clean.size() > max_chars) clean = clean.substr(clean.size() - max_chars);
  return clean;
}

static string clean_ctx_u8(const string &ctx_u8, size_t max_chars) {
  u32string raw = decode_u8(ctx_u8), clean;
  clean.reserve(raw.size());
  for (char32_t c : raw) {
    if (c == U'\ufffc' || c == U'\u200b' || c == U'\ufeff' || c == U'\r') continue;
    clean.push_back(c);
  }
  if (clean.size() > max_chars) clean = clean.substr(clean.size() - max_chars);
  return encode_u8(clean);
}

int main(int argc, char **argv) {
  if (argc < 6) {
    fprintf(stderr,
            "usage: %s <shared_dir> <teacher.gguf> <backend_dir> <mined.jsonl> <out.jsonl> "
            "[--max-cands 20] [--beam 20] [--max-margin 3.5] [--easy-keep 0.10] "
            "[--ctx-chars 180] [--eos-w 0.55] [--student-eos-w 0.25] [--seed 42]\n",
            argv[0]);
    return 2;
  }
  const string shared_dir = argv[1], teacher_path = argv[2], backend_dir = argv[3];
  const string in_path = argv[4], out_path = argv[5];
  size_t max_cands = 20;
  int beam_w = 20;
  float max_margin = 3.5f, easy_keep = 0.10f, eos_w = 0.55f, student_eos_w = 0.25f;
  size_t ctx_chars = 180;
  unsigned seed = 42;
  for (int i = 6; i < argc; ++i) {
    if (!strcmp(argv[i], "--max-cands") && i + 1 < argc) max_cands = (size_t)atoi(argv[++i]);
    else if (!strcmp(argv[i], "--beam") && i + 1 < argc) beam_w = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--max-margin") && i + 1 < argc) max_margin = strtof(argv[++i], nullptr);
    else if (!strcmp(argv[i], "--easy-keep") && i + 1 < argc) easy_keep = strtof(argv[++i], nullptr);
    else if (!strcmp(argv[i], "--ctx-chars") && i + 1 < argc) ctx_chars = (size_t)atoi(argv[++i]);
    else if (!strcmp(argv[i], "--eos-w") && i + 1 < argc) eos_w = strtof(argv[++i], nullptr);
    else if (!strcmp(argv[i], "--student-eos-w") && i + 1 < argc) student_eos_w = strtof(argv[++i], nullptr);
    else if (!strcmp(argv[i], "--seed") && i + 1 < argc) seed = (unsigned)atoi(argv[++i]);
  }

  // Load Student (Nova-1 Medium GGUF) & assert reading tables exist!
  StudentModel student(shared_dir + "/nova_lm/gpt2.gguf", backend_dir);
  ReadingTables rt;
  {
    std::ifstream in(shared_dir + "/nova_rare.txt");
    string line;
    double rare_share = 0.0;
    while (std::getline(in, line)) {
      if (line.empty() || line[0] == '#') continue;
      auto f = split_ch(line, '\t');
      if (f.size() == 2 && f[0] == "rare_share") { rare_share = atof(f[1].c_str()); continue; }
      if (f.size() < 3 || f[0].size() != 2) continue;
      double sh = atof(f[2].c_str());
      if (sh <= 0) continue;
      rt.reading[f[0] + f[1]] = (float)std::log(sh);
      u32string ch = decode_u8(f[1]);
      if (ch.size() == 1) rt.polyphone_chars.insert(ch[0]);
      if (sh < rare_share) rt.rare[f[0]] += ch;
    }
  }
  {
    std::ifstream in(shared_dir + "/nova_lm/charmap.tsv");
    string line;
    while (std::getline(in, line)) {
      auto tab = line.find('\t');
      if (tab != 2) continue;
      string code = line.substr(0, 2);
      auto &list = rt.allowed[code];
      for (char32_t c : decode_u8(line.substr(tab + 1))) {
        auto it = student.vocab.find(c);
        if (it != student.vocab.end() && !rt.is_rare(code, c)) list.emplace_back(it->second, c);
      }
    }
  }
  if (rt.rare.empty() || rt.reading.size() < 1000 || rt.allowed.empty()) {
    fprintf(stderr, "FATAL: missing reading/charmap tables (rare=%zu reading=%zu allowed=%zu)\n",
            rt.rare.size(), rt.reading.size(), rt.allowed.size());
    return 1;
  }

  // Load Teacher GGUF (Qwen3-1.7B / 4B / 8B) with Metal/CUDA/Vulkan auto-acceleration
  nova_lm::MixedTokenizer ttok(teacher_path);
  nova_lm::TreeLM tlm;
  if (!tlm.load(teacher_path, 6, 4096, backend_dir, false, false, true, true)) {
    fprintf(stderr, "FATAL: failed to load teacher %s\n", teacher_path.c_str());
    return 1;
  }
  const int tcls = ttok.root_token_id();
  const vector<int> tnl = ttok.encode("\n");
  vector<int> tpunct{tcls};
  for (const char *p : {"，", "。", "？", "！", "；", "：", "、", ",", ".", "\n", "”", "）"}) {
    auto ids = ttok.encode(p);
    if (ids.size() == 1 && std::find(tpunct.begin(), tpunct.end(), ids[0]) == tpunct.end())
      tpunct.push_back(ids[0]);
  }
  fprintf(stderr, "Loaded Teacher %s | backend=%s gpu=%d punct=%zu\n",
          teacher_path.c_str(), tlm.backend_name().c_str(), (int)tlm.is_gpu(), tpunct.size());

  std::ifstream in(in_path);
  if (!in) { fprintf(stderr, "FATAL: cannot open %s\n", in_path.c_str()); return 1; }
  FILE *out = fopen(out_path.c_str(), "w");
  if (!out) { fprintf(stderr, "FATAL: cannot write %s\n", out_path.c_str()); return 1; }
  setvbuf(out, nullptr, _IOLBF, 0);

  std::mt19937 rng(seed);
  std::uniform_real_distribution<float> uni(0.f, 1.f);

  int total_rows = 0, kept_rows = 0, hard_rows = 0, total_cands = 0;
  auto t0 = std::chrono::steady_clock::now();
  string line;
  while (std::getline(in, line)) {
    if (line.empty()) continue;
    MinedRow row;
    if (!parse_mined_row(line, &row)) continue;
    ++total_rows;

    u32string gold32 = decode_u8(row.gold);
    const size_t n = gold32.size();
    if (n < 2 || row.code.size() != 2 * n) continue;
    vector<string> keys(n);
    bool codes_ok = true;
    for (size_t k = 0; k < n; ++k) {
      keys[k] = row.code.substr(2 * k, 2);
      if (rt.allowed.find(keys[k]) == rt.allowed.end()) { codes_ok = false; break; }
    }
    if (!codes_ok) continue;

    // 1. Run student code-constrained beam (exact runtime [CLS] + last 30 chars)
    u32string sctx = strip_ctx_ws(row.ctx, 30);
    student.lm.truncate(0);
    int root = student.lm.add(-1, student.cls);
    for (char32_t c : sctx) root = student.lm.add(root, student.token_id(c));
    student.lm.flush(true);

    struct BeamItem { int node; u32string text; float score; };
    vector<BeamItem> beam{{root, U"", 0.f}};
    for (size_t step = 0; step < n; ++step) {
      const auto &opts = rt.allowed.at(keys[step]);
      struct Cand { int parent; int tok; char32_t ch; float score; u32string text; };
      vector<Cand> next;
      next.reserve(beam.size() * opts.size());
      for (const auto &b : beam) {
        for (const auto &[tid, ch] : opts) {
          float lp = student.lm.logp(b.node, tid) + 0.5f * rt.reading_lp(keys[step], ch);
          next.push_back({b.node, tid, ch, b.score + lp, b.text + ch});
        }
      }
      if ((int)next.size() > beam_w) {
        std::partial_sort(next.begin(), next.begin() + beam_w, next.end(),
                          [](const Cand &a, const Cand &b) { return a.score > b.score; });
        next.resize((size_t)beam_w);
      } else {
        std::sort(next.begin(), next.end(), [](const Cand &a, const Cand &b) { return a.score > b.score; });
      }
      vector<BeamItem> nxt_beam;
      nxt_beam.reserve(next.size());
      for (const auto &c : next) {
        int nd = student.lm.add(c.parent, c.tok);
        if (nd < 0) break;
        nxt_beam.push_back({nd, c.text, c.score});
      }
      if (nxt_beam.empty()) break;
      student.lm.flush(false);
      beam.swap(nxt_beam);
    }

    // 2. Build merged candidate pool: gold (idx 0) U rime_cands U student beam
    vector<u32string> cands{gold32};
    std::unordered_set<u32string> seen{gold32};
    auto add_cand = [&](const u32string &u) {
      if (cands.size() >= max_cands || u.size() != n) return;
      if (seen.insert(u).second) cands.push_back(u);
    };
    for (const auto &rc : row.rime_cands) add_cand(decode_u8(rc));
    for (const auto &b : beam) add_cand(b.text);
    if (cands.size() < 2) continue;

    // 3. Score every candidate with exact student formula (char logp sum + optional eos_lp)
    student.lm.truncate(0);
    int sroot = student.lm.add(-1, student.cls);
    for (char32_t c : sctx) sroot = student.lm.add(sroot, student.token_id(c));
    std::unordered_map<u32string, int> snode;
    snode.emplace(U"", sroot);
    auto get_snode = [&](const u32string &pref) -> int {
      auto it = snode.find(pref);
      if (it != snode.end()) return it->second;
      int cur = sroot;
      for (size_t k = 0; k < pref.size(); ++k) {
        u32string sub = pref.substr(0, k + 1);
        auto jt = snode.find(sub);
        if (jt != snode.end()) cur = jt->second;
        else {
          cur = student.lm.add(cur, student.token_id(pref[k]));
          if (cur < 0) return -1;
          snode.emplace(sub, cur);
        }
      }
      return cur;
    };
    vector<int> s_end(cands.size(), -1);
    for (size_t ci = 0; ci < cands.size(); ++ci) s_end[ci] = get_snode(cands[ci]);
    student.lm.flush(false);

    vector<float> sM(cands.size(), -1e9f);
    for (size_t ci = 0; ci < cands.size(); ++ci) {
      if (s_end[ci] < 0) continue;
      float sc = 0.f;
      int cur = sroot;
      for (size_t k = 0; k < n; ++k) {
        int tid = student.token_id(cands[ci][k]);
        float lp = student.lm.logp(cur, tid);
        bool unseen = (tid == student.unk && is_han(cands[ci][k]));
        bool rare = rt.is_rare(keys[k], cands[ci][k]);
        sc += (unseen || rare) ? std::min(lp, kUnseen) : lp;
        cur = snode[cands[ci].substr(0, k + 1)];
      }
      if (student_eos_w > 0.f && !student.punct_ids.empty()) {
        float mx = -1e30f;
        vector<float> plps(student.punct_ids.size());
        for (size_t pi = 0; pi < student.punct_ids.size(); ++pi) {
          plps[pi] = student.lm.logp(s_end[ci], student.punct_ids[pi]);
          mx = std::max(mx, plps[pi]);
        }
        double ze = 0.0;
        for (float v : plps) ze += std::exp((double)(v - mx));
        sc += student_eos_w * (mx + (float)std::log(ze));
      }
      sM[ci] = sc;
    }

    // Margin filter against non-equivalent competitors
    u32string gnorm = norm_cls(gold32);
    float best_other = -1e30f;
    for (size_t ci = 1; ci < cands.size(); ++ci) {
      if (norm_cls(cands[ci]) != gnorm) best_other = std::max(best_other, sM[ci]);
    }
    float margin = (best_other > -1e20f) ? (sM[0] - best_other) : 99.f;
    bool is_hard = (margin < max_margin);
    if (!is_hard && uni(rng) >= easy_keep) continue;

    // 4. Score retained candidate pool with calibrated Qwen3 teacher ([BOS, '\n'] + ctx_180 + eos_lp)
    tlm.truncate(0);
    int troot = tlm.add(-1, tcls);
    for (int tid : tnl) troot = tlm.add(troot, tid);
    string tctx = clean_ctx_u8(row.ctx, ctx_chars);
    if (!tctx.empty()) {
      for (int tid : ttok.encode(tctx)) {
        int nd = tlm.add(troot, tid);
        if (nd < 0) break;
        troot = nd;
      }
    }
    tlm.flush(true);

    vector<vector<int>> ctoks(cands.size());
    vector<vector<int>> cnodes(cands.size());
    // Prefix-shared tree insertion across all candidates in this clause!
    std::unordered_map<uint64_t, int> edge_cache;
    for (size_t ci = 0; ci < cands.size(); ++ci) {
      ctoks[ci] = ttok.encode(encode_u8(cands[ci]));
      cnodes[ci].reserve(ctoks[ci].size() + 1);
      int cur = troot;
      cnodes[ci].push_back(cur);
      for (int tid : ctoks[ci]) {
        uint64_t ek = ((uint64_t)(uint32_t)cur << 32) | (uint32_t)tid;
        auto it = edge_cache.find(ek);
        if (it != edge_cache.end()) {
          cur = it->second;
        } else {
          int nd = tlm.add(cur, tid);
          if (nd < 0) { cur = -1; break; }
          edge_cache.emplace(ek, nd);
          cur = nd;
        }
        cnodes[ci].push_back(cur);
      }
    }
    tlm.flush(false);

    vector<float> sT(cands.size(), -1e9f);
    bool t_ok = true;
    for (size_t ci = 0; ci < cands.size(); ++ci) {
      if (cnodes[ci].size() != ctoks[ci].size() + 1 || cnodes[ci].back() < 0) { t_ok = false; break; }
      float sc = 0.f;
      for (size_t k = 0; k < ctoks[ci].size(); ++k) {
        sc += tlm.logp(cnodes[ci][k], ctoks[ci][k]);
      }
      if (eos_w > 0.f && !tpunct.empty()) {
        float mx = -1e30f;
        vector<float> plps(tpunct.size());
        for (size_t pi = 0; pi < tpunct.size(); ++pi) {
          plps[pi] = tlm.logp(cnodes[ci].back(), tpunct[pi]);
          mx = std::max(mx, plps[pi]);
        }
        double ze = 0.0;
        for (float v : plps) ze += std::exp((double)(v - mx));
        sc += eos_w * (mx + (float)std::log(ze));
      }
      sT[ci] = sc;
    }
    if (!t_ok) continue;

    // Emit distillation JSONL row
    fprintf(out, "{\"id\":\"%s\",\"ctx\":\"%s\",\"gold\":\"%s\",\"code\":\"%s\",\"gold_idx\":0,\"hard\":%s,\"margin\":%.4f,\"cands\":[",
            json_escape(row.id).c_str(), json_escape(row.ctx).c_str(), json_escape(row.gold).c_str(),
            json_escape(row.code).c_str(), is_hard ? "true" : "false", margin);
    for (size_t ci = 0; ci < cands.size(); ++ci)
      fprintf(out, "%s\"%s\"", ci ? "," : "", json_escape(encode_u8(cands[ci])).c_str());
    fprintf(out, "],\"sM\":[");
    for (size_t ci = 0; ci < cands.size(); ++ci) fprintf(out, "%s%.5f", ci ? "," : "", sM[ci]);
    fprintf(out, "],\"sT\":[");
    for (size_t ci = 0; ci < cands.size(); ++ci) fprintf(out, "%s%.5f", ci ? "," : "", sT[ci]);
    fprintf(out, "]}\n");

    ++kept_rows;
    if (is_hard) ++hard_rows;
    total_cands += (int)cands.size();
  }

  double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  fprintf(stderr, "score_teacher_gguf: total=%d kept=%d (hard=%d) cands=%d in %.1fs (%.1f cand/s)\n",
          total_rows, kept_rows, hard_rows, total_cands, secs, secs > 0 ? total_cands / secs : 0.0);
  fclose(out);
  return 0;
}
