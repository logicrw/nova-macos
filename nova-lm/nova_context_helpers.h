// Shared by the Rime filter and the standalone integration test.
#pragma once

#include "mixed_tokenizer.h"
#include <algorithm>
#include <map>
#include <string>
#include <vector>

namespace nova_lm::context_helpers {

inline std::string utf8(const std::u32string &s) {
  std::string out;
  for (char32_t c : s) {
    if (c < 0x80) out += static_cast<char>(c);
    else {
      if (c >= 0x10000) out += static_cast<char>(0xf0 | (c >> 18));
      else if (c >= 0x800) out += static_cast<char>(0xe0 | (c >> 12));
      else out += static_cast<char>(0xc0 | (c >> 6));
      if (c >= 0x10000) out += static_cast<char>(0x80 | ((c >> 12) & 63));
      if (c >= 0x800) out += static_cast<char>(0x80 | ((c >> 6) & 63));
      out += static_cast<char>(0x80 | (c & 63));
    }
  }
  return out;
}

inline bool ascii_word(char32_t c) {
  return (c >= U'A' && c <= U'Z') || (c >= U'a' && c <= U'z') ||
         (c >= U'0' && c <= U'9') || c == U'_';
}
inline bool horizontal(char32_t c) { return c == U' ' || c == U'\t' || c == U'\u3000'; }
inline bool whitespace(char32_t c) { return horizontal(c) || c == U'\r' || c == U'\n'; }

// Keep a trailing separator: commits can arrive separately as "git ", "rebase".
// Also sanitize editor object-replacement (U+FFFC), C0 controls, and zero-width marks from surrounding text.
inline std::u32string normalize_history(const std::u32string &s, bool mixed = true) {
  std::u32string out;
  for (char32_t c : s) {
    if (whitespace(c) || c == U'\ufffc' || c < 0x20) {
      if (mixed && !out.empty() && out.back() != U' ') out += U' ';
    } else if (c == U'\u200b' || c == U'\u200c' || c == U'\u200d' || c == U'\ufeff') {
      continue;
    } else out += c;
  }
  return out;
}

// Advance past a clipped identifier, then leading whitespace. A word longer
// than the window is omitted rather than presented to BPE as a different word.
inline size_t boundary(const std::u32string &s, size_t from) {
  if (from && from < s.size() && ascii_word(s[from - 1]) && ascii_word(s[from]))
    while (from < s.size() && ascii_word(s[from])) ++from;
  while (from < s.size() && whitespace(s[from])) ++from;
  return from;
}
inline std::u32string trailing_history(const std::u32string &s, size_t chars, bool mixed) {
  auto text = normalize_history(s, mixed);
  size_t from = text.size() > chars ? text.size() - chars : 0;
  if (mixed) from = boundary(text, from);
  return text.substr(from);
}

inline std::vector<int> context_tokens(const MixedTokenizer &tok, const std::u32string &history,
                                       size_t chars, size_t max_tokens, bool clipped_word = false) {
  size_t from_word = 0;
  if (clipped_word)
    while (from_word < history.size() && ascii_word(history[from_word])) ++from_word;
  auto text = trailing_history(history.substr(from_word), chars, true);
  auto ids = tok.encode(utf8(text));
  // Re-encode after moving the character boundary. Cutting token IDs could
  // leave the final pieces of an ASCII identifier at the beginning of context.
  size_t from = 0;
  while (ids.size() > max_tokens) {
    from = boundary(text, from + 1);
    ids = tok.encode(utf8(text.substr(from)));
  }
  return ids;
}

inline int root_token(const MixedTokenizer &tok, bool llama) {
  int id = llama ? tok.bos_token_id() : tok.token_id("[CLS]");
  if (id < 0 && llama) id = tok.token_id("[CLS]");
  if (id < 0 && llama) id = tok.token_id("[BOS]");
  if (id < 0 || id >= static_cast<int>(tok.tokens().size()))
    throw std::runtime_error("model has no valid root token");
  return id;
}

struct Piece {
  int token;
  size_t begin, end;  // Unicode offsets in the original candidate, never BPE offsets
};

// Same pre-token boundaries as MixedTokenizer, retaining character positions
// for unseen-Han / reading penalties and Rime's character-indexed blocks.
inline std::vector<Piece> candidate_tokens(const MixedTokenizer &tok, const std::u32string &s) {
  std::vector<Piece> pieces;
  for (size_t from = 0, end; from < s.size(); from = end) {
    end = from + 1;
    if (ascii_word(s[from])) while (end < s.size() && ascii_word(s[end])) ++end;
    else if (horizontal(s[from])) while (end < s.size() && horizontal(s[end])) ++end;
    else if (s[from] == U'\r' && end < s.size() && s[end] == U'\n') ++end;
    auto ids = tok.encode(utf8(s.substr(from, end - from)));
    size_t at = from;
    for (int id : ids) {
      const auto &spelling = tok.tokens()[id];
      bool ascii_token = std::all_of(spelling.begin(), spelling.end(),
          [](unsigned char c) { return ascii_word(c); });
      size_t next = ascii_word(s[from]) ? at + (ascii_token ? spelling.size() : 1) : end;
      pieces.push_back({id, at, next});
      at = next;
    }
  }
  return pieces;
}
inline bool character_aligned(const MixedTokenizer &tok, const std::u32string &s) {
  auto pieces = candidate_tokens(tok, s);
  return pieces.size() == s.size() && std::all_of(pieces.begin(), pieces.end(),
      [](const Piece &p) { return p.end == p.begin + 1; });
}

// Text prefixes are not token prefixes: encode("ab") may be [ab] while
// encode("abc") is [a, bc]. Share KV cells by (parent node, token ID) instead.
class TokenPrefixes {
 public:
  void clear() { edges_.clear(); }
  template<class LM>
  int add(LM &lm, int parent, const std::vector<Piece> &pieces) {
    for (const auto &p : pieces) {
      auto key = std::make_pair(parent, p.token);
      auto it = edges_.find(key);
      if (it != edges_.end()) parent = it->second;
      else {
        int id = lm.add(parent, p.token);
        if (id < 0) return -1;
        edges_.emplace(key, id);
        parent = id;
      }
    }
    return parent;
  }
  int child(int parent, int token) const {
    auto it = edges_.find({parent, token});
    return it == edges_.end() ? -1 : it->second;
  }
 private:
  std::map<std::pair<int, int>, int> edges_;
};
}  // namespace nova_lm::context_helpers
