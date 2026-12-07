// No librime dependency. Uses exactly the helpers included by nova_lm.cc.
#include "tree_lm.h"
#include "nova_context_helpers.h"
#include <cmath>
#include <fstream>
#include <iostream>
#include <sstream>
#include <stdexcept>

using namespace nova_lm;
namespace h = nova_lm::context_helpers;

static int checks = 0;
static void check(bool ok, const std::string &what) {
  ++checks;
  if (!ok) throw std::runtime_error(what);
}
static std::u32string unicode(const std::string &s) {
  std::u32string out;
  for (const auto &c : utf8_chars(s)) {
    auto first = static_cast<unsigned char>(c[0]);
    char32_t cp = first & (c.size() == 1 ? 0x7f : c.size() == 2 ? 0x1f : c.size() == 3 ? 0xf : 7);
    for (size_t i = 1; i < c.size(); ++i) cp = (cp << 6) | (static_cast<unsigned char>(c[i]) & 63);
    out += cp;
  }
  return out;
}
static std::string unescape(const std::string &s) {
  std::string out;
  for (size_t i = 0; i < s.size(); ++i) {
    if (s[i] != '\\') out += s[i];
    else {
      char c = s.at(++i);
      out += c == 'n' ? '\n' : c == 'r' ? '\r' : c == 't' ? '\t' : c;
    }
  }
  return out;
}
struct Case {
  std::u32string text;
  std::vector<int> ids;
};
static std::vector<Case> goldens(const MixedTokenizer &tok, const std::string &path) {
  std::ifstream in(path);
  check(in.good(), "open Python goldens");
  std::vector<Case> cases;
  std::string line;
  while (std::getline(in, line)) {
    size_t tab = line.find('\t'), tab2 = line.find('\t', tab + 1);
    check(tab != std::string::npos && tab2 != std::string::npos, "golden TSV fields");
    Case c{unicode(unescape(line.substr(0, tab))), {}};
    std::istringstream ids(line.substr(tab + 1, tab2 - tab - 1));
    std::string part;
    while (std::getline(ids, part, ',')) c.ids.push_back(std::stoi(part));
    check(tok.encode(h::utf8(c.text)) == c.ids, "GGUF tokenizer == Python JSON tokenizer");
    auto pieces = h::candidate_tokens(tok, c.text);
    std::vector<int> actual;
    std::ostringstream spans;
    for (const auto &p : pieces) {
      actual.push_back(p.token);
      if (actual.size() > 1) spans << ',';
      spans << p.begin << ':' << p.end;
    }
    check(actual == c.ids, "candidate encoding parity");
    check(spans.str() == line.substr(tab2 + 1), "original Unicode character span parity");
    if (c.text.find_first_of(U"\t\r\n\u3000") == std::u32string::npos)
      check(h::context_tokens(tok, c.text, 256, 256) == c.ids, "context encoding parity");
    cases.push_back(std::move(c));
  }
  check(cases.size() >= 8, "all golden cases present");
  return cases;
}

static void history_tests(const MixedTokenizer &tok) {
  check(h::normalize_history(U" \t\n\u3000这个  CUDA\tkernel\n 的\r\n L2\u3000cache ") ==
        U"这个 CUDA kernel 的 L2 cache ", "normalize mixed history");
  check(h::normalize_history(U"前文\ufffc图片\x07控制\u200b零宽\ufeff词") ==
        U"前文 图片 控制零宽词", "sanitize surrounding attachments, controls, and zero-width marks");
  check(h::context_tokens(tok, U"onstexpr CUDA kernel 的性能", 180, 128, true) ==
        tok.encode("CUDA kernel 的性能"), "180-char surrounding window skips split leading ASCII identifier");
  check(h::normalize_history(U"git ") + U"rebase" == U"git rebase", "retain commit separator");
  check(h::normalize_history(U" \t这个 CUDA\nkernel \u3000L2", false) == U"这个CUDAkernelL2", "legacy strips whitespace");
  check(h::normalize_history(U" \t\r\n\u3000").empty(), "all whitespace history");
  check(h::trailing_history(U"一二 CUDA kernel 后", 9, true) == U"kernel 后", "window skips clipped ASCII word");
  check(h::trailing_history(U"abcde", 3, true).empty(), "omit overlong identifier");
  check(h::trailing_history(U"A B C D", 3, false) == U"BCD", "strip legacy spaces before window");
  check(h::context_tokens(tok, U"git rebase 后 CI 报 segfault", 64, 0).empty(), "zero token budget");
  check(h::context_tokens(tok, U"git rebase", 0, 128).empty(), "context disabled");
  check(h::context_tokens(tok, U"UDA kernel 后", 256, 128, true) == tok.encode("kernel 后"),
        "storage clipping does not expose a partial word at a large context window");
  std::u32string long_history(500, U'中');
  long_history += U" CUDA kernel 的 L2 cache 命中率太低";
  auto trimmed = h::context_tokens(tok, long_history, 64, 12);
  check(trimmed.size() <= 12 && !trimmed.empty(), "token budget enforced");
  // The retained result must be a suffix beginning at a Unicode/word boundary.
  bool found = false;
  for (size_t i = 0; i < long_history.size(); ++i)
    if (h::boundary(long_history, i) == i &&
        tok.encode(h::utf8(long_history.substr(i))) == trimmed) found = true;
  check(found, "token trimming never splits identifier");
  auto window = h::trailing_history(long_history, 27, true);
  check(h::utf8(window).find("UDA") != 0, "character window does not retain partial CUDA");
  MixedTokenizer legacy({"[UNK]", "[CLS]", "[BOS]", "a", "b"}, {"[ CLS]"});
  check(!legacy.has_bpe(), "Nova v1 sentinel selects character mode");
  check(h::root_token(legacy, false) == 1 && h::root_token(legacy, true) == 2, "architecture selects valid root");
  MixedTokenizer missing({"[UNK]", "a"}, {});
  bool threw = false;
  try { h::root_token(missing, true); } catch (const std::exception &) { threw = true; }
  check(threw, "missing root fails load safely");
  // Deliberately non-monotone BPE: a prefix's token must not become the
  // ancestor of a re-tokenized longer prefix.
  MixedTokenizer unstable({"[UNK]", "a", "b", "c", "ab", "bc"}, {"b c", "a b"});
  check(unstable.encode("ab") == std::vector<int>{4} &&
        unstable.encode("abc") == std::vector<int>({1, 5}), "BPE retokenization regression setup");
  check(!h::character_aligned(unstable, U"abc"), "merged English is not character aligned");
}

static float score_chain(TreeLM &lm, int root, const std::vector<h::Piece> &pieces,
                         const h::TokenPrefixes &prefixes) {
  float score = 0;
  for (const auto &p : pieces) {
    check(root >= 0, "valid prefix parent");
    float lp = lm.logp(root, p.token);
    check(std::isfinite(lp) && lp <= 0, "finite normalized token score");
    score += lp;
    root = prefixes.child(root, p.token);
    check(root >= 0, "cached token edge");
  }
  return score;
}
static void tree_tests(const MixedTokenizer &tok, const std::vector<Case> &cases,
                       const std::string &model, const std::string &backend) {
  TreeLM lm, sequential;
  check(lm.load(model, 2, 2048, backend, true, true), "load exported Llama with requested heads");
  check(sequential.load(model, 2, 2048, backend), "load sequential reference");
  check(lm.arch() == "llama" && !lm.has_ent() && !lm.has_seg(), "missing heads disabled");
  check(tok.has_bpe() && tok.bos_token_id() == 4, "real GGUF BPE and BOS metadata");
  int root = lm.add(-1, h::root_token(tok, true));
  check(root == 0, "empty history still has a valid root");
  auto history = h::context_tokens(tok, U"上次 git rebase 后 CI 报 segfault ", 64, 128);
  check(!history.empty(), "mixed committed context present");
  for (int token : history) {
    root = lm.add(root, token);
    check(root >= 0, "add committed context");
  }
  int context_size = lm.size();
  h::TokenPrefixes prefixes;
  for (const auto &c : cases) {
    // Populate short text prefixes too: extending an English word can change
    // previous merges, exactly as successive IME keystrokes do.
    for (size_t n = 1; n <= c.text.size(); ++n)
      check(prefixes.add(lm, root, h::candidate_tokens(tok, c.text.substr(0, n))) >= 0, "add mixed text prefix");
  }
  lm.flush();
  std::vector<float> pr;
  check(!lm.ent_probs({root}, &pr) && !lm.seg_probs({root}, &pr), "absent heads return false without crash");
  for (const auto &c : cases) {
    auto pieces = h::candidate_tokens(tok, c.text);
    float actual = score_chain(lm, root, pieces, prefixes);
    sequential.truncate(0);
    int parent = sequential.add(-1, h::root_token(tok, true));
    for (int token : history) parent = sequential.add(parent, token);
    std::vector<int> parents;
    for (const auto &p : pieces) {
      parents.push_back(parent);
      parent = sequential.add(parent, p.token);
      check(parent >= 0, "sequential chain capacity");
    }
    sequential.flush();
    float expected = 0;
    for (size_t i = 0; i < pieces.size(); ++i) expected += sequential.logp(parents[i], pieces[i].token);
    check(std::abs(actual - expected) < 0.005f, "branched cached scores == independent full chain");
  }
  int size = lm.size();
  check(prefixes.add(lm, root, h::candidate_tokens(tok, cases.front().text)) >= 0 &&
        lm.size() == size, "repeat candidate reuses KV cells");
  lm.truncate(context_size);
  prefixes.clear();
  check(prefixes.child(root, cases.front().ids.front()) < 0, "truncate clears stale token edges");
  check(prefixes.add(lm, root, h::candidate_tokens(tok, cases.front().text)) > root, "rebuild after tree reset");
  lm.flush();
  check(std::isfinite(score_chain(lm, root, h::candidate_tokens(tok, cases.front().text), prefixes)), "score rebuilt tree");
  TreeLM small;
  check(small.load(model, 1, 2, backend), "load capacity fixture");
  int small_root = small.add(-1, h::root_token(tok, true));
  prefixes.clear();
  check(prefixes.add(small, small_root, h::candidate_tokens(tok, U"这个 CUDA")) < 0, "tree full reports failure");
}

int main(int argc, char **argv) {
  try {
    if (argc < 3 || argc > 4) throw std::runtime_error("usage: test_context_integration tiny-llama.gguf tokenizer-goldens.tsv [backend-dir]");
    MixedTokenizer tok(argv[1]);
    history_tests(tok);
    auto cases = goldens(tok, argv[2]);
    tree_tests(tok, cases, argv[1], argc == 4 ? argv[3] : "");
    std::cout << "PASS: " << checks << " checks; whitespace, context, Python tokenizer parity, mixed prefix scoring, absent heads\n";
    return 0;
  } catch (const std::exception &e) {
    std::cerr << "FAIL after " << checks << " checks: " << e.what() << '\n';
    return 1;
  }
}
