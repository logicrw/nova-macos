// Header-only Supernova ASCII-identifier BPE + Unicode character tokenizer.
// Nova v1's empty merges / [ CLS] sentinel select character lookup.
#pragma once

#include <gguf.h>
#include <algorithm>
#include <cstdint>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <queue>
#include <stdexcept>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

namespace nova_lm {

// Strict Unicode scalar decoding. Keeping each scalar as UTF-8 also permits
// byte-exact token lookup without locale, codecvt, or third-party dependencies.
inline std::vector<std::string> utf8_chars(const std::string &text) {
  std::vector<std::string> result;
  for (size_t i = 0; i < text.size();) {
    const auto lead = static_cast<unsigned char>(text[i]);
    size_t n = lead < 0x80 ? 1 : lead >= 0xc2 && lead <= 0xdf ? 2 :
               lead >= 0xe0 && lead <= 0xef ? 3 : lead >= 0xf0 && lead <= 0xf4 ? 4 : 0;
    if (!n || n > text.size() - i) throw std::runtime_error("invalid UTF-8");
    uint32_t cp = lead & (n == 1 ? 0x7f : n == 2 ? 0x1f : n == 3 ? 0x0f : 0x07);
    for (size_t j = 1; j < n; ++j) {
      auto b = static_cast<unsigned char>(text[i + j]);
      if ((b & 0xc0) != 0x80) throw std::runtime_error("invalid UTF-8 continuation");
      cp = (cp << 6) | (b & 0x3f);
    }
    if ((n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) || (n == 4 && cp < 0x10000) ||
        cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) throw std::runtime_error("invalid Unicode scalar");
    result.push_back(text.substr(i, n));
    i += n;
  }
  return result;
}

class MixedTokenizer {
 public:
  // Read tokenizer metadata independently of the model backend. No weight data
  // is allocated, and TreeLM does not need any tokenizer-specific changes.
  explicit MixedTokenizer(const std::string &gguf_path) {
    gguf_init_params params{true, nullptr};
    std::unique_ptr<gguf_context, decltype(&gguf_free)> g(gguf_init_from_file(gguf_path.c_str(), params), gguf_free);
    if (!g) throw std::runtime_error("cannot read GGUF tokenizer: " + gguf_path);
    auto strings = [&](const char *key, bool required) {
      std::vector<std::string> values;
      int64_t k = gguf_find_key(g.get(), key);
      if (k < 0) {
        if (required) throw std::runtime_error(std::string("missing GGUF key: ") + key);
        return values;
      }
      if (gguf_get_kv_type(g.get(), k) != GGUF_TYPE_ARRAY || gguf_get_arr_type(g.get(), k) != GGUF_TYPE_STRING)
        throw std::runtime_error(std::string("expected GGUF string array: ") + key);
      for (size_t i = 0; i < gguf_get_arr_n(g.get(), k); ++i) values.emplace_back(gguf_get_arr_str(g.get(), k, i));
      return values;
    };
    tokens_ = strings("tokenizer.ggml.tokens", true);
    auto merges = strings("tokenizer.ggml.merges", false);
    initialize(merges);
    auto special = [&](const char *key, int fallback) {
      int64_t k = gguf_find_key(g.get(), key);
      if (k < 0) return fallback;
      if (gguf_get_kv_type(g.get(), k) != GGUF_TYPE_UINT32) throw std::runtime_error("invalid special token metadata");
      uint32_t id = gguf_get_val_u32(g.get(), k);
      if (id >= tokens_.size()) throw std::runtime_error("special token ID outside vocabulary");
      return static_cast<int>(id);
    };
    unknown_ = special("tokenizer.ggml.unknown_token_id", unknown_);
    bos_ = special("tokenizer.ggml.bos_token_id", bos_);
  }

  MixedTokenizer(std::vector<std::string> tokens, const std::vector<std::string> &merges)
      : tokens_(std::move(tokens)) { initialize(merges); }

  const std::vector<std::string> &tokens() const { return tokens_; }
  int token_id(const std::string &token) const {
    auto it = ids_.find(token);
    return it == ids_.end() ? -1 : it->second;
  }
  int bos_token_id() const { return bos_; }
  bool has_bpe() const { return !ranks_.empty(); }

  std::vector<int> encode(const std::string &text) const {
    const auto chars = utf8_chars(text);
    std::vector<int> result;
    for (size_t i = 0; i < chars.size();) {
      if (ascii(chars[i])) {
        size_t end = i + 1;
        while (end < chars.size() && ascii(chars[end])) ++end;
        bpe(chars, i, end, result);
        i = end;
      } else {
        std::string c = chars[i++];
        if (c == "\r") {
          if (i < chars.size() && chars[i] == "\n") ++i;
          c = "\n";
        } else if (horizontal(c)) {
          while (i < chars.size() && horizontal(chars[i])) ++i;
          c = " ";
        }
        result.push_back(lookup(c));
      }
    }
    return result;
  }

 private:
  static bool ascii(const std::string &s) {
    if (s.size() != 1) return false;
    char c = s[0];
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
  }
  static bool ascii_run(const std::string &s) {
    return !s.empty() && std::all_of(s.begin(), s.end(), [](char c) { return ascii(std::string(1, c)); });
  }
  static bool horizontal(const std::string &s) { return s == " " || s == "\t" || s == "　"; }
  int lookup(const std::string &s) const {
    int id = token_id(s);
    if (id >= 0) return id;
    if (unknown_ >= 0) return unknown_;
    throw std::runtime_error("token absent and no [UNK]/unknown_token_id: " + s);
  }
  void initialize(const std::vector<std::string> &merges) {
    if (tokens_.empty() || tokens_.size() > static_cast<size_t>(std::numeric_limits<int>::max()))
      throw std::runtime_error("invalid tokenizer vocabulary size");
    for (size_t i = 0; i < tokens_.size(); ++i)
      if (!ids_.emplace(tokens_[i], static_cast<int>(i)).second) throw std::runtime_error("duplicate vocabulary token");
    unknown_ = token_id("[UNK]");
    bos_ = token_id("[BOS]");
    if (bos_ < 0) bos_ = token_id("[CLS]");
    if (merges.empty() || (merges.size() == 1 && merges.front() == "[ CLS]")) return;
    std::map<std::string, bool> available;
    for (const auto &token : tokens_) if (ascii(token)) available[token] = true;
    for (size_t i = 0; i < merges.size(); ++i) {
      size_t p = merges[i].find(' ');
      if (p == std::string::npos) throw std::runtime_error("invalid ASCII BPE merge");
      auto left = merges[i].substr(0, p), right = merges[i].substr(p + 1);
      if (!ascii_run(left) || !ascii_run(right) || !available.count(left) || !available.count(right) ||
          token_id(left + right) < 0 || !ranks_.emplace(std::make_pair(left, right), i).second)
        throw std::runtime_error("invalid or unordered ASCII BPE merge: " + merges[i]);
      available[left + right] = true;
    }
  }
  void bpe(const std::vector<std::string> &chars, size_t start, size_t end, std::vector<int> &out) const {
    std::vector<std::string> symbols(chars.begin() + start, chars.begin() + end);
    const size_t n = symbols.size();
    std::vector<size_t> prev(n), next(n);
    std::vector<bool> alive(n, true);
    using Entry = std::tuple<size_t, size_t, size_t>; // rank, original left offset, right offset
    std::priority_queue<Entry, std::vector<Entry>, std::greater<Entry>> queue;
    auto push = [&](size_t i) {
      if (i >= n || !alive[i] || next[i] >= n) return;
      auto r = ranks_.find({symbols[i], symbols[next[i]]});
      if (r != ranks_.end()) queue.emplace(r->second, i, next[i]);
    };
    for (size_t i = 0; i < n; ++i) { prev[i] = i ? i - 1 : n; next[i] = i + 1; }
    for (size_t i = 0; i < n; ++i) push(i);
    while (!queue.empty()) {
      auto [rank, i, j] = queue.top(); queue.pop();
      if (!alive[i] || !alive[j] || next[i] != j) continue;
      auto r = ranks_.find({symbols[i], symbols[j]});
      if (r == ranks_.end() || r->second != rank) continue;
      symbols[i] += symbols[j]; alive[j] = false; next[i] = next[j];
      if (next[j] < n) prev[next[j]] = i;
      push(prev[i]); push(i);
    }
    for (size_t i = 0; i < n; ++i) if (alive[i]) out.push_back(lookup(symbols[i]));
  }
  std::vector<std::string> tokens_;
  std::map<std::string, int> ids_;
  std::map<std::pair<std::string, std::string>, size_t> ranks_;
  int unknown_ = -1, bos_ = -1;
};
}  // namespace nova_lm
