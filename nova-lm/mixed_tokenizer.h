// Header-only tokenizers for Nova IME language models:
//  * CharOnly / MixedAsciiBpe: Supernova ASCII-identifier BPE + Unicode character
//    tokenizer (Nova v1's empty merges / [ CLS] sentinel select character lookup).
//  * ByteLevelBpe: GPT-2 style byte-level BPE (Qwen2.5/Qwen3/Qwen3.5/Llama-3.2/
//    SmolLM2), pre-tokenised like llama.cpp's "qwen2" pre-type, no <regex>.
//  * SentencePiece: Llama-2/MiniCPM style SPM (llama.cpp llm_tokenizer_spm).
// General kinds never throw from encode(); text is always treated literally
// (special/control tokens are not parsed out of user text).
#pragma once

#include <gguf.h>
#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <queue>
#include <unordered_map>
#include <unordered_set>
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

enum class TokenizerKind { CharOnly, MixedAsciiBpe, ByteLevelBpe, SentencePiece };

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
    std::string model;
    {
      int64_t k = gguf_find_key(g.get(), "tokenizer.ggml.model");
      if (k >= 0 && gguf_get_kv_type(g.get(), k) == GGUF_TYPE_STRING) model = gguf_get_val_str(g.get(), k);
      k = gguf_find_key(g.get(), "tokenizer.ggml.pre");
      if (k >= 0 && gguf_get_kv_type(g.get(), k) == GGUF_TYPE_STRING) pre_ = gguf_get_val_str(g.get(), k);
      k = gguf_find_key(g.get(), "tokenizer.ggml.add_space_prefix");
      if (k >= 0 && gguf_get_kv_type(g.get(), k) == GGUF_TYPE_BOOL) add_space_prefix_ = gguf_get_val_bool(g.get(), k);
    }
    std::vector<float> scores;
    std::vector<int32_t> types;
    auto numeric_array = [&](const char *key, gguf_type want, auto &out) {
      int64_t k = gguf_find_key(g.get(), key);
      if (k < 0 || gguf_get_kv_type(g.get(), k) != GGUF_TYPE_ARRAY || gguf_get_arr_type(g.get(), k) != want) return;
      using T = typename std::decay_t<decltype(out)>::value_type;
      const auto *data = static_cast<const T *>(gguf_get_arr_data(g.get(), k));
      out.assign(data, data + gguf_get_arr_n(g.get(), k));
    };
    numeric_array("tokenizer.ggml.scores", GGUF_TYPE_FLOAT32, scores);
    numeric_array("tokenizer.ggml.token_type", GGUF_TYPE_INT32, types);

    // Kind detection. Order matters; anything not recognised falls back to the
    // strict Nova behaviour (which still throws on invalid merges).
    const bool char_only = merges.empty() || (merges.size() == 1 && merges.front() == "[ CLS]");
    TokenizerKind detected = char_only ? TokenizerKind::CharOnly : TokenizerKind::MixedAsciiBpe;
    if (char_only) {
      if (model == "llama" && !scores.empty() &&
          std::find_if(tokens_.begin(), tokens_.end(), [](const std::string &t) {
            return t == "\xE2\x96\x81" || t == "<0xE4>";
          }) != tokens_.end())
        detected = TokenizerKind::SentencePiece;
    } else if (model == "gpt2" && looks_byte_level(tokens_)) {
      detected = TokenizerKind::ByteLevelBpe;
    }
    if (detected == TokenizerKind::ByteLevelBpe || detected == TokenizerKind::SentencePiece) {
      kind_ = detected;
      scores_ = std::move(scores);
      initialize_general(merges);
    } else {
      initialize(merges);
    }
    types_ = std::move(types);
    auto special = [&](const char *key, int fallback) {
      int64_t k = gguf_find_key(g.get(), key);
      if (k < 0) return fallback;
      int64_t id;
      if (gguf_get_kv_type(g.get(), k) == GGUF_TYPE_UINT32) id = gguf_get_val_u32(g.get(), k);
      else if (gguf_get_kv_type(g.get(), k) == GGUF_TYPE_INT32) id = gguf_get_val_i32(g.get(), k);
      else throw std::runtime_error("invalid special token metadata");
      if (id < 0 || static_cast<uint64_t>(id) >= tokens_.size()) throw std::runtime_error("special token ID outside vocabulary");
      return static_cast<int>(id);
    };
    unknown_ = special("tokenizer.ggml.unknown_token_id", unknown_);
    bos_ = special("tokenizer.ggml.bos_token_id", bos_);
    eos_ = special("tokenizer.ggml.eos_token_id", eos_);
  }

  MixedTokenizer(std::vector<std::string> tokens, const std::vector<std::string> &merges)
      : tokens_(std::move(tokens)) { initialize(merges); }

  const std::vector<std::string> &tokens() const { return tokens_; }
  int token_id(const std::string &token) const {
    auto it = ids_.find(token);
    return it == ids_.end() ? -1 : it->second;
  }
  int bos_token_id() const { return bos_; }
  // True only for the Nova mixed ASCII-identifier BPE kind (the filter's "mixed" flag).
  bool has_bpe() const { return kind_ == TokenizerKind::MixedAsciiBpe && !ranks_.empty(); }
  TokenizerKind kind() const { return kind_; }
  bool is_general_bpe() const {
    return kind_ == TokenizerKind::ByteLevelBpe || kind_ == TokenizerKind::SentencePiece;
  }
  int eos_token_id() const { return eos_; }
  int unknown_token_id() const { return unknown_; }
  // Token a context should start from; -1 when a Nova kind has none (callers throw).
  int root_token_id() const {
    if (is_general_bpe()) return bos_ >= 0 ? bos_ : eos_ >= 0 ? eos_ : 0;
    int cls = token_id("[CLS]"), bos = bos_, bos2 = token_id("[BOS]");
    if (kind_ == TokenizerKind::CharOnly) return cls >= 0 ? cls : bos >= 0 ? bos : bos2;
    return bos >= 0 ? bos : cls >= 0 ? cls : bos2;
  }
  // GGUF metadata (informational): tokenizer.ggml.pre, token_type of an id (-1 if unknown).
  const std::string &pre() const { return pre_; }
  int token_type(int id) const {
    return id >= 0 && static_cast<size_t>(id) < types_.size() ? types_[id] : -1;
  }

  std::vector<int> encode(const std::string &text) const {
    if (kind_ == TokenizerKind::ByteLevelBpe) return encode_byte_level(text);
    if (kind_ == TokenizerKind::SentencePiece) return encode_spm(text);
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
    kind_ = TokenizerKind::MixedAsciiBpe;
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
  int unknown_ = -1, bos_ = -1, eos_ = -1;
  TokenizerKind kind_ = TokenizerKind::CharOnly;
  std::string pre_;
  bool add_space_prefix_ = true;
  std::vector<float> scores_;
  std::vector<int32_t> types_;
  std::unordered_map<std::string, uint32_t> bpe_ranks_;  // "left right" (mapped unicode) -> rank
  // ---------------------------------------------------------------------------
  // General (llama.cpp-compatible) tokenizers.
  // ---------------------------------------------------------------------------
  // OpenAI GPT-2 bytes_to_unicode(): printable Latin-1 bytes map to themselves, the
  // other 68 bytes map to U+0100, U+0101, ... in ascending byte order.
  static const std::array<std::string, 256> &byte_unicode() {
    static const std::array<std::string, 256> table = [] {
      std::array<std::string, 256> t;
      uint32_t extra = 0;
      for (uint32_t b = 0; b < 256; ++b) {
        bool direct = (b >= 0x21 && b <= 0x7e) || (b >= 0xa1 && b <= 0xac) || (b >= 0xae && b <= 0xff);
        t[b] = utf8_encode(direct ? b : 0x100 + extra++);
      }
      return t;
    }();
    return table;
  }
  static std::string utf8_encode(uint32_t cp) {
    std::string r;
    if (cp < 0x80) r += static_cast<char>(cp);
    else if (cp < 0x800) { r += static_cast<char>(0xc0 | (cp >> 6)); r += static_cast<char>(0x80 | (cp & 0x3f)); }
    else if (cp < 0x10000) {
      r += static_cast<char>(0xe0 | (cp >> 12)); r += static_cast<char>(0x80 | ((cp >> 6) & 0x3f));
      r += static_cast<char>(0x80 | (cp & 0x3f));
    } else {
      r += static_cast<char>(0xf0 | (cp >> 18)); r += static_cast<char>(0x80 | ((cp >> 12) & 0x3f));
      r += static_cast<char>(0x80 | ((cp >> 6) & 0x3f)); r += static_cast<char>(0x80 | (cp & 0x3f));
    }
    return r;
  }
  static bool looks_byte_level(const std::vector<std::string> &tokens) {
    std::unordered_set<std::string> vocab(tokens.begin(), tokens.end());
    if (!vocab.count(byte_unicode()[0x20])) return false;  // "Ġ"
    size_t present = 0;
    for (const auto &c : byte_unicode()) present += vocab.count(c);
    return present >= 200;
  }

  // Unicode classes used by the hand-written Qwen2 pre-tokenizer. This is an
  // APPROXIMATION of \p{L}/\p{N}/\s (no Unicode tables): ASCII is exact; for
  // cp >= 0x80 everything counts as a letter except the listed punctuation/symbol/
  // emoji blocks ("other") and the listed digit and whitespace sets.
  static bool uni_space(uint32_t c) {
    return (c >= 9 && c <= 13) || c == ' ' || c == 0x85 || c == 0xa0 || c == 0x1680 ||
           (c >= 0x2000 && c <= 0x200a) || c == 0x2028 || c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000;
  }
  static bool uni_number(uint32_t c) {
    return (c >= '0' && c <= '9') || c == 0xb2 || c == 0xb3 || c == 0xb9 || (c >= 0x660 && c <= 0x669) ||
           (c >= 0xff10 && c <= 0xff19) || (c >= 0x2160 && c <= 0x2188) || (c >= 0x2460 && c <= 0x249b);
  }
  static bool uni_letter(uint32_t c) {
    if (c < 0x80) return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    if (c == kInvalidCp) return false;  // invalid-byte marker, see decode_lenient
    if (uni_space(c) || uni_number(c)) return false;
    if (c == 0xaa || c == 0xb5 || c == 0xba || (c >= 0x3005 && c <= 0x3007)) return true;
    if ((c >= 0x80 && c <= 0xbf) || c == 0xd7 || c == 0xf7 || (c >= 0x2000 && c <= 0x206f) ||
        (c >= 0x2190 && c <= 0x2bff) || (c >= 0x3000 && c <= 0x303f) || (c >= 0xfe30 && c <= 0xfe4f) ||
        (c >= 0xff00 && c <= 0xff0f) || (c >= 0xff1a && c <= 0xff20) || (c >= 0xff3b && c <= 0xff40) ||
        (c >= 0xff5b && c <= 0xff65) || (c >= 0x1f000 && c <= 0x1faff) || (c >= 0xfe00 && c <= 0xfe0f))
      return false;
    return true;
  }
  struct Cp { uint32_t cp; size_t pos, len; };
  static constexpr uint32_t kInvalidCp = 0x7fffffff;  // never a letter/number/space
  // Lenient decode: invalid bytes become single-byte "other" code points so that
  // encode() never throws and bytes are still mapped faithfully.
  static std::vector<Cp> decode_lenient(const std::string &s) {
    std::vector<Cp> out;
    for (size_t i = 0; i < s.size();) {
      const auto lead = static_cast<unsigned char>(s[i]);
      size_t n = lead < 0x80 ? 1 : lead >= 0xc2 && lead <= 0xdf ? 2 : lead >= 0xe0 && lead <= 0xef ? 3 :
                 lead >= 0xf0 && lead <= 0xf4 ? 4 : 0;
      bool ok = n && n <= s.size() - i;
      uint32_t cp = n == 1 ? lead : lead & (n == 2 ? 0x1f : n == 3 ? 0x0f : 0x07);
      for (size_t j = 1; ok && j < n; ++j) {
        auto b = static_cast<unsigned char>(s[i + j]);
        if ((b & 0xc0) != 0x80) ok = false; else cp = (cp << 6) | (b & 0x3f);
      }
      if (ok && ((n == 2 && cp < 0x80) || (n == 3 && cp < 0x800) || (n == 4 && cp < 0x10000) || cp > 0x10ffff ||
                 (cp >= 0xd800 && cp <= 0xdfff))) ok = false;
      if (!ok) { out.push_back({kInvalidCp, i, 1}); ++i; continue; }
      out.push_back({cp, i, n});
      i += n;
    }
    return out;
  }
  // Pre-tokenizer: the Qwen2 regex, alternatives tried in priority order at each
  // position with regex backtracking semantics:
  //   (?:'[sS]|'[tT]|'[rR][eE]|'[vV][eE]|'[mM]|'[lL][lL]|'[dD])|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}|
  //    ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
  // Returns [begin,end) ranges over code points.
  static std::vector<std::pair<size_t, size_t>> pretokenize_qwen2(const std::vector<Cp> &c) {
    const size_t n = c.size();
    auto L = [&](size_t i) { return i < n && uni_letter(c[i].cp); };
    auto N = [&](size_t i) { return i < n && uni_number(c[i].cp); };
    auto S = [&](size_t i) { return i < n && uni_space(c[i].cp); };
    auto NL = [&](size_t i) { return i < n && (c[i].cp == '\r' || c[i].cp == '\n'); };
    auto O = [&](size_t i) { return i < n && !uni_space(c[i].cp) && !uni_letter(c[i].cp) && !uni_number(c[i].cp); };
    auto lower = [&](size_t i) { return i < n ? (c[i].cp | 0x20) : 0u; };
    std::vector<std::pair<size_t, size_t>> out;
    for (size_t i = 0; i < n;) {
      size_t end = i;
      if (c[i].cp == '\'') {  // 1. contractions
        uint32_t a = lower(i + 1), b = lower(i + 2);
        if (a == 's' || a == 't' || a == 'm' || a == 'd') end = i + 2;
        else if ((a == 'r' && b == 'e') || (a == 'v' && b == 'e') || (a == 'l' && b == 'l')) end = i + 3;
      }
      if (end == i) {  // 2. optional non-letter prefix + letters
        size_t j = i;
        if (!L(j) && !NL(j) && !N(j) && j < n && L(j + 1)) ++j;
        if (L(j)) { while (L(j)) ++j; end = j; }
      }
      if (end == i && N(i)) end = i + 1;  // 3. single digit
      if (end == i) {  // 4. optional space + other-run + trailing newlines
        size_t j = i;
        if (c[j].cp == ' ' && O(j + 1)) ++j;
        if (O(j)) { while (O(j)) ++j; while (NL(j)) ++j; end = j; }
      }
      if (end == i && S(i)) {
        size_t run = i;
        while (S(run)) ++run;
        size_t last_nl = n;
        for (size_t j = i; j < run; ++j) if (NL(j)) last_nl = j;
        if (last_nl != n) end = last_nl + 1;                       // 5. \s*[\r\n]+
        else if (run == n) end = run;                              // 6. \s+(?!\S) at end of text
        else if (run - i > 1) end = run - 1;                       //    leave last space for next token
        else end = run;                                            // 7. \s+
      }
      if (end == i) end = i + 1;  // unreachable (every code point is L, N, space or other)
      out.emplace_back(i, end);
      i = end;
    }
    return out;
  }

  void initialize_general(const std::vector<std::string> &merges) {
    if (tokens_.empty() || tokens_.size() > static_cast<size_t>(std::numeric_limits<int>::max()))
      throw std::runtime_error("invalid tokenizer vocabulary size");
    // llama.cpp: empty token -> "[EMPTY_i]", duplicate token -> last id wins.
    for (size_t i = 0; i < tokens_.size(); ++i) {
      if (tokens_[i].empty()) tokens_[i] = "[EMPTY_" + std::to_string(i) + "]";
      ids_[tokens_[i]] = static_cast<int>(i);
    }
    unknown_ = token_id("<unk>");
    if (unknown_ < 0) unknown_ = token_id("[UNK]");
    bos_ = token_id("[BOS]");
    if (bos_ < 0) bos_ = token_id("[CLS]");
    if (kind_ == TokenizerKind::ByteLevelBpe) {
      bpe_ranks_.reserve(merges.size() * 2);
      for (size_t i = 0; i < merges.size(); ++i) {
        // A merge is "left right" in mapped-unicode form; the space byte is "Ġ",
        // so the only literal space separates the parts.
        size_t p = merges[i].find(' ', 1);
        if (p == std::string::npos || p == 0 || p + 1 >= merges[i].size()) continue;
        bpe_ranks_.emplace(merges[i], static_cast<uint32_t>(i));  // first duplicate wins
      }
    }
    scores_.resize(tokens_.size(), 0.0f);
  }
  void emit_unknown(std::vector<int> &out) const { if (unknown_ >= 0) out.push_back(unknown_); }

  std::vector<int> encode_byte_level(const std::string &text) const {
    std::vector<int> out;
    const auto cps = decode_lenient(text);
    const auto &map = byte_unicode();
    for (const auto &range : pretokenize_qwen2(cps)) {
      if (range.first == range.second) continue;
      const size_t b0 = cps[range.first].pos, b1 = cps[range.second - 1].pos + cps[range.second - 1].len;
      std::vector<std::string> sym;
      std::string word;
      for (size_t b = b0; b < b1; ++b) {
        sym.push_back(map[static_cast<unsigned char>(text[b])]);
        word += sym.back();
      }
      // llama.cpp: a pre-token that is itself a vocabulary entry is emitted whole.
      auto whole = ids_.find(word);
      if (whole != ids_.end()) { out.push_back(whole->second); continue; }
      bpe_merge(sym);
      for (const auto &s : sym) {
        if (s.empty()) continue;
        auto it = ids_.find(s);
        if (it != ids_.end()) { out.push_back(it->second); continue; }
        // Unmerged symbol absent from the vocabulary: per mapped byte, then unknown.
        for (const auto &ch : utf8_chars(s)) {
          auto c = ids_.find(ch);
          if (c != ids_.end()) out.push_back(c->second); else emit_unknown(out);
        }
      }
    }
    return out;
  }
  // Lowest-rank pair first, ties leftmost (llama.cpp llm_tokenizer_bpe_session).
  void bpe_merge(std::vector<std::string> &sym) const {
    const size_t n = sym.size();
    if (n < 2) return;
    std::vector<size_t> next(n), prev(n);
    std::vector<bool> alive(n, true);
    using Entry = std::tuple<uint32_t, size_t, size_t>;  // rank, left, right
    std::priority_queue<Entry, std::vector<Entry>, std::greater<Entry>> queue;
    auto rank = [&](size_t i, size_t j, uint32_t &r) {
      auto it = bpe_ranks_.find(sym[i] + " " + sym[j]);
      if (it == bpe_ranks_.end()) return false;
      r = it->second;
      return true;
    };
    auto push = [&](size_t i) {
      uint32_t r;
      if (i < n && alive[i] && next[i] < n && rank(i, next[i], r)) queue.emplace(r, i, next[i]);
    };
    for (size_t i = 0; i < n; ++i) { prev[i] = i ? i - 1 : n; next[i] = i + 1; }
    for (size_t i = 0; i < n; ++i) push(i);
    while (!queue.empty()) {
      auto [r0, i, j] = queue.top(); queue.pop();
      uint32_t r;
      if (!alive[i] || !alive[j] || next[i] != j || !rank(i, j, r) || r != r0) continue;
      sym[i] += sym[j]; sym[j].clear(); alive[j] = false; next[i] = next[j];
      if (next[j] < n) prev[next[j]] = i;
      push(prev[i]); push(i);
    }
    std::vector<std::string> merged;
    for (size_t i = 0; i < n; ++i) if (alive[i]) merged.push_back(std::move(sym[i]));
    sym = std::move(merged);
  }

  // llama.cpp llm_tokenizer_spm: highest-score adjacent pair whose concatenation is
  // a vocabulary token, ties leftmost; unmatched leftovers become <0xXX> byte tokens.
  std::vector<int> encode_spm(const std::string &raw) const {
    std::vector<int> out;
    if (raw.empty()) return out;
    std::string text;
    if (add_space_prefix_) text = "\xE2\x96\x81";
    for (char ch : raw) { if (ch == ' ') text += "\xE2\x96\x81"; else text += ch; }
    // Split by lead-byte length exactly like llama.cpp (never throws on bad UTF-8).
    static const uint8_t lookup[] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 3, 4};
    std::vector<std::string> sym;
    for (size_t i = 0; i < text.size();) {
      size_t len = std::min<size_t>(lookup[static_cast<unsigned char>(text[i]) >> 4], text.size() - i);
      sym.push_back(text.substr(i, len));
      i += len;
    }
    const size_t n = sym.size();
    std::vector<size_t> next(n), prev(n);
    std::vector<bool> alive(n, true);
    struct Bigram { float score; size_t left, right, size; };
    auto worse = [](const Bigram &a, const Bigram &b) {
      return a.score < b.score || (a.score == b.score && a.left > b.left);
    };
    std::priority_queue<Bigram, std::vector<Bigram>, decltype(worse)> queue(worse);
    auto add = [&](size_t l, size_t r) {
      if (l >= n || r >= n) return;
      auto it = ids_.find(sym[l] + sym[r]);
      if (it == ids_.end()) return;
      queue.push({scores_[it->second], l, r, sym[l].size() + sym[r].size()});
    };
    for (size_t i = 0; i < n; ++i) { prev[i] = i ? i - 1 : n; next[i] = i + 1 < n ? i + 1 : n; }
    for (size_t i = 1; i < n; ++i) add(i - 1, i);
    while (!queue.empty()) {
      Bigram b = queue.top(); queue.pop();
      if (!alive[b.left] || !alive[b.right] || next[b.left] != b.right ||
          sym[b.left].size() + sym[b.right].size() != b.size) continue;
      sym[b.left] += sym[b.right];
      alive[b.right] = false;
      next[b.left] = next[b.right];
      if (next[b.right] < n) prev[next[b.right]] = b.left;
      add(prev[b.left], b.left);
      add(b.left, next[b.left]);
    }
    static const char *hex = "0123456789ABCDEF";
    for (size_t i = 0; i < n; ++i) {
      if (!alive[i]) continue;
      auto it = ids_.find(sym[i]);
      if (it != ids_.end()) { out.push_back(it->second); continue; }
      for (unsigned char ch : sym[i]) {
        const char buf[7] = {'<', '0', 'x', hex[ch >> 4], hex[ch & 15], '>', 0};
        auto b = ids_.find(buf);
        if (b != ids_.end()) out.push_back(b->second); else emit_unknown(out);
      }
    }
    return out;
  }
};
}  // namespace nova_lm
