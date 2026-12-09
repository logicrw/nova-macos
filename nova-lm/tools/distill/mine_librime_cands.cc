// Real librime + Nova-1 Stage-1 hard-negative miner for Stage-1 distillation.
// Drives real Squirrel.app SharedSupport (with hard assertions on nova_rare.txt,
// nova_word_readings.txt, and nova_lexicon.txt) to extract:
//   - s1_pred: real Stage-1 top sentence
//   - rime_sents: upstream 500k-dictionary candidates
//   - tree_blocks: nova_tree block alternatives for realistic hard-negative splicing
//
// Usage:
//   mine_librime_cands <shared_dir> <user_dir> <clauses.tsv> <out.jsonl> [--shard i/N]
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include "librime/src/rime_api.h"

using std::string;
using std::vector;

static vector<string> split_ch(const string &s, char sep) {
  vector<string> out;
  size_t from = 0;
  for (size_t at; (at = s.find(sep, from)) != string::npos; from = at + 1)
    out.push_back(s.substr(from, at - from));
  out.push_back(s.substr(from));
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

static size_t utf8_len(const string &s) {
  size_t n = 0;
  for (unsigned char c : s)
    if ((c & 0xC0) != 0x80) ++n;
  return n;
}

static string tail_utf8_surrounding(const string &s, size_t max_chars) {
  if (s.empty()) return "-";
  vector<size_t> starts;
  for (size_t i = 0; i < s.size();) {
    starts.push_back(i);
    unsigned char b = (unsigned char)s[i];
    i += (b < 0x80) ? 1 : (b < 0xE0) ? 2 : (b < 0xF0) ? 3 : 4;
  }
  if (starts.empty()) return "-";
  if (starts.size() <= max_chars) return s;
  return string("\x1e") + s.substr(starts[starts.size() - max_chars]);
}

static bool assert_file_nonempty(const string &path, long min_bytes) {
  FILE *f = fopen(path.c_str(), "rb");
  if (!f) {
    fprintf(stderr, "FATAL: missing required SharedSupport file: %s\n", path.c_str());
    return false;
  }
  fseek(f, 0, SEEK_END);
  long sz = ftell(f);
  fclose(f);
  if (sz < min_bytes) {
    fprintf(stderr, "FATAL: file too small (%ld < %ld): %s\n", sz, min_bytes, path.c_str());
    return false;
  }
  return true;
}

// Parse nova_tree lines and splice each block's overview alternatives into s1_pred
// to obtain realistic Rime 500k-dictionary hard-negative sentences of equal length.
static void extract_tree_splices(const string &tree_raw, const string &base_sent, size_t gold_chars,
                                 vector<string> *out_cands, std::unordered_set<string> *seen) {
  if (tree_raw.empty() || base_sent.empty()) return;
  auto lines = split_ch(tree_raw, '\n');
  struct Blk {
    string word;
    vector<string> alts;
  };
  vector<Blk> blks;
  size_t total_chars = 0;
  for (const auto &line : lines) {
    if (line.empty()) continue;
    auto f = split_ch(line, '\t');
    if (f.size() < 5) continue;
    if (f[0].find('t') != string::npos) continue;  // skip typo lines
    string w = split_ch(f[4], '\x1f')[0];
    size_t wlen = utf8_len(w);
    total_chars += wlen;
    Blk b;
    b.word = w;
    for (size_t k = 5; k < f.size(); ++k) {
      string a = split_ch(f[k], '\x1f')[0];
      if (!a.empty() && a != w && utf8_len(a) == wlen) b.alts.push_back(a);
    }
    blks.push_back(std::move(b));
  }
  if (total_chars != gold_chars || blks.empty()) return;
  for (size_t i = 0; i < blks.size(); ++i) {
    for (const auto &alt : blks[i].alts) {
      string cand;
      for (size_t j = 0; j < blks.size(); ++j) cand += (j == i ? alt : blks[j].word);
      if (utf8_len(cand) == gold_chars && seen->insert(cand).second) out_cands->push_back(cand);
    }
  }
}

int main(int argc, char **argv) {
  if (argc < 5) {
    fprintf(stderr, "usage: %s <shared_dir> <user_dir> <clauses.tsv> <out.jsonl> [--shard i/N]\n", argv[0]);
    return 2;
  }
  const string shared_dir = argv[1], user_dir = argv[2], in_path = argv[3], out_path = argv[4];
  int shard_idx = 0, num_shards = 1;
  for (int i = 5; i < argc; ++i) {
    if (!strcmp(argv[i], "--shard") && i + 1 < argc) {
      sscanf(argv[++i], "%d/%d", &shard_idx, &num_shards);
    }
  }
  if (num_shards < 1 || shard_idx < 0 || shard_idx >= num_shards) {
    fprintf(stderr, "FATAL: invalid --shard %d/%d\n", shard_idx, num_shards);
    return 2;
  }

  // Hard assertion that production reading & lexicon tables are present!
  if (!assert_file_nonempty(shared_dir + "/nova_rare.txt", 1000) ||
      !assert_file_nonempty(shared_dir + "/nova_word_readings.txt", 1000) ||
      !assert_file_nonempty(shared_dir + "/nova_lexicon.txt", 10000)) {
    return 1;
  }

  std::ifstream in(in_path);
  if (!in) {
    fprintf(stderr, "FATAL: cannot open %s\n", in_path.c_str());
    return 1;
  }
  FILE *out = fopen(out_path.c_str(), "w");
  if (!out) {
    fprintf(stderr, "FATAL: cannot write %s\n", out_path.c_str());
    return 1;
  }
  setvbuf(out, nullptr, _IOLBF, 0);

  string hline;
  if (!std::getline(in, hline)) return 1;
  while (!hline.empty() && (hline.back() == '\r' || hline.back() == '\n')) hline.pop_back();
  auto hdr = split_ch(hline, '\t');
  int c_id = -1, c_ctx = -1, c_gold = -1, c_zrm = -1;
  for (int i = 0; i < (int)hdr.size(); ++i) {
    if (hdr[i] == "id") c_id = i;
    else if (hdr[i] == "context" || hdr[i] == "ctx") c_ctx = i;
    else if (hdr[i] == "gold" || hdr[i] == "sentence") c_gold = i;
    else if (hdr[i] == "zrm" || hdr[i] == "code") c_zrm = i;
  }
  if (c_id < 0 || c_ctx < 0 || c_gold < 0 || c_zrm < 0) {
    fprintf(stderr, "FATAL: missing required TSV columns (id, context, gold, zrm)\n");
    return 1;
  }

  RimeApi *api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = shared_dir.c_str();
  traits.user_data_dir = user_dir.c_str();
  traits.app_name = "rime.nova-distill-miner";
  traits.log_dir = "";
  traits.min_log_level = 2;
  api->setup(&traits);
  api->initialize(&traits);
  api->join_maintenance_thread();

  RimeSessionId s = api->create_session();
  if (!s || !api->select_schema(s, "nova")) {
    fprintf(stderr, "FATAL: failed to select nova schema\n");
    return 1;
  }
  for (int i = 0; i < 200; ++i) {
    api->clear_composition(s);
    api->process_key(s, 'n', 0);
    api->process_key(s, 'i', 0);
    char ready[16] = {0};
    api->get_property(s, "nova_lm_ready", ready, sizeof ready);
    if (!strcmp(ready, "1")) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
  }
  api->clear_composition(s);

  static char tree_buf[1 << 16];
  string line;
  int row_idx = 0, written = 0;
  auto t0 = std::chrono::steady_clock::now();
  while (std::getline(in, line)) {
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
    if (line.empty()) continue;
    int my_idx = row_idx++;
    if (my_idx % num_shards != shard_idx) continue;

    auto f = split_ch(line, '\t');
    int need = std::max(std::max(c_id, c_ctx), std::max(c_gold, c_zrm));
    if ((int)f.size() <= need) continue;

    const string &id = f[c_id];
    const string &ctx_raw = f[c_ctx];
    const string &gold = f[c_gold];
    const string &zrm = f[c_zrm];
    const size_t gold_chars = utf8_len(gold);
    if (gold_chars < 2 || zrm.size() != gold_chars * 2) continue;

    api->clear_composition(s);
    api->set_property(s, "nova_lm_reset", "1");
    string surr = tail_utf8_surrounding(ctx_raw, 200);
    api->set_property(s, "nova_lm_surrounding", surr.c_str());
    api->set_input(s, zrm.c_str());

    string s1_pred;
    vector<string> rime_cands;
    std::unordered_set<string> seen;
    seen.insert(gold);

    RIME_STRUCT(RimeContext, rctx);
    if (api->get_context(s, &rctx)) {
      if (rctx.menu.num_candidates > 0 && rctx.menu.candidates[0].text) {
        s1_pred = rctx.menu.candidates[0].text;
        if (utf8_len(s1_pred) == gold_chars && seen.insert(s1_pred).second) rime_cands.push_back(s1_pred);
      }
      for (int ci = 1; ci < rctx.menu.num_candidates && ci < 8; ++ci) {
        if (!rctx.menu.candidates[ci].text) continue;
        string cand = rctx.menu.candidates[ci].text;
        if (utf8_len(cand) == gold_chars && seen.insert(cand).second) rime_cands.push_back(cand);
      }
      api->free_context(&rctx);
    }

    tree_buf[0] = 0;
    api->get_property(s, "nova_tree", tree_buf, sizeof tree_buf);
    extract_tree_splices(string(tree_buf), s1_pred, gold_chars, &rime_cands, &seen);
    api->clear_composition(s);

    fprintf(out, "{\"id\":\"%s\",\"ctx\":\"%s\",\"gold\":\"%s\",\"code\":\"%s\",\"s1_pred\":\"%s\",\"rime_cands\":[",
            json_escape(id).c_str(), json_escape(ctx_raw).c_str(), json_escape(gold).c_str(),
            json_escape(zrm).c_str(), json_escape(s1_pred).c_str());
    for (size_t i = 0; i < rime_cands.size(); ++i) {
      fprintf(out, "%s\"%s\"", i ? "," : "", json_escape(rime_cands[i]).c_str());
    }
    fprintf(out, "]}\n");
    ++written;
  }

  double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  fprintf(stderr, "mine_librime_cands shard %d/%d: written=%d in %.1fs (%.1f rows/s)\n",
          shard_idx, num_shards, written, secs, secs > 0 ? written / secs : 0.0);

  api->destroy_session(s);
  api->finalize();
  fclose(out);
  return 0;
}
