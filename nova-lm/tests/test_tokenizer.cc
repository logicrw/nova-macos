#include "mixed_tokenizer.h"

#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

using nova_lm::MixedTokenizer;
using nova_lm::TokenizerKind;

static int checks = 0;

static void expect(bool cond, const std::string &msg) {
  ++checks;
  if (!cond) {
    fprintf(stderr, "FAIL: %s\n", msg.c_str());
    std::exit(1);
  }
}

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

static std::vector<int> parse_ids(const std::string &s) {
  std::vector<int> out;
  if (s.empty()) return out;
  std::stringstream ss(s);
  std::string item;
  while (std::getline(ss, item, ',')) out.push_back(std::stoi(item));
  return out;
}

static std::string fmt_ids(const std::vector<int> &v) {
  std::string s;
  for (size_t i = 0; i < v.size(); ++i) {
    if (i) s += ',';
    s += std::to_string(v[i]);
  }
  return s;
}

static void check_golden(const std::string &gguf, const std::string &golden_tsv, TokenizerKind want_kind) {
  MixedTokenizer tok(gguf);
  expect(tok.kind() == want_kind, gguf + ": wrong TokenizerKind");
  expect(tok.is_general_bpe(), gguf + ": expected is_general_bpe()==true");
  expect(!tok.has_bpe(), gguf + ": expected has_bpe()==false for general tokenizer");
  expect(tok.root_token_id() >= 0 && tok.root_token_id() < (int)tok.tokens().size(), gguf + ": valid root_token_id");
  expect(tok.eos_token_id() >= 0, gguf + ": valid eos_token_id");

  std::ifstream in(golden_tsv);
  expect(in.good(), "open " + golden_tsv);
  std::string line;
  int row = 0;
  while (std::getline(in, line)) {
    size_t tab = line.find('\t');
    expect(tab != std::string::npos, golden_tsv + " row " + std::to_string(row));
    std::string text = unescape(line.substr(0, tab));
    auto want = parse_ids(line.substr(tab + 1));
    auto got = tok.encode(text);
    expect(got == want, gguf + " row " + std::to_string(row) + " (" + line.substr(0, tab) +
                           ") got=[" + fmt_ids(got) + "] want=[" + fmt_ids(want) + "]");
    ++row;
  }
  expect(row >= 10, golden_tsv + ": expected >=10 golden rows");
}

int main(int argc, char **argv) {
  if (argc < 5) {
    fprintf(stderr, "usage: %s bytebpe.gguf bytebpe.tsv spm.gguf spm.tsv\n", argv[0]);
    return 2;
  }
  check_golden(argv[1], argv[2], TokenizerKind::ByteLevelBpe);
  check_golden(argv[3], argv[4], TokenizerKind::SentencePiece);

  // Legacy CharOnly & MixedAsciiBpe kinds still work as before.
  MixedTokenizer char_tok({"[PAD]", "[UNK]", "[CLS]", "我", "们"}, {});
  expect(char_tok.kind() == TokenizerKind::CharOnly, "CharOnly kind");
  expect(!char_tok.is_general_bpe(), "CharOnly !is_general_bpe");
  expect(!char_tok.has_bpe(), "CharOnly !has_bpe");
  expect(char_tok.root_token_id() == 2, "CharOnly root [CLS]");

  MixedTokenizer mixed_tok({"[PAD]", "[UNK]", "[CLS]", "[BOS]", "a", "b", "ab", "我"}, {"a b"});
  expect(mixed_tok.kind() == TokenizerKind::MixedAsciiBpe, "MixedAsciiBpe kind");
  expect(!mixed_tok.is_general_bpe(), "MixedAsciiBpe !is_general_bpe");
  expect(mixed_tok.has_bpe(), "MixedAsciiBpe has_bpe");
  expect(mixed_tok.root_token_id() == 3, "MixedAsciiBpe root [BOS]");

  printf("PASS: %d tokenizer checks (ByteLevelBpe, SentencePiece, CharOnly, MixedAsciiBpe)\n", checks);
  return 0;
}
