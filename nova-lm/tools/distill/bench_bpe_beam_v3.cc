// Single-Model Native BPE + Lexicon-Guided Beam Search v2 (ZERO Medium, ZERO Reranker!).
// Fixes the two prototype bottlenecks:
//   1. Multi-token dictionary word jumps: common 2..4-char words from `nova_lexicon.txt` whose BPE
//      encoding has 2..3 tokens (e.g. 炒房, 野猪, 讨薪, 未果, 冰毒, 毒贩, 招行, 艾美奖) are expanded
//      atomically across `i -> i+L` so their first char is NEVER prematurely pruned at `dp[i+1]`!
//   2. Free dictionary signals on final top-BEAM survivors: exact `word_reading_penalty`, `-w_nw * n_words`,
//      and gentle `w_lex * lex_lp` + `0.55 * eos_lp` (0 extra neural nets!).
// Usage: bench_bpe_beam_v2 <gguf> <charmap> <rare> <lexicon> <word_readings> <backend> <eval.tsv> <beam> <max_rows> <out.tsv>
#include "mixed_tokenizer.h"
#include "nova_context_helpers.h"
#include "tree_lm.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <string>
#include <tuple>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using std::string;
using std::u32string;
using std::vector;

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

static vector<string> split_ch(const string &s, char sep) {
  vector<string> out;
  size_t from = 0;
  for (size_t at; (at = s.find(sep, from)) != string::npos; from = at + 1) out.push_back(s.substr(from, at - from));
  out.push_back(s.substr(from));
  return out;
}

static bool is_han_cp(char32_t c) {
  return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) || (c >= 0xF900 && c <= 0xFAFF);
}

int main(int argc, char **argv) {
  if (argc != 11) {
    fprintf(stderr, "usage: %s <gguf> <charmap> <rare> <lexicon> <word_readings> <backend> <eval.tsv> <beam> <max_rows> <out.tsv>\n", argv[0]);
    return 2;
  }
  const string gguf_path = argv[1], charmap_path = argv[2], rare_path = argv[3];
  const string lex_path = argv[4], wr_path = argv[5], backend_dir = argv[6];
  const string eval_path = argv[7], out_path = argv[10];
  const int BEAM = atoi(argv[8]);
  const int MAX_ROWS = atoi(argv[9]);
  auto env_f = [](const char *k, float def) {
    const char *v = getenv(k);
    return v && *v ? (float)atof(v) : def;
  };
  const float READING_W = env_f("BPE_RD_W", 0.70f);
  const float EOS_W = env_f("BPE_EOS_W", 0.55f);
  const float W_LEX = env_f("BPE_W_LEX", 0.10f);
  const float W_NW = env_f("BPE_W_NW", 0.30f);
  const float W_RD_FINAL = env_f("BPE_RD_FINAL", 0.85f);
  const float WR_MISMATCH_PEN = env_f("BPE_WR_MISMATCH_PEN", 4.5f);
  const int PROT_SLOTS = (int)env_f("BPE_PROT_SLOTS", 4.f);
  const int MAX_GRAFTS = (int)env_f("BPE_MAX_GRAFTS", 20.f);
  const bool MINE_GOLD = env_f("BPE_MINE_GOLD", 0.f) > 0.5f;
  const char *dump_pool_path = getenv("BPE_DUMP_POOL");
  std::ofstream pool_out;
  if (dump_pool_path && *dump_pool_path) pool_out.open(dump_pool_path);

  auto t_load = std::chrono::steady_clock::now();
  nova_lm::MixedTokenizer tok(gguf_path);
  nova_lm::TreeLM lm;
  if (!lm.load(gguf_path, 4, 4096, backend_dir, false, false, true, true)) {
    fprintf(stderr, "failed to load %s\n", gguf_path.c_str());
    return 1;
  }
  const int cls = tok.root_token_id();
  vector<int> nl_toks = tok.encode("\n");
  vector<int> punct_ids;
  if (cls >= 0) punct_ids.push_back(cls);
  for (const char *p : {"，", "。", "？", "！", "；", "：", "、", ",", ".", "\n", "”", "）"}) {
    auto ids = tok.encode(p);
    if (ids.size() == 1 && std::find(punct_ids.begin(), punct_ids.end(), ids[0]) == punct_ids.end())
      punct_ids.push_back(ids[0]);
  }

  // Load rare readings
  std::unordered_map<string, float> reading;
  std::unordered_map<string, u32string> rare;
  std::unordered_set<char32_t> polyphone_chars;
  {
    std::ifstream in(rare_path);
    string line;
    double rare_share = 0;
    while (std::getline(in, line)) {
      if (line.empty() || line[0] == '#') continue;
      auto f = split_ch(line, '\t');
      if (f.size() == 2 && f[0] == "rare_share") { rare_share = atof(f[1].c_str()); continue; }
      if (f.size() < 3 || f[0].size() != 2) continue;
      double sh = atof(f[2].c_str());
      if (sh <= 0) continue;
      reading[f[0] + f[1]] = (float)std::log(sh);
      u32string ch = decode_u8(f[1]);
      if (ch.size() == 1) polyphone_chars.insert(ch[0]);
      if (sh < rare_share) rare[f[0]] += ch;
    }
  }
  auto is_rare = [&](const string &code, char32_t c) {
    auto it = rare.find(code);
    return it != rare.end() && it->second.find(c) != u32string::npos;
  };
  auto reading_lp = [&](const string &code, char32_t c) -> float {
    auto it = reading.find(code + encode_u8(u32string(1, c)));
    return it == reading.end() ? 0.f : it->second;
  };

  std::unordered_map<u32string, vector<string>> word_readings;
  std::unordered_set<string> wr_pairs;  // "code" + utf8(char) attested inside any multi-char word in nova_word_readings.txt
  {
    std::ifstream in(wr_path);
    string line;
    while (std::getline(in, line)) {
      if (line.empty() || line[0] == '#') continue;
      size_t tab = line.find('\t');
      if (tab == string::npos) continue;
      u32string w = decode_u8(line.substr(0, tab));
      if (w.size() < 2) continue;
      vector<string> cs;
      for (const auto &c : split_ch(line.substr(tab + 1), ',')) {
        if (c.size() == w.size() * 2) {
          cs.push_back(c);
          for (size_t i = 0; i < w.size(); ++i) {
            wr_pairs.insert(c.substr(2 * i, 2) + encode_u8(u32string(1, w[i])));
          }
        }
      }
      if (!cs.empty()) word_readings.emplace(std::move(w), std::move(cs));
    }
  }
  auto is_wr_attested = [&](const string &code, char32_t c) {
    return wr_pairs.count(code + encode_u8(u32string(1, c))) > 0;
  };

  std::unordered_map<char32_t, vector<string>> char_codes;
  {
    std::ifstream in(charmap_path);
    string line;
    while (std::getline(in, line)) {
      auto tab = line.find('\t');
      if (tab != 2) continue;
      string code = line.substr(0, 2);
      for (char32_t c : decode_u8(line.substr(tab + 1))) {
        if (!is_rare(code, c) || is_wr_attested(code, c)) char_codes[c].push_back(code);
      }
    }
  }

  // Load 500k nova_lexicon.txt
  std::unordered_map<u32string, uint32_t> lexicon;
  double lex_log_total = 0;
  std::unordered_map<string, vector<std::pair<float, u32string>>> code_lex;
  {
    std::ifstream in(lex_path);
    string line;
    while (std::getline(in, line)) {
      size_t tab = line.find('\t');
      if (tab == string::npos) continue;
      if (line.compare(0, tab, "#total") == 0) {
        double tot = atof(line.c_str() + tab + 1);
        if (tot > 0) lex_log_total = std::log(tot);
        continue;
      }
      long cnt = atol(line.c_str() + tab + 1);
      if (cnt <= 0) continue;
      u32string w = decode_u8(line.substr(0, tab));
      lexicon.emplace(w, (uint32_t)cnt);
      if (w.size() < 2 || w.size() > 4 || lex_log_total <= 0) continue;
      float lp = (float)(std::log((double)cnt) - lex_log_total);
      if (lp < -14.5f) continue;  // keep real high-frequency words for atomic dictionary jumps
      auto wit = word_readings.find(w);
      if (wit != word_readings.end()) {
        for (const auto &cseq : wit->second) code_lex[cseq].emplace_back(lp, w);
      } else {
        vector<string> cseqs{""};
        bool ok = true;
        for (char32_t ch : w) {
          auto cit = char_codes.find(ch);
          if (cit == char_codes.end() || cit->second.empty()) { ok = false; break; }
          if (cit->second.size() == 1) {
            for (auto &s : cseqs) s += cit->second[0];
          } else if (cseqs.size() * cit->second.size() <= 8) {
            vector<string> nxt;
            for (const auto &s : cseqs)
              for (const auto &c : cit->second) nxt.push_back(s + c);
            cseqs.swap(nxt);
          } else {
            for (auto &s : cseqs) s += cit->second[0];
          }
        }
        if (ok) {
          for (const auto &cseq : cseqs) code_lex[cseq].emplace_back(lp, w);
        }
      }
    }
    for (auto &[k, v] : code_lex) {
      std::sort(v.begin(), v.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
      vector<std::pair<float, u32string>> dedup;
      for (auto &item : v) {
        bool dup = false;
        for (const auto &d : dedup) if (d.second == item.second) { dup = true; break; }
        if (!dup) {
          dedup.push_back(std::move(item));
          if (dedup.size() == 4) break;
        }
      }
      v.swap(dedup);
    }
  }

  auto word_matches_zrm = [&](const u32string &w, const string &cseq) -> bool {
    bool has_poly = false;
    for (char32_t ch : w) if (polyphone_chars.count(ch)) { has_poly = true; break; }
    if (!has_poly) return true;
    auto it = word_readings.find(w);
    if (it == word_readings.end()) return true;
    for (const auto &vc : it->second) if (vc == cseq) return true;
    return false;
  };

  auto lex_and_wr_pen = [&](const u32string &s, const string &zrm) -> std::tuple<float, int, float, float> {
    const size_t n = s.size();
    if (zrm.size() != 2 * n || n == 0) return {-100.f, (int)n, 0.f, 0.f};
    vector<double> dp(n + 1, -1e30);
    vector<int> wcnt(n + 1, 0);
    vector<size_t> prev(n + 1, 0);
    dp[0] = 0.0;
    for (size_t i = 0; i < n; ++i) {
      if (dp[i] < -1e29) continue;
      for (size_t j = i + 1; j <= std::min(n, i + (size_t)4); ++j) {
        auto it = lexicon.find(s.substr(i, j - i));
        double w = (it != lexicon.end()) ? (std::log((double)it->second) - lex_log_total)
                                         : (j == i + 1 ? -lex_log_total - 2.0 : -1e30);
        if (w < -1e29) continue;
        if (dp[i] + w > dp[j]) { dp[j] = dp[i] + w; wcnt[j] = wcnt[i] + 1; prev[j] = i; }
      }
    }
    float penalty = 0.f;
    float rd_single = 0.f;
    for (size_t j = n; j > 0;) {
      size_t i = prev[j];
      if (j - i >= 2) {
        if (!word_matches_zrm(s.substr(i, j - i), zrm.substr(2 * i, 2 * (j - i)))) penalty -= WR_MISMATCH_PEN;
      } else {
        string code = zrm.substr(2 * i, 2);
        rd_single += reading_lp(code, s[i]);
        if (is_rare(code, s[i]) && !is_wr_attested(code, s[i])) penalty -= 12.f;
      }
      j = i;
    }
    return {(float)dp[n], wcnt[n], penalty, rd_single};
  };

  // GPT-2 byte-level unicode -> raw UTF-8 decoder
  std::unordered_map<char32_t, unsigned char> u2b;
  {
    vector<int> bs;
    for (int b = '!'; b <= '~'; ++b) bs.push_back(b);
    for (int b = 0xA1; b <= 0xAC; ++b) bs.push_back(b);
    for (int b = 0xAE; b <= 0xFF; ++b) bs.push_back(b);
    vector<int> cs = bs;
    int n = 0;
    for (int b = 0; b < 256; ++b) {
      if (std::find(bs.begin(), bs.end(), b) == bs.end()) { bs.push_back(b); cs.push_back(256 + n++); }
    }
    for (size_t i = 0; i < bs.size(); ++i) u2b[(char32_t)cs[i]] = (unsigned char)bs[i];
  }
  auto decode_gpt2_tok = [&](const string &raw) -> string {
    u32string cps = decode_u8(raw);
    string bytes;
    bytes.reserve(cps.size());
    for (char32_t cp : cps) {
      auto it = u2b.find(cp);
      if (it == u2b.end()) return "";
      bytes.push_back((char)it->second);
    }
    return bytes;
  };

  // Index ALL pure-Han single BPE tokens (1..6 chars) by ZRM code
  struct TokOpt { int tid; u32string text; float rd_lp; };
  std::unordered_map<string, vector<TokOpt>> zrm_to_toks;
  std::unordered_set<u32string> single_tok_words;
  int n_1ch = 0, n_multi = 0;
  const int V = (int)lm.tokens().size();
  for (int tid = 0; tid < V; ++tid) {
    string s = decode_gpt2_tok(lm.tokens()[tid]);
    if (s.empty()) continue;
    u32string u = decode_u8(s);
    if (u.empty() || u.size() > 6) continue;
    bool all_han = true;
    for (char32_t ch : u) if (!is_han_cp(ch)) { all_han = false; break; }
    if (!all_han) continue;
    auto enc = tok.encode(s);
    if (enc.size() != 1 || enc[0] != tid) continue;
    if (u.size() == 1) {
      auto cit = char_codes.find(u[0]);
      if (cit == char_codes.end()) continue;
      for (const auto &code : cit->second) {
        zrm_to_toks[code].push_back({tid, u, READING_W * reading_lp(code, u[0])});
      }
      n_1ch++;
    } else {
      single_tok_words.insert(u);
      auto wit = word_readings.find(u);
      if (wit != word_readings.end()) {
        for (const auto &cseq : wit->second) zrm_to_toks[cseq].push_back({tid, u, 0.f});
        n_multi++;
      } else {
        vector<string> cseqs{""};
        bool ok = true;
        for (char32_t ch : u) {
          auto cit = char_codes.find(ch);
          if (cit == char_codes.end() || cit->second.empty()) { ok = false; break; }
          if (cit->second.size() == 1) {
            for (auto &cs : cseqs) cs += cit->second[0];
          } else if (cseqs.size() * cit->second.size() <= 8) {
            vector<string> nxt;
            for (const auto &cs : cseqs)
              for (const auto &c : cit->second) nxt.push_back(cs + c);
            cseqs.swap(nxt);
          } else {
            for (auto &cs : cseqs) cs += cit->second[0];
          }
        }
        if (ok) {
          for (const auto &cseq : cseqs) zrm_to_toks[cseq].push_back({tid, u, 0.f});
          n_multi++;
        }
      }
    }
  }

  // Also index 2-char lexicon words that split into 2 BPE tokens (`t0, t1`) for zero-pruning word expansion!
  // We store `t0` -> list of `(code_next, t1, word_u32)` OR simply keep top-3 non-single-token words per `code_lex`!
  struct LexJump { u32string text; vector<int> tids; float lex_lp; };
  std::unordered_map<string, vector<LexJump>> zrm_to_lex_jumps;
  int n_lex_jumps = 0;
  for (const auto &[cseq, vec] : code_lex) {
    if (cseq.size() < 4 || cseq.size() > 8) continue;
    for (const auto &[lp, w] : vec) {
      if (single_tok_words.count(w)) continue;  // already in zrm_to_toks as 1-token jump!
      auto ids = tok.encode(encode_u8(w));
      if (ids.size() >= 2 && ids.size() <= 4) {
        zrm_to_lex_jumps[cseq].push_back({w, std::move(ids), lp});
        n_lex_jumps++;
        if (zrm_to_lex_jumps[cseq].size() == 3) break;
      }
    }
  }
  fprintf(stderr, "loaded %s gpu=%d in %.0fms | 1ch=%d multi=%d lex_jumps=%d\n",
          gguf_path.c_str(), (int)lm.is_gpu(),
          std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t_load).count(),
          n_1ch, n_multi, n_lex_jumps);

  std::ifstream in(eval_path);
  string hline;
  if (!std::getline(in, hline)) return 1;
  auto hdr = split_ch(hline, '\t');
  int c_id = -1, c_zrm = -1, c_ctx = -1, c_sent = -1;
  for (int i = 0; i < (int)hdr.size(); ++i) {
    if (hdr[i] == "id") c_id = i;
    else if (hdr[i] == "zrm") c_zrm = i;
    else if (hdr[i] == "context") c_ctx = i;
    else if (hdr[i] == "sentence") c_sent = i;
  }

  std::ofstream out(out_path);
  vector<double> syl_ms_list, sent_ms_list;
  string line;
  int rows = 0;
  auto t_all = std::chrono::steady_clock::now();

  while (std::getline(in, line)) {
    if (line.empty()) continue;
    auto f = split_ch(line, '\t');
    if ((int)f.size() <= std::max({c_id, c_zrm, c_ctx})) continue;
    if (MAX_ROWS > 0 && rows >= MAX_ROWS) break;
    rows++;

    const string &rid = f[c_id];
    const string &zrm = f[c_zrm];
    const size_t n_syl = zrm.size() / 2;
    u32string ctx_u = nova_lm::context_helpers::normalize_history(decode_u8(f[c_ctx]));
    while (!ctx_u.empty() && ctx_u.back() == U' ') ctx_u.pop_back();
    auto ctx_ids = nova_lm::context_helpers::context_tokens(tok, ctx_u, 180, 1500, false);

    auto t_s = std::chrono::steady_clock::now();
    lm.truncate(0);
    int root = lm.add(-1, cls);
    for (int t : nl_toks) root = lm.add(root, t);
    for (int t : ctx_ids) root = lm.add(root, t);
    lm.flush(/*only_last_logits=*/true);

    struct Hyp {
      int parent_node;
      int last_tid;
      int node;
      u32string text;
      float score;
      bool prot;
    };
    vector<vector<Hyp>> dp(n_syl + 1);
    dp[0].push_back({-1, -1, root, U"", 0.f, false});

    // Helper: ensure node path for a multi-token word is in tree (batched via TokenPrefixes!)
    nova_lm::context_helpers::TokenPrefixes tp;

    for (size_t i = 0; i < n_syl; ++i) {
      auto t_k = std::chrono::steady_clock::now();
      if (i > 0) {
        auto &vec = dp[i];
        std::sort(vec.begin(), vec.end(), [](const Hyp &a, const Hyp &b) { return a.score > b.score; });
        vector<Hyp> pruned;
        std::unordered_set<u32string> seen_txt;
        int n_prot = 0;
        for (auto &h : vec) {
          if (seen_txt.count(h.text)) continue;
          if ((int)pruned.size() < BEAM) {
            seen_txt.insert(h.text);
            pruned.push_back(std::move(h));
          } else if (h.prot && n_prot < PROT_SLOTS) {
            seen_txt.insert(h.text);
            pruned.push_back(std::move(h));
            n_prot++;
          }
          if ((int)pruned.size() >= BEAM + PROT_SLOTS) break;
        }
        vec.swap(pruned);
        bool any_added = false;
        for (auto &h : vec) {
          if (h.node < 0 && h.parent_node >= 0) {
            int ch = tp.child(h.parent_node, h.last_tid);
            if (ch >= 0) {
              h.node = ch;
            } else {
              vector<nova_lm::context_helpers::Piece> ps{{h.last_tid, 0, 0}};
              h.node = tp.add(lm, h.parent_node, ps);
              if (h.node >= 0) any_added = true;
            }
          }
        }
        if (any_added) lm.flush();
      }
      if (dp[i].empty()) continue;

      // Collect protected first-tokens of multi-token lexicon words starting at `i` (`L=2..4`)
      std::unordered_set<int> prot_tids;
      if (PROT_SLOTS > 0) {
        for (size_t L = 2; L <= 4 && i + L <= n_syl; ++L) {
          auto it_lj = zrm_to_lex_jumps.find(zrm.substr(2 * i, 2 * L));
          if (it_lj == zrm_to_lex_jumps.end()) continue;
          for (const auto &lj : it_lj->second) {
            if (!lj.tids.empty()) prot_tids.insert(lj.tids[0]);
          }
        }
      }

      // Expand 1-char & multi-char single-BPE tokens (zero extra flush!)
      for (size_t L = 1; L <= 6 && i + L <= n_syl; ++L) {
        auto it = zrm_to_toks.find(zrm.substr(2 * i, 2 * L));
        if (it == zrm_to_toks.end()) continue;
        const auto &opts = it->second;
        auto &dst = dp[i + L];
        for (size_t hi = 0; hi < dp[i].size(); ++hi) {
          const auto &h = dp[i][hi];
          if (h.node < 0) continue;
          for (const auto &opt : opts) {
            float sc = h.score + lm.logp(h.node, opt.tid) + opt.rd_lp;
            bool is_prot = (hi < 4 && !prot_tids.empty() && prot_tids.count(opt.tid) > 0);
            dst.push_back({h.node, opt.tid, -1, h.text + opt.text, sc, is_prot});
          }
        }
      }

      for (size_t L = 1; L <= 6 && i + L <= n_syl; ++L) {
        auto &dst = dp[i + L];
        if ((int)dst.size() > BEAM * 6) {
          std::sort(dst.begin(), dst.end(), [](const Hyp &a, const Hyp &b) {
            if (a.prot != b.prot) return a.prot > b.prot;
            return a.score > b.score;
          });
          // Keep up to PROT_SLOTS*4 protected + BEAM*3 top overall
          vector<Hyp> kept;
          kept.reserve(BEAM * 4);
          int np = 0;
          vector<Hyp> rest;
          for (auto &h : dst) {
            if (h.prot && np < PROT_SLOTS * 3) { kept.push_back(std::move(h)); np++; }
            else rest.push_back(std::move(h));
          }
          if ((int)rest.size() > BEAM * 3) {
            std::nth_element(rest.begin(), rest.begin() + BEAM * 3, rest.end(),
                             [](const Hyp &a, const Hyp &b) { return a.score > b.score; });
            rest.resize(BEAM * 3);
          }
          for (auto &h : rest) kept.push_back(std::move(h));
          dst.swap(kept);
        }
      }
      if (i > 0) {
        syl_ms_list.push_back(std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t_k).count());
      }
    }

    // Collect top-BEAM beam survivors + 1-span 500k lexicon word grafts on beam[0..1] (fixes ALL multi-token words like 炒房/讨薪/冰毒/毒贩/招行/野猪 in ONE SINGLE FINAL FLUSH!)
    auto &fin = dp[n_syl];
    std::sort(fin.begin(), fin.end(), [](const Hyp &a, const Hyp &b) { return a.score > b.score; });
    vector<u32string> cands;
    std::unordered_set<u32string> seen_c;
    auto add_c = [&](const u32string &s) {
      if (s.size() == n_syl && seen_c.insert(s).second) cands.push_back(s);
    };
    for (const auto &h : fin) {
      add_c(h.text);
      if ((int)cands.size() >= std::max(BEAM, 16)) break;
    }

    // Add boundary-aligned & top-lexicon 1-span multi-char word grafts (`L=2..4`) on top-2 beam winners!
    if (!cands.empty() && MAX_GRAFTS > 0) {
      struct Graft { float lp; u32string s; };
      vector<Graft> grafts;
      size_t n_base = std::min((size_t)3, cands.size());
      for (size_t bi = 0; bi < n_base; ++bi) {
        const u32string &base = cands[bi];
        for (size_t i = 0; i < n_syl; ++i) {
          for (size_t L = 2; L <= 4 && i + L <= n_syl; ++L) {
            auto it = code_lex.find(zrm.substr(2 * i, 2 * L));
            if (it == code_lex.end()) continue;
            u32string cur = base.substr(i, L);
            for (const auto &[lp, w] : it->second) {
              if (w != cur) grafts.push_back({lp - 1.0f * (float)bi, base.substr(0, i) + w + base.substr(i + L)});
            }
          }
        }
      }
      std::sort(grafts.begin(), grafts.end(), [](const Graft &a, const Graft &b) { return a.lp > b.lp; });
      int added_g = 0;
      for (const auto &g : grafts) {
        if (added_g >= MAX_GRAFTS) break;
        size_t prev_sz = cands.size();
        add_c(g.s);
        if (cands.size() > prev_sz) added_g++;
      }
    }

    int gold_in_pool = -1;
    if (MINE_GOLD && c_sent >= 0 && (int)f.size() > c_sent) {
      u32string gold_u = decode_u8(f[c_sent]);
      gold_in_pool = seen_c.count(gold_u) > 0 ? 1 : 0;
      if (!gold_in_pool && gold_u.size() == n_syl) add_c(gold_u);
    }

    // Exact canonical BPE + EOS + free dictionary rescore of all `cands` in ONE shared-prefix tree flush!
    vector<vector<int>> seqs;
    vector<int> end_nodes;
    seqs.reserve(cands.size());
    end_nodes.reserve(cands.size());
    for (const auto &c : cands) {
      auto ids = tok.encode(encode_u8(c));
      vector<nova_lm::context_helpers::Piece> ps;
      ps.reserve(ids.size());
      for (int id : ids) ps.push_back({id, 0, 0});
      int en = ps.empty() ? root : tp.add(lm, root, ps);
      seqs.push_back(std::move(ids));
      end_nodes.push_back(en);
    }
    lm.flush();

    u32string best_txt = cands.empty() ? U"" : cands[0];
    float best_sc = -1e30f;
    for (size_t ci = 0; ci < cands.size(); ++ci) {
      if (end_nodes[ci] < 0 || seqs[ci].empty()) continue;
      int nd = root;
      float s2 = 0.f;
      bool ok = true;
      for (int id : seqs[ci]) {
        s2 += lm.logp(nd, id);
        nd = tp.child(nd, id);
        if (nd < 0) { ok = false; break; }
      }
      if (!ok) continue;
      // Clause-end punct EOS bonus
      float eos_lp = 0.f;
      if (!punct_ids.empty()) {
        float mx = -1e30f;
        vector<float> plps(punct_ids.size());
        for (size_t pi = 0; pi < punct_ids.size(); ++pi) {
          plps[pi] = lm.logp(nd, punct_ids[pi]);
          if (plps[pi] > mx) mx = plps[pi];
        }
        double z = 0.0;
        for (float v : plps) z += std::exp((double)(v - mx));
        eos_lp = mx + (float)std::log(z);
      }
      // Free dictionary signals (only single-char reading_lp + word_reading_penalty + lex_lp + n_words)
      auto [lex_lp, nw, wr_pen, rd_single] = lex_and_wr_pen(cands[ci], zrm);
      float sc = s2 + EOS_W * eos_lp + W_RD_FINAL * (rd_single + wr_pen) + W_LEX * lex_lp - W_NW * (float)nw;
      if (pool_out.is_open()) {
        pool_out << rid << '\t' << encode_u8(cands[ci]) << '\t' << s2 << '\t' << eos_lp
                 << '\t' << rd_single << '\t' << wr_pen << '\t' << lex_lp << '\t' << nw
                 << '\t' << (int)seqs[ci].size();
        if (MINE_GOLD) pool_out << '\t' << gold_in_pool;
        pool_out << '\n';
      }
      if (sc > best_sc) { best_sc = sc; best_txt = cands[ci]; }
    }
    sent_ms_list.push_back(std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t_s).count());
    out << rid << '\t' << encode_u8(best_txt) << '\n';
    if (rows % 2000 == 0) {
      double el = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_all).count();
      fprintf(stderr, "  progress rows=%d elapsed=%.1fs (%.1f ms/row)\n", rows, el, 1000.0 * el / rows);
    }
  }

  auto stats = [](const char *nm, vector<double> v) {
    if (v.empty()) return;
    std::sort(v.begin(), v.end());
    double sum = 0; for (double x : v) sum += x;
    fprintf(stderr, "  %-16s n=%5zu | mean=%5.2f ms | p50=%5.2f ms | p95=%5.2f ms\n",
            nm, v.size(), sum / v.size(), v[v.size() / 2], v[(size_t)(0.95 * (v.size() - 1))]);
  };
  double tot_s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_all).count();
  fprintf(stderr, "DONE v2 %d rows (beam=%d) in %.1fs:\n", rows, BEAM, tot_s);
  stats("per_syllable", syl_ms_list);
  stats("per_sentence", sent_ms_list);
  return 0;
}
