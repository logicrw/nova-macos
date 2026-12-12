// nova_lm_filter: GPT-2 decides which blocks of the nova tree are orange and what their first
// alternative is.
//
// Runs after lua_filter@*nova_sentences, which writes the tree (property nova_tree, one block per
// line, format in nova_sentences.lua) and yields the decoder's sentence first, then up to five
// more whole sentences. This filter scores, with GPT-2 and the last committed characters as left
// context:
//   - the first `sentences` of those sentences, and
//   - `beam` sentences from a GPT-2 beam search that picks, at every syllable, any single
//     character with that 2-key code (from charmap). The beam ignores the decoder's word
//     segmentation, so it finds 太长 where the decoder only has the word 台长.
// A softmax over the sentence scores gives every block the share of sentences that agree with it
// (他/她/它, 的/地/得, 其他/其它 count as the same text). A block whose share is below `tau` is
// orange ("u" flag); the best other text at its place becomes its first overview alternative.
// Evaluation over 26 domains (top5 + beam5, tau 0.075): 90% of orange blocks are wrong, 73% of
// wrong blocks are orange, and for 71% of wrong blocks the first alternative is right.
//
// The tree of scored prefixes lives in a KV cache (tree_lm.h), so each keystroke runs only the
// prefixes it adds. The context is run once, when text is committed.
//
// With `repick` on, a block GPT-2 would write differently takes that text: the first candidate and the
// tree change, and the decoder's text becomes the alternative. On the character-level path (Nova-1, Lite)
// the highest-scoring whole sentence of the same length is the writing every block takes (repick_tau
// is then used only by the reranker's Stage-1 reference sentence). On eval0 (1435 sentences) this takes sentences right typed through
// from 81.25% to 83.48%, and key by key from 78.75% to 80.42%. The sentence's last block, when it is a
// real lexicon word, still stays against an out-of-lexicon rewriting (the beam can stitch scatter such as
// 鬼当 before 按钮 is typed) unless the model is nearly sure: its share is below `tail_release_conf`
// (0.02) and the rewriting's share above `tail_release_alt` (0.85); 归档 after 把 (0.058 against 0.713)
// stays. 的/地/得 keep the decision below, frozen blocks stay unless NOVA_REPICK_FROZEN. Blocks nova_sentences froze (s flag) and blocks the
// user chose stay as they are, and so do blocks whose text the user picked before (w flag, nova_picked.lua:
// nova-macos#19) and blocks with an abbreviated syllable (full-pinyin `nh`, see
// kWildcard); they are still marked orange and keep GPT-2's alternative. Off unless nova_lm/repick is set; nova.schema.yaml turns it on.
// Typed key by key over the same 26 domains
// (repick_tau 0.2): whole sentences right 57.4% -> 77.3%, 1387 sentences fixed and 96 broken of
// 6486; the last two characters change half as often while typing; p99 per key 11.5 -> 11.7 ms.
// What is still wrong is then rarely orange (73.7% -> 8.5% of wrong blocks at tau 0.075): sentences
// that are wrong with no orange on a wrong block go from 9.9% to 20.0%. A simulated user fixing
// 541 sentences with the real keys presses 1134 -> 870 keys.
//
// The model is uer's GPT-2 trained further on Nova's text (README). Typed key by key over the 26
// domains with repick on, it takes whole sentences right 77.9% -> 80.5%. A beam of 20 instead of 5
// then gives 82.2% (150 sentences fixed, 43 broken of 6486), 88% instead of 80% of orange blocks
// wrong, and the same per-key time (541 sentences, p99 4.4 ms). At 40 the prefix tree comes close to
// its 2048 nodes; a full tree starts its prefixes over, and if they still do not fit, that key is
// not scored.
//
// A key that leaves the input as it was (a pick, or Up/Down) makes nova_sentences decode what
// follows the picked word again, and that can lose a word that was right (范围|跟 -> 范伟|根 with
// a user dictionary). The sentence of the last key, with the chosen blocks written in, joins the
// scored sentences on such a key, so GPT-2 decides between the old text and the new decode. Not
// after [ or ] (nova_redecode): there the user asked for the old characters to go.
//
// 的/地/得 typed `de` count as one text for the shares, so the decoder's choice among them used to
// stand: it has 得 right 71.9% of the time and almost never writes 地 (2655 places of the 6486 eval
// sentences). With repick on, while such a syllable is one of the last three, the sentence is also
// scored with each of the other two there, and the best one is shown when it beats the decoder's:
// by any margin toward 地 or 得, by more than 2 nats toward 的. GPT-2 learnt from web text, which
// writes 的 for all three, so a small lead for 的 over the decoder's 得 is that habit, not grammar
// (5 of 7 such places wrong by the standard usage, 19 of 19 right above 2 nats), and a small lead for
// 地 or 得 over 的 goes against the habit (17 of 20 right under 0.5 nats). Two characters after the place are
// enough: 97.1% of places right by the set's labels (decoder 94.8%; 的 98.2, 地 64.9, 得 89.9), the
// same with six. Of the 32 changes against a label, 24 are the set writing 的 for 地/得.
// A `de` that is the last syllable stays out of 地/得: they attach to the word after them, and of
// the 5 sentences ending so in the replay, 4 were wrong.
// Further back the character of the last key stays, so text the user has typed past does not
// change (and a pick, which decodes what follows it again, cannot turn a 的 that was right into 得).
// Typing the 6486 sentences key by key: 得 right at 73.9 -> 79.4% of its places, 的 97.6 -> 97.8%;
// 39 sentences fixed and 22 broken by the set's labels, 14 of the 22 being the set writing 的 where
// the standard usage is 地/得; a 的/地/得 more than three characters back changed 61 -> 1 times.
// With the particle 地 typed `de` (41 sentences, the set types it `di`): 9.5 -> 64.3% of 42 places.
// Per-key time unchanged (541 sentences, mean 5.1 ms, p99 11.3 ms either way).
//
// Schema options (all under nova_lm/): enabled, model (GGUF, relative to the user or shared data
// directory), charmap (`code \t chars` per line), rare (`rare_share \t x` first, then
// `code \t character \t share` per reading, see score()), reading_weight, tau, sentences, beam,
// threads, context, drop_orange_context, repick, repick_tau, tail_release_conf, tail_release_alt, entity, entity_threshold, debug.
// With debug on, property nova_lm holds the time this filter took and every block's share, and
// a test can set property nova_lm_history to replace the committed text ("-" for none); the
// environment then overrides the schema: NOVA_REPICK=<repick_tau> turns repick on,
// NOVA_REPICK_FROZEN=1 lets it change frozen blocks too, NOVA_READING=<reading_weight>, and
// NOVA_TAIL_RELEASE=<tail_release_conf>[,<tail_release_alt>], NOVA_DE_MARGIN=<toward 地/得>[,<toward 的>] (negative leaves 的/地/得 alone), NOVA_ENTITY=<entity_threshold>
// turns entity on (NOVA_ENT_DUMP=<file> appends the head's probabilities per final first choice).
//
// Entity (off by default; needs a model with the entity head, else it stays off): person and place names as one
// block. A small head in the GGUF (nova.ent.*, f32) tags every character of the final first choice O/B-PER/I-PER/
// B-LOC/I-LOC from the residual stream after nova.ent.layer blocks, LayerNorm without parameters, of the character
// and the next two (see TreeLM::ent_probs). A name is 2..6 characters whose tags are B then I of one kind and whose
// least probability is >= entity_threshold. After repick and before the orange marks, the blocks it crosses are cut
// at its ends on syllable boundaries and the blocks inside are joined (text unchanged, mark '&'; debug line
// ents=<joined>/<cut>, <cut> always 0 now). A name inside one block is not cut out of it: in eval0-3 that broke as many
// right words (中美洲, 惠灵顿, 拉脱维亚) as it fixed. A name is left alone when it touches a chosen, focused, aux, abbreviated
// or typo block, or a boundary nova_sentences took from nova_bounds, or when joining would stop a frozen block from
// being frozen on the next key (it takes the largest age and share of the pieces, at least age 2 over frozen ones),
// or would freeze text of the last decoder word, which nova_sentences keeps open while it may still change.
// The head needs the state of the whole first choice, so its last character is run through the model once per key.
// Creating nova_lm/debug.on in the user data directory turns on nova_lm/debug.log (see log_line).

#include <rime/candidate.h>
#include <rime/common.h>
#include <rime/composition.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/deployer.h>
#include <rime/engine.h>
#include <rime/filter.h>
#include <rime/registry.h>
#include <rime/schema.h>
#include <rime/service.h>
#include <rime/translation.h>
#include <rime_api.h>

#ifndef _WIN32
#include <dlfcn.h>
#endif
#ifdef __APPLE__
#include <sys/sysctl.h>
#endif
#include <sys/stat.h>

#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <fstream>
#include <functional>
#include <mutex>
#include <set>
#include <sstream>
#include <thread>
#include <unordered_map>

#include "tree_lm.h"
#include "mixed_tokenizer.h"
#include "nova_context_helpers.h"

namespace nova_lm {

using std::string;
using std::u32string;
using std::vector;

// UTF-8 ---------------------------------------------------------------------

static u32string decode(const string &s) {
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

static string encode(const u32string &s) {
  string out;
  for (char32_t c : s) {
    if (c < 0x80) {
      out += (char)c;
    } else if (c < 0x800) {
      out += (char)(0xc0 | (c >> 6));
      out += (char)(0x80 | (c & 0x3f));
    } else if (c < 0x10000) {
      out += (char)(0xe0 | (c >> 12));
      out += (char)(0x80 | ((c >> 6) & 0x3f));
      out += (char)(0x80 | (c & 0x3f));
    } else {
      out += (char)(0xf0 | (c >> 18));
      out += (char)(0x80 | ((c >> 12) & 0x3f));
      out += (char)(0x80 | ((c >> 6) & 0x3f));
      out += (char)(0x80 | (c & 0x3f));
    }
  }
  return out;
}

// Same classes as the evaluation: 他/她/它, 的/地/得, 其他/其它.
static u32string norm(u32string s) {
  for (auto &c : s) {
    if (c == U'她' || c == U'它') c = U'他';
    else if (c == U'地' || c == U'得') c = U'的';
  }
  return s;  // 其它 becomes 其他 through 它
}

static const char32_t kDe[] = {U'的', U'地', U'得'};
static bool is_de(char32_t c) { return c == U'的' || c == U'地' || c == U'得'; }

static vector<string> split(const string &s, char sep) {
  vector<string> out;
  size_t from = 0;
  for (size_t at; (at = s.find(sep, from)) != string::npos; from = at + 1) out.push_back(s.substr(from, at - from));
  out.push_back(s.substr(from));
  return out;
}

// Wildcard of an abbreviated syllable in full-pinyin mode (nova_quanpin.lua): the initial's key and
// this letter, `nVhV` for 你好 typed nh. It is two characters like a full syllable and takes no aux
// letters. No character, rare reading or 的/地/得 key is spelled so: `allowed` has no such code and
// is_rare, reading_lp and the `de` check find nothing. A block with such a syllable is never re-picked
// (Block::abbr): repick_tau was set on candidates that share one code, where GPT-2's probability
// concentrates; for an abbreviation the candidates are different words, the mass is spread, conf is
// almost always under tau, and GPT-2 would override the dictionary's and the user's first choice.
static constexpr char kWildcard = 'V';

// Syllables of a block key, as nova_sentences.lua cuts them: two lowercase letters, then up to two
// uppercase aux letters, or a lowercase letter and the wildcard. Returns the 2-letter codes, or
// nothing if the key does not parse.
static vector<string> codes_of(const string &key) {
  vector<string> out;
  for (size_t i = 0; i < key.size();) {
    if (i + 1 >= key.size() || !islower(key[i])) return {};
    if (key[i + 1] == kWildcard) {
      out.push_back(key.substr(i, 2));
      i += 2;
      continue;
    }
    if (!islower(key[i + 1])) return {};
    out.push_back(key.substr(i, 2));
    i += 2;
    for (int k = 0; k < 2 && i < key.size() && isupper(key[i]); k++) i++;
  }
  return out;
}

// Length in bytes of every syllable of a block key (two letters, its aux letters or the wildcard), or nothing if
// the key does not parse. codes_of() cuts the same way.
static vector<size_t> syllable_lens(const string &key) {
  vector<size_t> out;
  for (size_t i = 0; i < key.size();) {
    if (i + 1 >= key.size() || !islower(key[i])) return {};
    size_t n = 2;
    if (key[i + 1] != kWildcard) {
      if (!islower(key[i + 1])) return {};
      for (; n < 4 && i + n < key.size() && isupper(key[i + n]); n++) {}
    }
    out.push_back(n);
    i += n;
  }
  return out;
}

// Model shared by all sessions --------------------------------------------

struct Model {
  explicit Model(const string &path) : tok(path), mixed_bpe(tok.kind() == TokenizerKind::MixedAsciiBpe) {}
  MixedTokenizer tok;
  bool mixed_bpe;  // Supernova-style character + ASCII-identifier BPE (mode A, token spans follow characters)
  // Mode B ("sentence rerank" or Native BPE Lexicon-Guided Beam Search v3): a general byte-level BPE / SentencePiece
  // tokenizer (Qwen, MiniCPM, Llama 3.2 ...) or the hybrid qwen35 architecture. Dense general BPE models with charmap
  // & lexicon loaded run full syllable-synchronous multi-token BPE beam search (`bpe_v3 = true`, zero Stage-1 needed).
  bool general = false;
  bool bpe_v3 = false;
  TreeLM lm;
  // Hybrid models keep no tree: flushing there would have nothing to run.
  void flush() {
    if (!lm.is_hybrid()) lm.flush();
  }
  std::unordered_map<char32_t, int> vocab;  // single-character tokens
  std::unordered_map<string, int> pinyin_tok;  // optional [PY_xx] / [PY_a..z] tokens for pinyin-conditioned Stage-1
  int cls = 101, unk = 100;
  std::unordered_map<string, vector<std::pair<int, char32_t>>> allowed;  // code -> (token, char)
  std::unordered_map<string, u32string> rare;  // code -> characters for which it is a rare reading, see score()
  bool is_rare(const string &key, char32_t c) const {
    auto it = rare.find(key.substr(0, 2));
    return it != rare.end() && it->second.find(c) != u32string::npos;
  }
  // code + character -> ln of the reading's share of the character, for characters with several
  // readings (nova_rare.txt); absent means one reading, 0.
  std::unordered_map<string, float> reading;
  float reading_lp(const string &key, char32_t c) const {
    if (reading.empty()) return 0.f;
    auto it = reading.find(key.substr(0, 2) + encode(u32string(1, c)));
    return it == reading.end() ? 0.f : it->second;
  }
  // Word counts of nova_lexicon.txt (`#total \t n` first, then `word \t count`), the list nova_sentences.lua cuts long
  // decoder words with. Here it re-cuts blocks whose text GPT-2 changed, see resegment(). Empty without the file.
  std::unordered_map<u32string, uint32_t> lexicon;
  double lexicon_log_total = 0;
  // Valid 2-byte-per-char ZRM readings for polyphone words in nova_lexicon.txt (nova_word_readings.txt).
  // Prevents GPT-2 from assembling high-frequency words using an unrelated reading of a polyphone character
  // (e.g. 六级 from luji via 六=lù in 六安).
  std::unordered_map<u32string, vector<string>> word_readings;
  std::unordered_set<char32_t> polyphone_chars;
  // `(2-byte code) + utf8(char)` pairs attested inside multi-char words of `nova_word_readings.txt` (e.g. 会计=kyji,
  // 银行=ynhg, 目的=mudi, 了解=lcjx, 成都=igdu, 给予=jiyu, 大夫=dlfu, 不得了=budelc): exempt from single-char rare block.
  std::unordered_set<string> wr_pairs;
  bool is_wr_attested(const string &key, char32_t c) const {
    return key.size() >= 2 && wr_pairs.count(key.substr(0, 2) + encode(u32string(1, c))) > 0;
  }
  struct BpeTokOpt {
    int tid;
    u32string text;
    float rd_lp;
  };
  struct BpeLexJump {
    u32string text;
    vector<int> tids;
    float lex_lp;
  };
  std::unordered_map<string, vector<BpeTokOpt>> zrm_to_toks;
  std::unordered_map<string, vector<BpeLexJump>> zrm_to_lex_jumps;
  // ZRM code sequence (2..12 chars) -> top-5 `(log_prob, word)` from `nova_lexicon.txt` for Stage-2 pool expansion.
  std::unordered_map<string, vector<std::pair<float, u32string>>> code_lex;
  // Precomputed `\n` prefix tokens and clause-ending punctuation/EOS token IDs for Mode-B Stage-2 rerankers.
  vector<int> nl_toks;
  vector<int> punct_ids;
  // Optional pause-time character-LM co-scorer (`co_char.gguf` alongside reranker `model.gguf`).
  std::shared_ptr<Model> co_char;
  const void *owner = nullptr;  // filter whose tree is in the KV cache
};

static std::mutex g_mutex;
static std::shared_ptr<Model> g_model;
static std::atomic<bool> g_loading{false};
static string g_loaded_from;

// Optional Stage-2 reranker model (loaded independently so it never blocks Stage-1 typing).
static std::mutex g_rr_mutex;
static std::shared_ptr<Model> g_reranker;
static std::atomic<bool> g_rr_loading{false};
static string g_rr_loaded_from;
static bool g_rr_loaded_gpu = true;

// Debug log: <user data dir>/nova_lm/debug.log, written only while nova_lm/debug.on exists, so it
// can be switched on and off without redeploying. It holds what is typed (committed text, the
// sentence being composed, every block's share), so it stays off by default. Kept under 4 MB:
// the old log moves to debug.log.1.
static std::mutex g_log_mutex;

static string log_dir() {
  return (rime::Service::instance().deployer().user_data_dir / "nova_lm").string();
}

static bool log_on() {
  struct stat st;
  return ::stat((log_dir() + "/debug.on").c_str(), &st) == 0;
}

static void log_line(const string &line) {
  if (!log_on()) return;
  std::lock_guard<std::mutex> lock(g_log_mutex);
  string path = log_dir() + "/debug.log";
  struct stat st;
  if (::stat(path.c_str(), &st) == 0 && st.st_size > (4 << 20)) {
    // Windows' rename fails when debug.log.1 exists (and then never rotates again): remove it first.
    std::error_code ec;
    std::filesystem::remove(path + ".1", ec);
    std::filesystem::rename(path, path + ".1", ec);
  }
  std::ofstream out(path, std::ios::app);
  if (!out) return;
  auto now = std::chrono::system_clock::now();
  std::time_t t = std::chrono::system_clock::to_time_t(now);
  int ms = (int)(std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()).count() % 1000);
  char stamp[32];
  std::strftime(stamp, sizeof stamp, "%m-%d %H:%M:%S", std::localtime(&t));
  char frac[8];
  std::snprintf(frac, sizeof frac, ".%03d", ms);
  out << stamp << frac << '\t' << line << '\n';
}

static string resolve(const string &file) {
#ifdef _WIN32
  if (file.empty() || rime::path(file).is_absolute()) return file;
#else
  if (file.empty() || file[0] == '/') return file;
#endif
  auto &deployer = rime::Service::instance().deployer();
  for (const auto &dir : {deployer.user_data_dir, deployer.shared_data_dir}) {
    auto p = dir / file;
    if (std::ifstream(p.string()).good()) return p.string();
  }
  return "";
}

// The packaged app keeps the ggml CPU backends in a nova-lm folder next to this plugin.
static string backend_dir() {
#ifdef _WIN32
  return "";  // ggml and its CPU backend are linked into the plugin, nothing to load
#else
  Dl_info info;
  if (!dladdr((const void *)&backend_dir, &info) || !info.dli_fname) return "";
  string self = info.dli_fname;
  return self.substr(0, self.rfind('/') + 1) + "nova-lm";
#endif
}

// `nova_lm/entity` of the filter built last (every deploy builds them again), before the model loads: the entity head
// costs time on every key, so a model loaded without the wish does not compute it. See model() for switching it.
static std::atomic<bool> g_want_ent{false};
static bool g_loaded_ent = false;  // the wish g_loaded_from was loaded with
static bool g_loaded_gpu = true;   // the `nova_lm/primary_gpu` g_loaded_from was loaded with

static std::shared_ptr<Model> load_model(const string &model_path, const string &charmap_path, const string &rare_path,
                                         const string &lexicon_path, const string &word_readings_path, int threads,
                                         int cap, bool want_ent, bool primary_gpu) {
  auto m = std::make_shared<Model>(model_path);
  string line;
  if (!lexicon_path.empty()) {
    std::ifstream lex_in(lexicon_path);
    while (std::getline(lex_in, line)) {
      size_t tab = line.find('\t');
      if (tab == string::npos) continue;
      if (line.compare(0, tab, "#total") == 0) {
        double total = atof(line.c_str() + tab + 1);
        if (total > 0) m->lexicon_log_total = std::log(total);
        continue;
      }
      long count = atol(line.c_str() + tab + 1);
      if (count > 0) m->lexicon.emplace(decode(line.substr(0, tab)), (uint32_t)count);
    }
    if (m->lexicon_log_total <= 0) m->lexicon.clear();
  }
  if (m->lexicon.empty()) {
    LOG(WARNING) << "nova_lm: lexicon missing or empty ('" << lexicon_path
                 << "'); tail real-word protection and lexicon segmentation will be degraded";
  }
  std::ifstream rare_in(rare_path);
  // First `rare_share \t x`: a reading with a share under x is rare; without that line none is.
  // Then `code \t character \t share` per reading. scripts/wanxiang/rare_readings.py writes both.
  double rare_share = 0;
  while (std::getline(rare_in, line)) {
    if (line.empty() || line[0] == '#') continue;
    vector<string> f = split(line, '\t');
    if (f.size() == 2 && f[0] == "rare_share") {
      rare_share = atof(f[1].c_str());
      continue;
    }
    if (f.size() < 3 || f[0].size() != 2) continue;
    double share = atof(f[2].c_str());
    if (share <= 0) continue;
    m->reading[f[0] + f[1]] = (float)std::log(share);
    u32string ch = decode(f[1]);
    if (ch.size() == 1) m->polyphone_chars.insert(ch[0]);
    if (share < rare_share) m->rare[f[0]] += ch;
  }
  if (!word_readings_path.empty()) {
    std::ifstream wr_in(word_readings_path);
    while (std::getline(wr_in, line)) {
      if (line.empty() || line[0] == '#') continue;
      size_t tab = line.find('\t');
      if (tab == string::npos) continue;
      u32string w = decode(line.substr(0, tab));
      if (w.size() < 2) continue;
      vector<string> codes;
      for (const auto &c : split(line.substr(tab + 1), ',')) {
        if (c.size() == w.size() * 2) {
          codes.push_back(c);
          for (size_t i = 0; i < w.size(); ++i) {
            m->wr_pairs.insert(c.substr(2 * i, 2) + encode(u32string(1, w[i])));
          }
        }
      }
      if (!codes.empty()) m->word_readings.emplace(std::move(w), std::move(codes));
    }
  }
  // Only general byte-level BPE models (the larger tiers) go to the GPU; character-aligned models stay on the CPU.
  const bool prefer_gpu = primary_gpu && m->tok.is_general_bpe();
  if (!m->lm.load(model_path, threads, cap, backend_dir(), want_ent, true, true, prefer_gpu)) return nullptr;
  m->general = m->lm.is_hybrid() || m->tok.is_general_bpe();
  if (m->general) {
    m->cls = m->tok.root_token_id();
    m->unk = m->tok.unknown_token_id();
    if (m->cls < 0 || m->cls >= (int)m->lm.tokens().size()) return nullptr;
    if (!m->lm.is_hybrid() && m->tok.is_general_bpe()) {
      m->nl_toks = m->tok.encode("\n");
      m->punct_ids.push_back(m->cls);
      for (const char *p : {"，", "。", "？", "！", "；", "：", "、", ",", ".", "\n", "”", "）"}) {
        auto ids = m->tok.encode(p);
        if (ids.size() == 1 && std::find(m->punct_ids.begin(), m->punct_ids.end(), ids[0]) == m->punct_ids.end())
          m->punct_ids.push_back(ids[0]);
      }
      std::unordered_map<char32_t, vector<string>> char_codes;
      if (!charmap_path.empty()) {
        std::ifstream cm_in(charmap_path);
        while (std::getline(cm_in, line)) {
          auto tab = line.find('\t');
          if (tab != 2) continue;
          string code = line.substr(0, 2);
          auto &alist = m->allowed[code];
          for (char32_t c : decode(line.substr(tab + 1))) {
            if (!m->is_rare(code, c)) alist.emplace_back(0, c);
            if (!m->is_rare(code, c) || m->is_wr_attested(code, c)) char_codes[c].push_back(code);
          }
        }
      }
      if (!char_codes.empty()) {
        if (!m->lexicon.empty() && m->lexicon_log_total > 0) {
          for (const auto &[w, cnt] : m->lexicon) {
            if (w.size() < 2 || w.size() > 4 || cnt == 0) continue;
            float lp = (float)(std::log((double)cnt) - m->lexicon_log_total);
            if (lp < -14.5f) continue;
            auto wit = m->word_readings.find(w);
            if (wit != m->word_readings.end()) {
              for (const auto &cseq : wit->second) m->code_lex[cseq].emplace_back(lp, w);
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
                  nxt.reserve(cseqs.size() * cit->second.size());
                  for (const auto &s : cseqs)
                    for (const auto &c : cit->second) nxt.push_back(s + c);
                  cseqs.swap(nxt);
                } else {
                  for (auto &s : cseqs) s += cit->second[0];
                }
              }
              if (ok) {
                for (const auto &cseq : cseqs) m->code_lex[cseq].emplace_back(lp, w);
              }
            }
          }
          for (auto &[k, v] : m->code_lex) {
            std::sort(v.begin(), v.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
            vector<std::pair<float, u32string>> dedup;
            for (auto &item : v) {
              bool dup = false;
              for (const auto &d : dedup)
                if (d.second == item.second) { dup = true; break; }
              if (!dup) {
                dedup.push_back(std::move(item));
                if (dedup.size() == 4) break;
              }
            }
            v.swap(dedup);
          }
        }
        // GPT-2 byte-level unicode -> raw UTF-8 decoder for indexing pure-Han single BPE tokens (1..6 chars).
        std::unordered_map<char32_t, unsigned char> u2b;
        {
          vector<int> bs;
          for (int b = '!'; b <= '~'; ++b) bs.push_back(b);
          for (int b = 0xA1; b <= 0xAC; ++b) bs.push_back(b);
          for (int b = 0xAE; b <= 0xFF; ++b) bs.push_back(b);
          vector<int> cs = bs;
          int n = 0;
          for (int b = 0; b < 256; ++b) {
            if (std::find(bs.begin(), bs.end(), b) == bs.end()) {
              bs.push_back(b);
              cs.push_back(256 + n++);
            }
          }
          for (size_t i = 0; i < bs.size(); ++i) u2b[(char32_t)cs[i]] = (unsigned char)bs[i];
        }
        auto is_bpe_han = [](char32_t c) {
          return (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF) || (c >= 0xF900 && c <= 0xFAFF);
        };
        std::unordered_set<u32string> single_tok_words;
        const auto &btoks = m->lm.tokens();
        for (int tid = 0; tid < (int)btoks.size(); ++tid) {
          u32string cps = decode(btoks[tid]);
          string bytes;
          bytes.reserve(cps.size());
          bool byte_ok = !cps.empty();
          for (char32_t cp : cps) {
            auto it = u2b.find(cp);
            if (it == u2b.end()) { byte_ok = false; break; }
            bytes.push_back((char)it->second);
          }
          if (!byte_ok || bytes.empty()) continue;
          u32string u = decode(bytes);
          if (u.empty() || u.size() > 6) continue;
          bool all_han = true;
          for (char32_t ch : u)
            if (!is_bpe_han(ch)) { all_han = false; break; }
          if (!all_han) continue;
          auto enc = m->tok.encode(bytes);
          if (enc.size() != 1 || enc[0] != tid) continue;
          if (u.size() == 1) {
            auto cit = char_codes.find(u[0]);
            if (cit == char_codes.end()) continue;
            for (const auto &code : cit->second) {
              m->zrm_to_toks[code].push_back({tid, u, 0.70f * m->reading_lp(code, u[0])});
            }
          } else {
            single_tok_words.insert(u);
            auto wit = m->word_readings.find(u);
            if (wit != m->word_readings.end()) {
              for (const auto &cseq : wit->second) m->zrm_to_toks[cseq].push_back({tid, u, 0.f});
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
                  nxt.reserve(cseqs.size() * cit->second.size());
                  for (const auto &cs : cseqs)
                    for (const auto &c : cit->second) nxt.push_back(cs + c);
                  cseqs.swap(nxt);
                } else {
                  for (auto &cs : cseqs) cs += cit->second[0];
                }
              }
              if (ok) {
                for (const auto &cseq : cseqs) m->zrm_to_toks[cseq].push_back({tid, u, 0.f});
              }
            }
          }
        }
        for (const auto &[cseq, vec] : m->code_lex) {
          if (cseq.size() < 4 || cseq.size() > 8) continue;
          for (const auto &[lp, w] : vec) {
            if (single_tok_words.count(w)) continue;
            auto ids = m->tok.encode(encode(w));
            if (ids.size() >= 2 && ids.size() <= 4) {
              m->zrm_to_lex_jumps[cseq].push_back({w, std::move(ids), lp});
              if (m->zrm_to_lex_jumps[cseq].size() == 3) break;
            }
          }
        }
        if (!m->zrm_to_toks.empty()) m->bpe_v3 = true;
      }
    }
    return m;
  }
  const auto &toks = m->lm.tokens();
  for (int i = 0; i < (int)toks.size(); i++) {
    u32string t = decode(toks[i]);
    if (toks[i] == "[CLS]") m->cls = i;
    else if (toks[i] == "[UNK]") m->unk = i;
    else {
      if (toks[i] == "[SEP]" || toks[i] == "<|endoftext|>") m->punct_ids.push_back(i);
      if (toks[i].size() >= 6 && toks[i].rfind("[PY_", 0) == 0 && toks[i].back() == ']') {
        m->pinyin_tok.emplace(toks[i].substr(4, toks[i].size() - 5), i);
      }
      if (t.size() == 1) m->vocab.emplace(t[0], i);
    }
  }
  for (char32_t pc : {U'，', U'。', U'？', U'！', U'；', U'：', U'、', U',', U'.', U'”', U'）'}) {
    auto it = m->vocab.find(pc);
    if (it != m->vocab.end() && std::find(m->punct_ids.begin(), m->punct_ids.end(), it->second) == m->punct_ids.end())
      m->punct_ids.push_back(it->second);
  }
  m->cls = context_helpers::root_token(m->tok, m->lm.arch() != "gpt2");
  if (m->unk < 0 || m->unk >= (int)toks.size()) return nullptr;
  std::unordered_map<char32_t, vector<string>> char_codes;
  std::ifstream in(charmap_path);
  while (std::getline(in, line)) {
    auto tab = line.find('\t');
    if (tab != 2) continue;
    string code = line.substr(0, 2);
    auto &list = m->allowed[code];
    for (char32_t c : decode(line.substr(tab + 1))) {
      auto it = m->vocab.find(c);
      if (it != m->vocab.end()) {
        if (!m->is_rare(line, c)) list.emplace_back(it->second, c);
        if (!m->is_rare(line, c) || m->is_wr_attested(code, c)) char_codes[c].push_back(code);
      }
    }
  }
  if (m->allowed.empty()) return nullptr;
  if (!m->lexicon.empty() && m->lexicon_log_total > 0) {
    for (const auto &[w, cnt] : m->lexicon) {
      if (w.empty() || w.size() > 6 || cnt == 0) continue;
      float lp = (float)(std::log((double)cnt) - m->lexicon_log_total);
      auto wit = m->word_readings.find(w);
      if (wit != m->word_readings.end()) {
        for (const auto &cseq : wit->second) m->code_lex[cseq].emplace_back(lp, w);
      } else {
        vector<string> cseqs{""};
        bool ok = true;
        for (char32_t ch : w) {
          auto cit = char_codes.find(ch);
          if (cit == char_codes.end() || cit->second.empty()) {
            ok = false;
            break;
          }
          if (cit->second.size() == 1) {
            for (auto &s : cseqs) s += cit->second[0];
          } else if (cseqs.size() * cit->second.size() <= 8) {
            vector<string> nxt;
            nxt.reserve(cseqs.size() * cit->second.size());
            for (const auto &s : cseqs)
              for (const auto &c : cit->second) nxt.push_back(s + c);
            cseqs.swap(nxt);
          } else {
            for (auto &s : cseqs) s += cit->second[0];
          }
        }
        if (ok) {
          for (const auto &cseq : cseqs) m->code_lex[cseq].emplace_back(lp, w);
        }
      }
    }
    for (auto &[k, v] : m->code_lex) {
      std::sort(v.begin(), v.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
      vector<std::pair<float, u32string>> dedup;
      for (auto &item : v) {
        bool dup = false;
        for (const auto &d : dedup)
          if (d.second == item.second) {
            dup = true;
            break;
          }
        if (!dup) {
          dedup.push_back(std::move(item));
          if (dedup.size() == 5) break;
        }
      }
      v.swap(dedup);
    }
  }
  return m;
}

// Load in the background the first time; the filter passes everything through until it is ready.
// When the model path or `nova_lm/entity` changes, reload in the background; the old model serves until then.
static std::shared_ptr<Model> model(const string &model_path, const string &charmap_path, const string &rare_path,
                                    const string &lexicon_path, const string &word_readings_path, int threads,
                                    bool primary_gpu) {
  std::lock_guard<std::mutex> lock(g_mutex);
  const bool want_ent = g_want_ent.load();
  if (g_loading || model_path.empty() || charmap_path.empty()) return g_model;
  // one attempt per path and wish, so a broken file is not reloaded on every key
  if (g_loaded_from == model_path && g_loaded_ent == want_ent && g_loaded_gpu == primary_gpu) return g_model;
  g_loading = true;
  g_loaded_from = model_path;
  g_loaded_ent = want_ent;
  g_loaded_gpu = primary_gpu;
  std::thread([=] {
    auto t0 = std::chrono::steady_clock::now();
    std::shared_ptr<Model> m;
    try {
      m = load_model(model_path, charmap_path, rare_path, lexicon_path, word_readings_path, threads, 4096, want_ent, primary_gpu);
    } catch (const std::exception &e) {
      log_line(string("load FAILED ") + e.what());
    }
    double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    log_line(string(m ? "load ok " : "load FAILED ") + model_path + " " + std::to_string((int)ms) + "ms" +
             (m ? " arch=" + m->lm.arch() + " quant=" + m->lm.main_quant_type_name() +
                  string(" mode=") + (m->bpe_v3 ? "bpe_v3" : (m->general ? "rerank" : "beam")) +
                  " gpu=" + std::to_string(m->lm.is_gpu()) +
                  " mixed=" + std::to_string(m->mixed_bpe) + " root=" + std::to_string(m->cls) +
                  " ent=" + std::to_string(m->lm.has_ent()) + " seg=" + std::to_string(m->lm.has_seg()) : ""));
    std::lock_guard<std::mutex> lock(g_mutex);
    if (m || !g_model) g_model = m;  // a failed reload keeps the model that works
    g_loading = false;
  }).detach();
  return g_model;
}

static std::shared_ptr<Model> load_co_char_model(const string &co_path, int threads, int cap, bool prefer_gpu) {
  auto co = std::make_shared<Model>(co_path);
  if (!co->lm.load(co_path, threads, cap, backend_dir(), false, false, true, prefer_gpu)) return nullptr;
  if (co->lm.is_hybrid() || co->tok.is_general_bpe()) return nullptr;
  const auto &toks = co->lm.tokens();
  for (int i = 0; i < (int)toks.size(); ++i) {
    u32string t = decode(toks[i]);
    if (toks[i] == "[CLS]") co->cls = i;
    else if (toks[i] == "[UNK]") co->unk = i;
    else {
      if (toks[i] == "[SEP]" || toks[i] == "<|endoftext|>") co->punct_ids.push_back(i);
      if (t.size() == 1) co->vocab.emplace(t[0], i);
    }
  }
  co->cls = context_helpers::root_token(co->tok, co->lm.arch() != "gpt2");
  if (co->unk < 0 || co->unk >= (int)toks.size()) return nullptr;
  for (char32_t pc : {U'，', U'。', U'？', U'！', U'；', U'：', U'、', U',', U'.', U'”', U'）'}) {
    auto it = co->vocab.find(pc);
    if (it != co->vocab.end() && std::find(co->punct_ids.begin(), co->punct_ids.end(), it->second) == co->punct_ids.end())
      co->punct_ids.push_back(it->second);
  }
  return co;
}

static std::shared_ptr<Model> load_reranker(const string &model_path, int threads, int cap, bool prefer_gpu) {
  auto m = std::make_shared<Model>(model_path);
  if (!m->lm.load(model_path, threads, cap, backend_dir(), false, false, true, prefer_gpu)) return nullptr;
  m->general = true;
  m->cls = m->tok.root_token_id();
  m->unk = m->tok.unknown_token_id();
  if (m->cls < 0 || m->cls >= (int)m->lm.tokens().size()) return nullptr;
  if (!m->lm.is_hybrid() && m->tok.is_general_bpe()) {
    m->nl_toks = m->tok.encode("\n");
    m->punct_ids.push_back(m->cls);
    for (const char *p : {"，", "。", "？", "！", "；", "：", "、", ",", ".", "\n", "”", "）"}) {
      auto ids = m->tok.encode(p);
      if (ids.size() == 1 && std::find(m->punct_ids.begin(), m->punct_ids.end(), ids[0]) == m->punct_ids.end())
        m->punct_ids.push_back(ids[0]);
    }
  }
  string co_path;
  if (const char *env_co = getenv("NOVA_RERANKER_CO_CHAR"); env_co && env_co[0]) {
    co_path = env_co;
  } else {
    size_t sl = model_path.find_last_of("/\\");
    if (sl != string::npos) co_path = model_path.substr(0, sl + 1) + "co_char.gguf";
  }
  if (!co_path.empty() && std::ifstream(co_path).good()) {
    m->co_char = load_co_char_model(co_path, threads, 4096, prefer_gpu);
  }
  return m;
}

static std::shared_ptr<Model> reranker_model(const string &model_path, int threads, bool prefer_gpu) {
  std::lock_guard<std::mutex> lock(g_rr_mutex);
  if (model_path.empty()) {
    if (!g_rr_loading) {
      g_reranker.reset();
      g_rr_loaded_from.clear();
    }
    return nullptr;
  }
  if (g_rr_loading) return g_reranker;
  if (g_rr_loaded_from == model_path && g_rr_loaded_gpu == prefer_gpu) return g_reranker;
  g_rr_loading = true;
  g_rr_loaded_from = model_path;
  g_rr_loaded_gpu = prefer_gpu;
  std::thread([=] {
    auto t0 = std::chrono::steady_clock::now();
    std::shared_ptr<Model> m;
    try {
      m = load_reranker(model_path, threads, 4096, prefer_gpu);
    } catch (const std::exception &e) {
      log_line(string("reranker load FAILED ") + e.what());
    }
    double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    log_line(string(m ? "reranker load ok " : "reranker load FAILED ") + model_path + " " + std::to_string((int)ms) +
             "ms" +
             (m ? " arch=" + m->lm.arch() + " quant=" + m->lm.main_quant_type_name() +
                      " backend=" + m->lm.backend_name() + " gpu=" + std::to_string(m->lm.is_gpu())
                : ""));
    std::lock_guard<std::mutex> lock(g_rr_mutex);
    if (m || !g_reranker) g_reranker = m;
    g_rr_loading = false;
  }).detach();
  return g_reranker;
}

static bool parse_nonneg_float(const string &s, double *out, double max_val = 5.0) {
  if (s.empty()) return false;
  char *end = nullptr;
  errno = 0;
  double v = std::strtod(s.c_str(), &end);
  if (errno != 0 || end == s.c_str()) return false;
  while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
  if (*end != '\0') return false;
  if (!std::isfinite(v) || v < 0.0 || v > max_val) return false;
  *out = v;
  return true;
}

static bool parse_unit_open(const string &s, double *out) {
  if (s.empty()) return false;
  char *end = nullptr;
  errno = 0;
  double v = std::strtod(s.c_str(), &end);
  if (errno != 0 || end == s.c_str()) return false;
  while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
  if (*end != '\0') return false;
  if (!std::isfinite(v) || !(v > 0.0 && v < 1.0)) return false;
  *out = v;
  return true;
}

// Filter ---------------------------------------------------------------------

static int resolve_threads(int configured) {
  if (configured > 0) return configured;
  int n = 4;
#ifdef __APPLE__
  int pcores = 0;
  size_t len = sizeof(pcores);
  if (sysctlbyname("hw.perflevel0.physicalcpu", &pcores, &len, nullptr, 0) == 0 && pcores > 0) {
    n = pcores;
  } else {
    unsigned hc = std::thread::hardware_concurrency();
    if (hc > 0) n = (int)(hc / 2);
  }
#else
  unsigned hc = std::thread::hardware_concurrency();
  if (hc > 0) n = (int)(hc / 2);
#endif
  if (n < 4) n = 4;
  if (n > 8) n = 8;
  return n;
}

class NovaLmFilter : public rime::Filter {
 public:
  explicit NovaLmFilter(const rime::Ticket &ticket) : Filter(ticket) {
    rime::Config *config = engine_->schema() ? engine_->schema()->config() : nullptr;
    if (config) {
      config->GetBool("nova_lm/enabled", &enabled_);
      config->GetBool("nova_lm/debug", &debug_);
      config->GetString("nova_lm/model", &model_file_);
      config->GetString("nova_lm/charmap", &charmap_file_);
      config->GetString("nova_lm/rare", &rare_file_);
      config->GetDouble("nova_lm/tau", &tau_);
      config->GetInt("nova_lm/sentences", &sentences_);
      config->GetInt("nova_lm/beam", &beam_);
      config->GetInt("nova_lm/threads", &threads_);
      config->GetInt("nova_lm/context", &context_chars_);
      config->GetInt("nova_lm/context_timeout", &context_timeout_);
      config->GetBool("nova_lm/drop_orange_context", &drop_orange_);
      config->GetBool("nova_lm/repick", &repick_);
      config->GetDouble("nova_lm/repick_tau", &repick_tau_);
      config->GetDouble("nova_lm/tail_release_conf", &tail_release_conf_);
      config->GetDouble("nova_lm/tail_release_alt", &tail_release_alt_);
      config->GetInt("nova_lm/repick_min_syllables", &repick_min_syllables_);
      config->GetInt("nova_lm/display_memory", &memory_syllables_);
      config->GetDouble("nova_lm/display_memory_mark", &memory_mark_ratio_);
      if (repick_min_syllables_ < 0) repick_min_syllables_ = 0;
      config->GetDouble("nova_lm/reading_weight", &reading_w_);
      config->GetBool("nova_lm/entity", &entity_);
      config->GetDouble("nova_lm/entity_threshold", &entity_thr_);
      config->GetString("nova_lm/reranker", &reranker_file_);
      config->GetDouble("nova_lm/reranker_weight", &reranker_w_);
      config->GetInt("nova_lm/reranker_topk", &reranker_topk_);
      config->GetInt("nova_lm/reranker_idle_ms", &reranker_idle_ms_);
      config->GetInt("nova_lm/reranker_context", &reranker_context_chars_);
      config->GetBool("nova_lm/reranker_gpu", &reranker_gpu_);
      config->GetBool("nova_lm/primary_gpu", &primary_gpu_);
      config->GetInt("nova_lm/reranker_min_syllables", &reranker_min_syllables_);
      config->GetBool("nova_lm/copy_bias", &copy_bias_);
      config->GetDouble("nova_lm/copy_bias_scale", &copy_bias_scale_);
      config->GetBool("nova_lm/personal_memory", &personal_memory_);
      config->GetString("nova_lm/lora_bank", &lora_bank_file_);
    }
    if (debug_) {
      if (const char *e = getenv("NOVA_REPICK")) {
        repick_ = true;
        repick_tau_ = atof(e);
      }
      repick_frozen_ = getenv("NOVA_REPICK_FROZEN") != nullptr;
      if (const char *e = getenv("NOVA_TAIL_RELEASE")) {  // <conf>[,<alt>]
        tail_release_conf_ = atof(e);
        if (const char *comma = strchr(e, ',')) tail_release_alt_ = atof(comma + 1);
      }
      if (const char *e = getenv("NOVA_DISPLAY_MEMORY")) memory_syllables_ = atoi(e);
      if (const char *e = getenv("NOVA_DISPLAY_MEMORY_MARK")) memory_mark_ratio_ = atof(e);
      if (const char *e = getenv("NOVA_ENTITY")) {  // <threshold>: merge person and place names into one block
        entity_ = true;
        entity_thr_ = atof(e);
      }
      if (const char *e = getenv("NOVA_READING")) reading_w_ = atof(e);
      if (const char *e = getenv("NOVA_DE_MARGIN")) {  // `to 地/得[,to 的]`; negative: leave 的/地/得 alone
        de_margin_ = (float)atof(e);
        if (const char *comma = strchr(e, ',')) de_margin_plain_ = (float)atof(comma + 1);
      }
      if (const char *e = getenv("NOVA_RERANKER")) reranker_file_ = e;
      if (const char *e = getenv("NOVA_RERANKER_WEIGHT")) reranker_w_ = atof(e);
      if (const char *e = getenv("NOVA_RERANKER_TOPK")) reranker_topk_ = atoi(e);
      if (const char *e = getenv("NOVA_RERANKER_SYNC")) reranker_sync_ = atoi(e) != 0;
      if (const char *e = getenv("NOVA_RERANKER_GPU")) reranker_gpu_ = atoi(e) != 0;
      if (const char *e = getenv("NOVA_PRIMARY_GPU"); e && e[0]) primary_gpu_ = atoi(e) != 0;
      if (const char *e = getenv("NOVA_COPY_BIAS")) copy_bias_ = atoi(e) != 0;
      if (const char *e = getenv("NOVA_COPY_BIAS_SCALE")) copy_bias_scale_ = atof(e);
      if (const char *e = getenv("NOVA_PERSONAL_MEMORY")) personal_memory_ = atoi(e) != 0;
      if (const char *e = getenv("NOVA_LORA_BANK")) lora_bank_file_ = e;
    }
    if (reranker_topk_ < 2) reranker_topk_ = 2;
    if (reranker_topk_ > 40) reranker_topk_ = 40;
    if (reranker_min_syllables_ < 1) reranker_min_syllables_ = 1;
    if (reranker_w_ < 0.0) reranker_w_ = 0.0;
    threads_ = resolve_threads(threads_);
    if (!enabled_) return;
    model_file_ = resolve(model_file_);
    charmap_file_ = resolve(charmap_file_);
    rare_file_ = resolve(rare_file_);
    lexicon_file_ = resolve(lexicon_file_);
    word_readings_file_ = resolve(word_readings_file_);
    if (!reranker_file_.empty()) reranker_file_ = resolve(reranker_file_);
    if (!lora_bank_file_.empty()) lora_bank_file_ = resolve(lora_bank_file_);
    if (personal_memory_) {
      load_personal_memory();
      rebuild_mem_index();
    }
    base_model_file_ = model_file_;
    active_model_file_ = model_file_;
    base_reranker_file_ = reranker_file_;
    active_reranker_file_ = reranker_file_;
    base_tau_ = tau_;
    base_repick_tau_ = repick_tau_;
    base_reranker_w_ = reranker_w_;
    base_memory_syllables_ = memory_syllables_;
    g_want_ent = entity_;
    model(model_file_, charmap_file_, rare_file_, lexicon_file_, word_readings_file_, threads_, primary_gpu_);
    if (!reranker_file_.empty()) reranker_model(reranker_file_, threads_, reranker_gpu_);
    if (ready()) announce(engine_->context());
    if (reranker_ready() && engine_->context()) engine_->context()->set_property("nova_lm_reranker_ready", "1");
    commit_ =engine_->context()->commit_notifier().connect([this](rime::Context *ctx) {
      // Orange blocks committed unchanged stay out of the context: a wrong word there makes GPT-2
      // sure of the same wrong word the next time it is typed (两代 for 两袋).
      auto now = std::chrono::steady_clock::now();
      take_undo(ctx);  // still pending: it is about the commit before this one
      expire_history(ctx, now, false);
      u32string text = decode(ctx->GetCommitText());
      vector<bool> drop(text.size(), false);
      size_t at = shown_top_.empty() ? u32string::npos : text.rfind(shown_top_);
      if (drop_orange_ && at != u32string::npos)
        for (auto [a, b] : shown_orange_)
          for (size_t i = a; i < b; i++) drop[at + i] = true;
      // What the user chose explicitly: blocks marked 1, x or w on the last key (shown_picked_), or the whole text when
      // nova_tree_keys commits an alternative the user picked (nova_lm_chosen). Only out-of-lexicon runs inside these go
      // into copy bias and personal memory: decoded runs committed with space are often wrong and would come back.
      // 标点暂存：上屏文字 = 已暂存的前文 + 这一句；整句选中只看这一句。暂存随这次上屏进 history_，不再另接。
      const string commit_all = ctx->GetCommitText();
      const string pend = ctx->get_property("nova_pending_prefix");
      const bool has_pend = !pend.empty() && commit_all.compare(0, pend.size(), pend) == 0;
      const size_t own_from = has_pend ? decode(pend).size() : 0;
      const bool picked_whole = ctx->get_property("nova_lm_chosen") == (has_pend ? commit_all.substr(pend.size()) : commit_all);
      vector<bool> chosen(text.size(), false);
      if (picked_whole)
        for (size_t i = own_from; i < text.size(); i++) chosen[i] = true;
      pending_prefix_.clear();
      pending_u32_.clear();
      if (at != u32string::npos)
        for (auto [a, b] : shown_picked_)
          for (size_t i = a; i < b; i++) chosen[at + i] = true;
      reset_transient_state();
      surrounding_new_sentence_ = false;
      begin_commit_undo();
      take_forget(ctx);  // words this commit replaced (nova_learn's reject), undone with it
      u32string dropped;
      for (size_t i = 0; i < text.size(); i++) {
        char32_t c = text[i];
        if (drop[i]) {
          dropped.push_back(c);
          continue;
        }
        history_.push_back(c);
      }
      history_ = context_helpers::normalize_history(history_);
      // Retain up to 500 non-space characters for long-range document copy-bias and reranker context.
      // prepare() handles the word boundary for mixed models only.
      size_t keep_from = history_.size(), kept = 0;
      while (keep_from && kept < 500)
        if (history_[--keep_from] != U' ') ++kept;
      if (keep_from)
        history_clipped_word_ = context_helpers::ascii_word(history_[keep_from - 1]) &&
                                context_helpers::ascii_word(history_[keep_from]);
      history_.erase(0, keep_from);
      last_commit_time_ = history_.empty() ? std::chrono::steady_clock::time_point{} : now;
      undo_.history_after = history_;
      if (personal_memory_ || copy_bias_) {
        u32string clean_commit;
        vector<bool> clean_chosen;
        clean_commit.reserve(text.size());
        for (size_t i = 0; i < text.size(); ++i)
          if (!drop[i]) {
            clean_commit.push_back(text[i]);
            clean_chosen.push_back(chosen[i]);
          }
        if (auto pm = ready()) {
          if (personal_memory_) record_personal_memory(*pm, clean_commit, clean_chosen);
          if (copy_bias_) note_chosen(*pm, clean_commit, clean_chosen);
        }
      }
      if (log_on()) {
        size_t from = history_.size() > (size_t)context_chars_ ? history_.size() - context_chars_ : 0;
        log_line("commit\t" + ctx->GetCommitText() + "\tcontext=" + encode(history_.substr(from)) +
                 (dropped.empty() ? "" : "\tdropped=" + encode(dropped)));
      }
      // The context pass runs here, on the commit key, so the next sentence's first key stays fast.
      if (auto m = ready()) {
        std::lock_guard<std::mutex> lock(g_mutex);
        if (m.get() != last_model_ptr_) {
          reset_tree();
          context_.clear();
          tail_ = -1;
          last_model_ptr_ = m.get();
        }
        prepare(*m);
      }
    });
  }

  ~NovaLmFilter() override {
    commit_.disconnect();
    stop_rerank_worker();
    if (personal_memory_ && personal_mem_dirty_) save_personal_memory();
  }

  rime::an<rime::Translation> Apply(rime::an<rime::Translation> translation, rime::CandidateList *candidates) override {
    if (!enabled_) return translation;
    rime::Context *ctx = engine_->context();
    if (!ctx) return translation;
    sync_model_props(ctx);
    auto t0 = std::chrono::steady_clock::now();
    // Undo and forget from the Lua side (see take_lua_notices), before the surrounding text below, which wins.
    bool history_changed = take_lua_notices(ctx);
    history_changed = expire_history(ctx, t0, true) || history_changed;
    // Editor surrounding text synced by the IME frontend at utterance start (`"-"`: empty start-of-field,
    // leading `"\x1e"`: truncated at the 200-UTF-16 read window so a split leading ASCII identifier is skipped).
    string surr = ctx->get_property("nova_lm_surrounding");
    if (!surr.empty()) {
      ctx->set_property("nova_lm_surrounding", "");
      const bool left_truncated = surr[0] == '\x1e';
      u32string raw = surr == "-" ? u32string() : decode(left_truncated ? surr.substr(1) : surr);
      surrounding_new_sentence_ = ends_with_sentence_break(raw);
      u32string norm_h = context_helpers::normalize_history(raw);
      bool clipped = left_truncated && !raw.empty() && context_helpers::ascii_word(raw[0]);
      size_t keep_from = norm_h.size(), kept = 0;
      while (keep_from && kept < 500)
        if (norm_h[--keep_from] != U' ') ++kept;
      if (keep_from) {
        clipped = context_helpers::ascii_word(norm_h[keep_from - 1]) &&
                  context_helpers::ascii_word(norm_h[keep_from]);
      }
      norm_h.erase(0, keep_from);
      reset_transient_state();
      if (history_ != norm_h || history_clipped_word_ != clipped) {
        history_ = std::move(norm_h);
        history_clipped_word_ = clipped;
        history_changed = true;
      }
      last_commit_time_ = history_.empty() ? std::chrono::steady_clock::time_point{} : t0;
      if (log_on()) {
        size_t from = history_.size() > (size_t)context_chars_ ? history_.size() - context_chars_ : 0;
        log_line("surrounding\tchars=" + std::to_string(history_.size()) + "\tcontext=" + encode(history_.substr(from)));
      }
    }
    // 标点暂存（nova_pending_punctuation.lua）：已暂存、还没上屏的前几句接在上文后面，模型按整段上文打分。
    if (string pending = ctx->get_property("nova_pending_prefix"); pending != pending_prefix_) {
      pending_prefix_ = std::move(pending);
      pending_u32_ = context_helpers::normalize_history(decode(pending_prefix_));
      reset_transient_state();
      history_changed = true;
    }
    if (string app = ctx->get_property("nova_lm_app"); !app.empty() && app != app_id_) {
      app_id_ = std::move(app);
    }
    auto m = ready();
    if (!m) {
      if (log_on()) log_line("key\t" + ctx->input() + "\tmodel not ready");
      return translation;
    }
    if (!lora_bank_file_.empty() && lora_loaded_from_ != lora_bank_file_) {
      std::lock_guard<std::mutex> lock(g_mutex);
      if (m->lm.load_lora_bank(lora_bank_file_)) {
        lora_loaded_from_ = lora_bank_file_;
        if (log_on()) log_line("lora_bank loaded\t" + lora_bank_file_ + "\texperts=" + std::to_string(m->lm.lora_count()));
      } else {
        lora_loaded_from_ = lora_bank_file_;
      }
    }
    if (m.get() != last_model_ptr_) {
      reset_tree();
      context_.clear();
      tail_ = -1;
      last_model_ptr_ = m.get();
    }
    announce(ctx);
    if (debug_) {  // tests set the left context directly
      string forced = ctx->get_property("nova_lm_history");
      if (!forced.empty()) {
        history_ = context_helpers::normalize_history(decode(forced == "-" ? "" : forced));
        history_clipped_word_ = false;
        surrounding_new_sentence_ = false;
        last_commit_time_ = history_.empty() ? std::chrono::steady_clock::time_point{} : t0;
        ctx->set_property("nova_lm_history", "");
        history_changed = true;
      }
    }
    if (history_changed && context_chars_ > 0) {
      std::lock_guard<std::mutex> lock(g_mutex);
      prepare(*m);
    }
    // 形码整句插件（type: table，如五笔 86）：直接用已加载的 GPT-2 对 beam 出的前几条整句重排，
    // 复用同一份权重、CPU 后端和上文 KV 缓存，并按胜出句更新 nova_tree（改过的块标紫 c）。
    if (ctx->get_property("nova_layout_type") == "table") {
      auto head = rime::New<rime::FifoTranslation>();
      vector<rime::an<rime::Candidate>> taken;
      vector<u32string> sentences;
      for (int i = 0; !translation->exhausted() && i < sentences_; i++) {
        auto cand = translation->Peek();
        if (!cand || cand->type() != "nova_table") break;
        taken.push_back(cand);
        sentences.push_back(decode(cand->text()));
        translation->Next();
      }
      shown_top_.clear();
      shown_orange_.clear();
      shown_picked_.clear();
      if (taken.size() > 1) {
        std::lock_guard<std::mutex> lock(g_mutex);
        prepare(*m);
        auto add_all = [&] {
          if (m->general) return prepare_general_sentences(*m, sentences);
          for (const auto &s : sentences)
            for (size_t k = 0; k < s.size(); k++)
              if (node(*m, s.substr(0, k)) < 0) return false;
          return true;
        };
        bool ok = add_all();
        if (!ok && !m->lm.is_hybrid()) {
          m->lm.truncate((int)context_.size());
          reset_tree();
          ok = add_all();
        }
        if (ok) {
          m->flush();
          struct Ranked { size_t idx; double sc; };
          vector<Ranked> ranked;
          ranked.reserve(taken.size());
          for (size_t i = 0; i < taken.size(); i++) {
            float lp = score(*m, sentences[i]);
            double norm = sentences[i].empty() ? 0.0 : (double)lp / (double)sentences[i].size();
            ranked.push_back({i, norm - 0.12 * (double)i});
          }
          std::stable_sort(ranked.begin(), ranked.end(), [](const Ranked &a, const Ranked &b) { return a.sc > b.sc; });
          size_t best = ranked[0].idx;
          if (best != 0) {
            vector<rime::an<rime::Candidate>> reordered;
            reordered.reserve(taken.size());
            for (const auto &r : ranked) reordered.push_back(taken[r.idx]);
            taken.swap(reordered);
            string tree = ctx->get_property("nova_tree");
            string words_prop = ctx->get_property("nova_table_words");
            vector<string> cand_lines = split(words_prop, '\n');
            if (!tree.empty() && best < cand_lines.size()) {
              vector<string> base_words = split(cand_lines[0], '\t');
              vector<string> win_words = split(cand_lines[best], '\t');
              vector<string> tlines = split(tree, '\n');
              if (tlines.size() == win_words.size() && base_words.size() == win_words.size()) {
                std::ostringstream os;
                for (size_t i = 0; i < tlines.size(); i++) {
                  if (i) os << '\n';
                  vector<string> f = split(tlines[i], '\t');
                  if (f.size() >= 5) {
                    f[4] = win_words[i] + "\x1f";
                    if (win_words[i] != base_words[i] && f[0].find('c') == string::npos && f[0].find('1') != 0) {
                      size_t a = f[0].find('a');
                      f[0].insert(a == string::npos ? f[0].size() : a, 1, 'c');
                    }
                  }
                  for (size_t k = 0; k < f.size(); k++) os << (k ? "\t" : "") << f[k];
                }
                ctx->set_property("nova_tree", os.str());
              }
            }
          }
          shown_top_ = sentences[best];
        }
      } else if (!taken.empty()) {
        shown_top_ = sentences[0];
      }
      for (const auto &cand : taken) head->Append(cand);
      rime::an<rime::Translation> merged = head + translation;
      return merged ? merged : translation;
    }

    // Take the first candidate and the whole sentences after it; nova_sentences writes the tree
    // while yielding the first one.
    auto head = rime::New<rime::FifoTranslation>();
    vector<rime::an<rime::Candidate>> taken;
    vector<u32string> sentences;
    for (int i = 0; !translation->exhausted() && i < sentences_; i++) {
      auto cand = translation->Peek();
      if (!cand || (i > 0 && cand->type() != "sentence")) break;
      taken.push_back(cand);
      sentences.push_back(decode(cand->text()));
      translation->Next();
    }
    auto t1 = std::chrono::steady_clock::now();
    string tree = ctx->get_property("nova_tree");
    // 双拼简拼混输的末尾单键简拼：nova_qp_tail 是 nova_quanpin 标的当时整串编码（这一键当简拼猜了一个字）。
    // 猜的字只给这一步看：进入这一步前存下给下一键用的记忆（词块稳定计数、音节数、人名合并标记、首选整句），
    // 离开这一步时放回去，下一键看到的和不装插件时没打完的音节一样（Lua 那边是 nova_tree_base）。
    {
      const string in_now = ctx->input();
      if (!tail_input_.empty() && in_now != tail_input_) {
        last_ages_ = tail_saved_.ages;
        last_syllables_ = tail_saved_.syllables;
        last_marks_ = tail_saved_.marks;
        prev_top_ = tail_saved_.top;
        last_keys_ = tail_saved_.keys;
        mem_input_ = tail_saved_.input;
        last_bounds_ = tail_saved_.bounds;
        tail_input_.clear();
      }
      if (ctx->get_property("nova_qp_tail") == in_now && tail_input_ != in_now) {
        tail_saved_ = {last_ages_, last_syllables_, last_marks_, prev_top_, last_keys_, mem_input_, last_bounds_};
        tail_input_ = in_now;
      }
      tail_guess_now_ = !tail_input_.empty();
    }
    // nova_redecode is `from:to:input`, valid while the input is the one it was written for.
    string redecode = ctx->get_property("nova_redecode");
    size_t colon = redecode.find(':');
    if (colon != string::npos) colon = redecode.find(':', colon + 1);
    bool shrunk = colon != string::npos && redecode.substr(colon + 1) == ctx->input();
    carry_ = ctx->input() == prev_input_ && !shrunk ? prev_top_ : u32string();
    prev_input_ = ctx->input();
    last_top_ = prev_top_;
    prev_top_.clear();
    shown_top_.clear();
    shown_orange_.clear();
    shown_picked_.clear();
    swaps_ = 0;
    resegments_ = 0;
    retexted_ = false;
    if (tree.size() > 1) {
      std::lock_guard<std::mutex> lock(g_mutex);
      string out, info;
      bool ok = rewrite(*m, tree, sentences, &out, &info);
      bool logging = log_on();
      if (logging) {
        double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t1).count();
        double pull = std::chrono::duration<double, std::milli>(t1 - t0).count();
        char times[64];
        std::snprintf(times, sizeof times, "lm=%.1fms pull=%.1fms", ms, pull);
        log_line("key\t" + ctx->input() + "\t" + (ok ? info.substr(info.find_first_not_of(' ')) : "rewrite failed") + "\t" + times);
      }
      if (ok) {
        ctx->set_property("nova_tree", out);
        // Re-picked blocks and 的/地/得: the first candidate (what space commits) carries the same text as the tree.
        if (retexted_ && !taken.empty()) {
          auto original = taken[0];
          taken[0] = rime::New<rime::SimpleCandidate>(original->type(), original->start(), original->end(),
                                                      encode(shown_top_), original->comment(), original->preedit());
          // 只打一个词时首选就是词库里的这个词（不是 sentence），换掉它整个候选里就没了
          // （hui 找不到「会」，nova-macos#6）：放回第二位。整句的首选是解码出来的句子，后面还有各个词，照旧换掉。
          if (original->type() != "sentence" && original->text() != taken[0]->text())
            taken.insert(taken.begin() + 1, original);
        }
        if (debug_) {
          // first number: GPT-2 work; pull= time the upstream filters took to yield their sentences
          auto t2 = std::chrono::steady_clock::now();
          double ms = std::chrono::duration<double, std::milli>(t2 - t1).count();
          double pull = std::chrono::duration<double, std::milli>(t1 - t0).count();
          ctx->set_property("nova_lm", std::to_string(ms) + "ms pull=" + std::to_string(pull) + info);
        }
      }
    }
    for (const auto &cand : taken) head->Append(cand);
    // librime's operator+ returns nullptr when both sides are empty; later Lua filters
    // (nova_english) would then get a nil input. Hand them the empty upstream instead.
    rime::an<rime::Translation> merged = head + translation;
    return merged ? merged : translation;
  }

 private:
  struct Beam {
    u32string text;
    float score;
  };
  struct Block {
    vector<string> fields;
    size_t a, b;  // characters [a, b) of the sentence
    bool chosen, focus, aux;  // aux: nova_sentences lists what the typed aux code leaves (x flag)
    bool frozen, swapped = false;  // frozen: s flag; swapped: re-picked on this key
    bool refined = false;          // r flag: Stage-2 reranker actually rewrote this block vs Stage-1
    bool de = false;  // a 的/地/得 of the block is not the decoder's, see the header
    bool abbr = false;  // has an abbreviated syllable (second character kWildcard): not re-picked
    bool user = false;  // w flag: the user picked this text before (nova_picked.lua): not re-picked
    char mark = 0;      // '&' merged by the entity head, '%' cut out of a larger block, see merge_entities
    float conf = 1.f;
    u32string alt;
    bool restored = false;  // display memory put the last key's text back (see memory_syllables_)
    double alt_share = 0;   // share of the model's other reading, for restored blocks
  };
  using AltMap = std::unordered_map<string, vector<std::pair<string, float>>>;

  std::shared_ptr<Model> ready() {
    std::lock_guard<std::mutex> lock(g_mutex);
    return g_model;
  }

  std::shared_ptr<Model> reranker_ready() {
    std::lock_guard<std::mutex> lock(g_rr_mutex);
    return g_reranker;
  }

  // Hot-swap model weights, reranker weights, and thresholds from runtime session properties (type: model plugins).
  void sync_model_props(rime::Context *ctx) {
    if (!ctx) return;
    string prop_model = ctx->get_property("nova_lm_model");
    string desired = prop_model.empty() ? base_model_file_ : prop_model;
    if (desired != active_model_file_) {
      active_model_file_ = desired;
      model(active_model_file_, charmap_file_, rare_file_, lexicon_file_, word_readings_file_, threads_, primary_gpu_);
    } else if (!g_loading.load()) {
      model(active_model_file_, charmap_file_, rare_file_, lexicon_file_, word_readings_file_, threads_, primary_gpu_);
    }
    string prop_rr = ctx->get_property("nova_lm_reranker");
    string desired_rr = prop_rr.empty() ? base_reranker_file_ : prop_rr;
    if (desired_rr != active_reranker_file_) {
      active_reranker_file_ = desired_rr;
      reranker_model(active_reranker_file_, threads_, reranker_gpu_);
    } else if (!desired_rr.empty() && !g_rr_loading.load()) {
      reranker_model(active_reranker_file_, threads_, reranker_gpu_);
    }
    auto rr = reranker_ready();
    const bool rr_now = rr != nullptr;
    if (rr_now != rr_announced_) {
      rr_announced_ = rr_now;
      ctx->set_property("nova_lm_reranker_ready", rr_now ? "1" : "");
    }
    double v = 0.0;
    tau_ = parse_unit_open(ctx->get_property("nova_lm_tau"), &v) ? v : base_tau_;
    repick_tau_ = parse_unit_open(ctx->get_property("nova_lm_repick_tau"), &v) ? v : base_repick_tau_;
    reranker_w_ = parse_nonneg_float(ctx->get_property("nova_lm_reranker_weight"), &v) ? v : base_reranker_w_;
    // 设置里的「整句输入风格」：edit_as_you_go 一边输一边选（显示记忆），pick_at_end 输入完再选（每一键都可以改整句）；
    // 没设时按 nova.schema.yaml 的 display_memory。一边输一边选时，「AI 重排范围」nova_lm_auto_fix（1–8 个字）
    // 定后文还能自动改最近几个字，没设时同 display_memory（没开则 2）。
    const string style = ctx->get_property("nova_lm_input_style");
    const string fix_s = ctx->get_property("nova_lm_auto_fix");
    const int fix = (fix_s.size() == 1 && fix_s[0] >= '1' && fix_s[0] <= '8') ? fix_s[0] - '0' : 0;
    if (style == "pick_at_end") memory_syllables_ = 0;
    else if (style == "edit_as_you_go") memory_syllables_ = fix ? fix : (base_memory_syllables_ > 0 ? base_memory_syllables_ : 2);
    else memory_syllables_ = base_memory_syllables_;
  }

  // Stage-2 async reranker worker & prefix-tree scorer -------------------------------------------------

  struct RerankBatchResult {
    std::unordered_map<u32string, float> s2_scores;
    std::unordered_map<u32string, float> s2_eos;
    std::unordered_map<u32string, float> co_scores;
    vector<u32string> extra_cands;
    u32string co_winner;
    double ms = 0.0;
  };

  struct RerankJob {
    uint64_t gen = 0;
    string key;
    std::shared_ptr<Model> model;
    std::shared_ptr<const Model> s1_lex;
    u32string history;
    bool history_clipped = false;
    int ctx_chars = 180;
    int s1_ctx_chars = 30;
    float reading_w = 0.5f;
    string zrm;
    u32string rime_words;
    vector<u32string> cands;
  };

  struct RerankState {
    std::mutex mu;
    std::condition_variable cv_job;
    std::condition_variable cv_done;
    bool stop = false;
    bool has_pending = false;
    bool running = false;
    uint64_t gen = 0;
    RerankJob pending;
    string running_key;
    // Cache of last completed rerank batch (and its latency in ms)
    string cached_key;
    string failed_key;
    RerankBatchResult cached_res;
    // Context KV state owned by this worker on the global reranker TreeLM
    const Model *last_model = nullptr;
    vector<int> ctx_tokens;
    int ctx_tail = -1;
  };

  static constexpr float kRerankEosWeight = 0.55f;
  static constexpr float kCharEosWeight = 0.25f;

  // Segments `s` with `lex`'s lexicon and computes `(n_words, wr_pen, verified_in_word_mask)` symmetrically:
  // both Rime-vouched multi-char words AND `word_readings`-verified multi-char lexicon words are exempted from
  // single-character `is_rare` (-20 clamp) and single-character `reading_lp` penalties.
  static void analyze_candidate_words(const Model &lex, const u32string &s, const u32string *words,
                                      const vector<string> *keys, const AltMap *alts,
                                      int *out_nw, float *out_wr_pen, vector<bool> *out_verified) {
    const size_t n = s.size();
    out_verified->assign(n, false);
    *out_wr_pen = 0.f;
    if (n == 0 || lex.lexicon.empty() || lex.lexicon_log_total <= 0) {
      *out_nw = (int)n;
      return;
    }
    vector<double> dp(n + 1, -1e30);
    vector<int> wcnt(n + 1, 0);
    vector<size_t> prev(n + 1, 0);
    dp[0] = 0.0;
    for (size_t i = 0; i < n; ++i) {
      if (dp[i] < -1e29) continue;
      for (size_t j = i + 1; j <= std::min(n, i + (size_t)4); ++j) {
        auto it = lex.lexicon.find(s.substr(i, j - i));
        double w = (it != lex.lexicon.end()) ? (std::log((double)it->second) - lex.lexicon_log_total)
                                             : (j == i + 1 ? -lex.lexicon_log_total : -1e30);
        if (w > -1e29 && dp[i] + w > dp[j]) {
          dp[j] = dp[i] + w;
          wcnt[j] = wcnt[i] + 1;
          prev[j] = i;
        }
      }
    }
    *out_nw = wcnt[n] > 0 ? wcnt[n] : (int)n;
    if (!keys || keys->size() != n) return;
    for (size_t j = n; j > 0;) {
      size_t i = prev[j];
      if (j - i >= 2) {
        bool all_typed = true, all_in_rime = (words && words->size() == n);
        for (size_t k = i; k < j; ++k) {
          if ((*keys)[k].size() != 2) { all_typed = false; break; }
          if (all_in_rime && (*words)[k] != s[k]) all_in_rime = false;
        }
        if (all_in_rime) {
          for (size_t k = i; k < j; ++k) (*out_verified)[k] = true;
        } else if (all_typed) {
          u32string sub = s.substr(i, j - i);
          auto wit = lex.word_readings.find(sub);
          if (wit != lex.word_readings.end()) {
            bool matched = false;
            for (const string &vc : wit->second) {
              if (vc.size() != (j - i) * 2) continue;
              bool ok = true;
              for (size_t k = i; k < j; ++k) {
                if (!syllable_matches((*keys)[k], vc.substr((k - i) * 2, 2), alts)) { ok = false; break; }
              }
              if (ok) { matched = true; break; }
            }
            if (matched) {
              for (size_t k = i; k < j; ++k) (*out_verified)[k] = true;
            } else {
              bool has_poly = false;
              for (char32_t ch : sub) if (lex.polyphone_chars.count(ch)) { has_poly = true; break; }
              if (has_poly) *out_wr_pen += kUnseen;
            }
          }
        }
      }
      j = i;
    }
  }

  static bool score_reranker_batch(RerankState &st, Model &r, const Model *s1_lex, const u32string &history,
                                   bool history_clipped, int ctx_chars, int s1_ctx_chars, float reading_w,
                                   const string &zrm, const u32string &rime_words, const vector<u32string> &cands,
                                   RerankBatchResult *res) {
    auto t0 = std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> rr_lock(g_rr_mutex);
    *res = RerankBatchResult{};
    vector<u32string> all_cands = cands;
    std::unordered_set<u32string> seen_all(cands.begin(), cands.end());

    // Optional pause-time character-LM co-scorer (`r.co_char`, e.g. Nova-1 Large-v2):
    // expands complementary Beam-28 + boundary word substitutions on background thread, then co-scores all candidates!
    if (r.co_char && s1_lex && !zrm.empty() && zrm.size() % 2 == 0) {
      Model &co = *r.co_char;
      const size_t n_syl = zrm.size() / 2;
      co.lm.truncate(0);
      int co_root = co.lm.add(-1, co.cls);
      auto t_hist = context_helpers::trailing_history(history, (size_t)std::max(0, s1_ctx_chars), false);
      for (char32_t c : t_hist) {
        char32_t lc = (c >= U'A' && c <= U'Z') ? (c + 32) : c;
        auto vit = co.vocab.find(lc);
        co_root = co.lm.add(co_root, vit == co.vocab.end() ? co.unk : vit->second);
      }
      if (co_root >= 0) co.lm.flush(/*only_last_logits=*/true);
      std::unordered_map<u32string, int> pref_nodes;
      auto get_co_node = [&](auto &self, const u32string &pref) -> int {
        if (pref.empty()) return co_root;
        auto it = pref_nodes.find(pref);
        if (it != pref_nodes.end()) return it->second;
        int p = self(self, pref.substr(0, pref.size() - 1));
        if (p < 0) return -1;
        char32_t lc = (pref.back() >= U'A' && pref.back() <= U'Z') ? (pref.back() + 32) : pref.back();
        auto vit = co.vocab.find(lc);
        int nd = co.lm.add(p, vit == co.vocab.end() ? co.unk : vit->second);
        if (nd >= 0) pref_nodes.emplace(pref, nd);
        return nd;
      };

      const int co_beam_w = 16;
      vector<Beam> cur_beam{{U"", 0.f}};
      bool beam_ok = (co_root >= 0);
      for (size_t step = 0; beam_ok && step < n_syl; ++step) {
        for (const auto &b : cur_beam)
          if (get_co_node(get_co_node, b.text) < 0) { beam_ok = false; break; }
        if (!beam_ok) break;
        co.lm.flush();
        string code2 = zrm.substr(2 * step, 2);
        auto ait = s1_lex->allowed.find(code2);
        if (ait == s1_lex->allowed.end() || ait->second.empty()) { beam_ok = false; break; }
        vector<Beam> nxt;
        nxt.reserve(co_beam_w + 1);
        for (const auto &b : cur_beam) {
          int parent = get_co_node(get_co_node, b.text);
          for (const auto &[_, ch] : ait->second) {
            char32_t lc = (ch >= U'A' && ch <= U'Z') ? (ch + 32) : ch;
            auto vit = co.vocab.find(lc);
            int tid = vit == co.vocab.end() ? co.unk : vit->second;
            float s = b.score + co.lm.logp(parent, tid) + reading_w * s1_lex->reading_lp(code2, ch);
            if ((int)nxt.size() == co_beam_w && s <= nxt.back().score) continue;
            u32string txt = b.text;
            txt.push_back(ch);
            auto at = std::upper_bound(nxt.begin(), nxt.end(), s, [](float v, const Beam &x) { return v > x.score; });
            nxt.insert(at, {std::move(txt), s});
            if ((int)nxt.size() > co_beam_w) nxt.pop_back();
          }
        }
        cur_beam.swap(nxt);
        if (cur_beam.empty()) beam_ok = false;
      }

      if (beam_ok && !cur_beam.empty()) {
        vector<string> zkeys(n_syl);
        for (size_t i = 0; i < n_syl; ++i) zkeys[i] = zrm.substr(2 * i, 2);

        // Pick `co_winner` with word_reading_penalty applied to `cur_beam`
        float best_co_tot = -INFINITY;
        for (const auto &b : cur_beam) {
          int nw_tmp = 0; float wr_pen = 0.f; vector<bool> vmask;
          analyze_candidate_words(*s1_lex, b.text, &rime_words, &zkeys, nullptr, &nw_tmp, &wr_pen, &vmask);
          if (b.score + wr_pen > best_co_tot) {
            best_co_tot = b.score + wr_pen;
            res->co_winner = b.text;
          }
        }

        vector<u32string> co_pool;
        std::unordered_set<u32string> seen_co;
        auto add_co = [&](const u32string &s) {
          if (s.size() == n_syl && co_pool.size() < 34 && seen_co.insert(s).second) {
            co_pool.push_back(s);
            if (seen_all.insert(s).second) {
              all_cands.push_back(s);
              res->extra_cands.push_back(s);
            }
          }
        };
        add_co(res->co_winner);
        for (size_t i = 0; i < cur_beam.size() && i < 21; ++i) add_co(cur_beam[i].text);

        // Boundary-aligned `code_lex` word substitutions on `co_winner`
        if (!s1_lex->code_lex.empty() && !s1_lex->lexicon.empty() && s1_lex->lexicon_log_total > 0 &&
            res->co_winner.size() == n_syl) {
          const u32string &base = res->co_winner;
          vector<double> bdp(n_syl + 1, -1e30);
          vector<size_t> bprev(n_syl + 1, 0);
          bdp[0] = 0.0;
          for (size_t i = 0; i < n_syl; ++i) {
            if (bdp[i] < -1e29) continue;
            for (size_t j = i + 1; j <= std::min(n_syl, i + (size_t)4); ++j) {
              auto it = s1_lex->lexicon.find(base.substr(i, j - i));
              double w = (it != s1_lex->lexicon.end()) ? (std::log((double)it->second) - s1_lex->lexicon_log_total)
                                                       : (j == i + 1 ? -s1_lex->lexicon_log_total - 2.0 : -1e30);
              if (w > -1e29 && bdp[i] + w > bdp[j]) { bdp[j] = bdp[i] + w; bprev[j] = i; }
            }
          }
          vector<bool> is_cut(n_syl + 1, false);
          is_cut[0] = is_cut[n_syl] = true;
          for (size_t j = n_syl; j > 0; j = bprev[j]) is_cut[bprev[j]] = true;
          struct SubCand { float gain; u32string s; };
          vector<SubCand> wsubs;
          for (size_t i = 0; i < n_syl; ++i) {
            if (!is_cut[i]) continue;
            for (size_t L = 2; L <= 4 && i + L <= n_syl; ++L) {
              if (!is_cut[i + L]) continue;
              auto it = s1_lex->code_lex.find(zrm.substr(2 * i, 2 * L));
              if (it == s1_lex->code_lex.end()) continue;
              u32string cur_sub = base.substr(i, L);
              float cur_lp = (float)(bdp[i + L] - bdp[i]);
              for (size_t wi = 0; wi < it->second.size() && wi < 4; ++wi) {
                const auto &[lp, w] = it->second[wi];
                if (w != cur_sub && lp > -14.5f)
                  wsubs.push_back({lp - cur_lp, base.substr(0, i) + w + base.substr(i + L)});
              }
            }
          }
          std::sort(wsubs.begin(), wsubs.end(), [](const SubCand &a, const SubCand &b) { return a.gain > b.gain; });
          int added_w = 0;
          for (const auto &sc : wsubs) {
            if (added_w >= 8 || co_pool.size() >= 34) break;
            size_t prev_sz = co_pool.size();
            add_co(sc.s);
            if (co_pool.size() > prev_sz) ++added_w;
          }
        }

        // Recombination `co_winner` X `cur_beam[0..4]`
        for (size_t bi = 0, added_x = 0; bi < cur_beam.size() && bi < 5 && added_x < 4; ++bi) {
          const u32string &b = cur_beam[bi].text;
          if (b.size() != n_syl || b == res->co_winner) continue;
          vector<size_t> diffs;
          for (size_t i = 0; i < n_syl; ++i) if (res->co_winner[i] != b[i]) diffs.push_back(i);
          if (diffs.size() < 2) continue;
          for (size_t pos : diffs) {
            if (added_x >= 4 || co_pool.size() >= 34) break;
            u32string cx = res->co_winner; cx[pos] = b[pos];
            size_t prev_sz = co_pool.size();
            add_co(cx);
            if (co_pool.size() > prev_sz) ++added_x;
          }
        }

        // Score ALL `all_cands` in `co.lm` (including `co.punct_ids` clause-end `eos_lp`!)
        vector<int> end_nodes(all_cands.size(), -1);
        for (size_t i = 0; i < all_cands.size(); ++i) end_nodes[i] = get_co_node(get_co_node, all_cands[i]);
        co.lm.flush();
        for (size_t i = 0; i < all_cands.size(); ++i) {
          const u32string &s = all_cands[i];
          if (s.size() != n_syl) continue;
          int nw_tmp = 0; float wr_pen = 0.f; vector<bool> vmask;
          analyze_candidate_words(*s1_lex, s, &rime_words, &zkeys, nullptr, &nw_tmp, &wr_pen, &vmask);
          float sum = 0.f;
          bool ok = true;
          for (size_t k = 0; k < n_syl; ++k) {
            int p = (k == 0) ? co_root : get_co_node(get_co_node, s.substr(0, k));
            if (p < 0) { ok = false; break; }
            char32_t lc = (s[k] >= U'A' && s[k] <= U'Z') ? (s[k] + 32) : s[k];
            auto vit = co.vocab.find(lc);
            int tid = vit == co.vocab.end() ? co.unk : vit->second;
            bool iw = vmask[k] || (rime_words.size() == n_syl && rime_words[k] == s[k]);
            bool clamp = (tid == co.unk && !iw) || (!iw && s1_lex->is_rare(zkeys[k], s[k]));
            float lp = co.lm.logp(p, tid);
            sum += clamp ? std::min(lp, kUnseen) : lp;
          }
          if (!ok) continue;
          if (end_nodes[i] >= 0 && !co.punct_ids.empty()) {
            float mx = -1e30f;
            vector<float> plps(co.punct_ids.size());
            for (size_t pi = 0; pi < co.punct_ids.size(); ++pi) {
              plps[pi] = co.lm.logp(end_nodes[i], co.punct_ids[pi]);
              if (plps[pi] > mx) mx = plps[pi];
            }
            double z = 0.0;
            for (float v : plps) z += std::exp((double)(v - mx));
            sum += kCharEosWeight * (mx + (float)std::log(z));
          }
          res->co_scores.emplace(s, sum);
        }
      }
    }

    vector<int> want{r.cls};
    // Prepend `\n` after BOS (`NL` root de-biasing) to eliminate web-title/headline prior at position 0.
    if (!r.nl_toks.empty()) want.insert(want.end(), r.nl_toks.begin(), r.nl_toks.end());
    size_t chars = (size_t)std::max(0, ctx_chars);
    size_t budget = (size_t)std::max(0, std::min(r.lm.max_pos(), 3072) - 512);
    auto ctx_ids = context_helpers::context_tokens(r.tok, history, chars, budget, history_clipped);
    // Avoid stray trailing ASCII space before pure-Han candidates (causes BPE boundary penalty in Qwen3).
    bool all_non_ascii = !all_cands.empty();
    for (const auto &c : all_cands)
      if (c.empty() || c[0] < 0x80) { all_non_ascii = false; break; }
    if (all_non_ascii && !history.empty() && history.back() == U' ') {
      u32string trimmed = history;
      while (!trimmed.empty() && trimmed.back() == U' ') trimmed.pop_back();
      ctx_ids = context_helpers::context_tokens(r.tok, trimmed, chars, budget, history_clipped);
    }
    want.insert(want.end(), ctx_ids.begin(), ctx_ids.end());

    const void *owner_tag = static_cast<const void *>(&st);
    if (r.owner != owner_tag || st.last_model != &r || st.ctx_tokens != want) {
      if (r.lm.is_hybrid()) {
        if (!r.lm.set_hybrid_context(want)) return false;
        st.ctx_tail = (int)want.size() - 1;
      } else {
        r.lm.truncate(0);
        int parent = -1;
        for (int t : want) {
          parent = r.lm.add(parent, t);
          if (parent < 0) return false;
        }
        r.lm.flush(/*only_last_logits=*/true);
        st.ctx_tail = parent;
      }
      r.owner = owner_tag;
      st.last_model = &r;
      st.ctx_tokens = want;
    }

    if (r.lm.is_hybrid()) {
      vector<vector<int>> batch;
      batch.reserve(all_cands.size());
      for (const auto &c : all_cands) batch.push_back(r.tok.encode(encode(c)));
      vector<float> scores;
      if (!r.lm.score_hybrid_candidates(batch, &scores) || scores.size() != all_cands.size()) return false;
      for (size_t i = 0; i < all_cands.size(); ++i) res->s2_scores[all_cands[i]] = scores[i];
    } else {
      r.lm.truncate((int)st.ctx_tokens.size());
      context_helpers::TokenPrefixes tp;
      vector<vector<int>> seqs;
      seqs.reserve(all_cands.size());
      size_t fit = 0;
      const bool use_eos = !r.punct_ids.empty();
      for (const auto &c : all_cands) {
        auto ids = r.tok.encode(encode(c));
        const size_t add_len = use_eos ? ids.size() : (ids.size() > 1 ? ids.size() - 1 : 0);
        if (add_len > 0) {
          vector<context_helpers::Piece> pieces;
          pieces.reserve(add_len);
          for (size_t k = 0; k < add_len; ++k) pieces.push_back({ids[k], 0, 0});
          if (tp.add(r.lm, st.ctx_tail, pieces) < 0) break;  // tree full: score candidates that fit
        }
        seqs.push_back(std::move(ids));
        ++fit;
      }
      if (fit < 2) return false;
      r.lm.flush();
      for (size_t i = 0; i < fit; ++i) {
        const auto &ids = seqs[i];
        int nd = st.ctx_tail;
        float sum = 0.f;
        for (size_t k = 0; k < ids.size(); ++k) {
          sum += r.lm.logp(nd, ids[k]);
          if (use_eos || k + 1 < ids.size()) {
            nd = tp.child(nd, ids[k]);
            if (nd < 0) return false;
          }
        }
        if (use_eos && !ids.empty()) {
          float mx = -1e30f;
          vector<float> plps(r.punct_ids.size());
          for (size_t pi = 0; pi < r.punct_ids.size(); ++pi) {
            plps[pi] = r.lm.logp(nd, r.punct_ids[pi]);
            if (plps[pi] > mx) mx = plps[pi];
          }
          double z_eos = 0.0;
          for (float v : plps) z_eos += std::exp((double)(v - mx));
          float eos_val = mx + (float)std::log(z_eos);
          res->s2_eos[all_cands[i]] = eos_val;
          sum += kRerankEosWeight * eos_val;
        }
        res->s2_scores[all_cands[i]] = sum;
      }
    }
    res->ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    return true;
  }

  void ensure_rerank_worker() {
    if (rr_state_) return;
    rr_state_ = std::make_shared<RerankState>();
    auto st = rr_state_;
    rr_thread_ = std::thread([st] {
      for (;;) {
        RerankJob job;
        {
          std::unique_lock<std::mutex> lk(st->mu);
          st->cv_job.wait(lk, [&] { return st->stop || st->has_pending; });
          if (st->stop) break;
          job = std::move(st->pending);
          st->has_pending = false;
          if (job.gen != st->gen) continue;
          st->running = true;
          st->running_key = job.key;
        }
        RerankBatchResult res;
        bool ok = false;
        try {
          ok = job.model && score_reranker_batch(*st, *job.model, job.s1_lex.get(), job.history, job.history_clipped,
                                                 job.ctx_chars, job.s1_ctx_chars, job.reading_w, job.zrm,
                                                 job.rime_words, job.cands, &res);
        } catch (const std::exception &e) {
          log_line(string("reranker score FAILED ") + e.what());
        }
        {
          std::lock_guard<std::mutex> lk(st->mu);
          st->running = false;
          st->running_key.clear();
          if (job.gen == st->gen) {
            if (ok) {
              st->cached_key = std::move(job.key);
              st->failed_key.clear();
              st->cached_res = std::move(res);
            } else {
              st->failed_key = std::move(job.key);
            }
          }
        }
        st->cv_done.notify_all();
      }
    });
  }

  void stop_rerank_worker() {
    if (!rr_state_) return;
    {
      std::lock_guard<std::mutex> lk(rr_state_->mu);
      rr_state_->stop = true;
      rr_state_->gen++;
    }
    rr_state_->cv_job.notify_all();
    if (rr_thread_.joinable()) rr_thread_.join();
    rr_state_.reset();
  }

  static void request_idle_ms(rime::Context *ctx, int ms) {
    if (!ctx || ms <= 0) return;
    string cur_s = ctx->get_property("nova_idle_ms");
    int cur = cur_s.empty() ? 0 : atoi(cur_s.c_str());
    if (cur <= 0 || ms < cur) ctx->set_property("nova_idle_ms", std::to_string(ms));
  }

  // Stage-2 reranking hook: on pause (`is_idle`) or sync mode, builds a strict-superset candidate pool
  // (`Stage-1 Beam U Rime 500k lattice/block alts U lexicon word subs U beam-winner crossover U 1-char left-logit grafts`),
  // scores them with `NL` de-biasing + clause-end `eos_lp`, and selects the multi-signal MAP winner `rr_winner`.
  bool maybe_rerank_stage2(Model &m, rime::Context *ctx, const vector<Block> &blocks, const u32string &top,
                           const u32string &given, const vector<u32string> &sentences, const u32string &words,
                           const vector<string> &keys, const AltMap &alts,
                           const vector<std::pair<size_t, Block *>> &recent, bool no_typo, bool can_repick,
                           std::unordered_map<u32string, float> *scored, u32string *rr_winner,
                           u32string *s1_winner_out, string *rr_dbg) {
    if (m.general || !can_repick || (int)keys.size() < reranker_min_syllables_ || scored->size() < 2) return false;
    for (const auto &b : blocks)
      if (b.aux || b.focus) return false;
    auto rr = reranker_ready();
    if (!rr) return false;

    const string inp = ctx ? ctx->input() : "";
    const bool sync_mode = reranker_sync_ || reranker_idle_ms_ <= 0;
    const bool is_idle = ctx && !inp.empty() && ctx->get_property("nova_idle_state") == inp;
    // Fast-exit during active typing (`!is_idle`) so keystroke latency stays 100% untouched (<4ms)!
    if (!sync_mode && !is_idle) {
      if (rr_state_) {
        std::lock_guard<std::mutex> lk(rr_state_->mu);
        rr_state_->gen++;  // invalidate any stale in-flight job from previous keystrokes
      }
      request_idle_ms(ctx, reranker_idle_ms_);
      return false;
    }

    // 1. Compute `s1_winner`: the exact sentence Stage-1 would output (honoring `de`, `repick_tau_`, `tail_real_word_guard`).
    u32string s1_winner = top;
    {
      auto sit_dec = scored->find(s1_winner);
      if (sit_dec != scored->end()) {
        float mine = sit_dec->second;
        const u32string dec = s1_winner;
        for (const auto &[k, blk] : recent) {
          float most = -INFINITY;
          for (char32_t c : kDe) {
            u32string v = dec;
            v[k] = c;
            auto it = scored->find(v);
            if (c == dec[k] || it == scored->end()) continue;
            if (c != U'的' && k + 1 == dec.size()) continue;
            if (it->second > mine + (c == U'的' ? de_margin_plain_ : de_margin_) && it->second > most) {
              most = it->second;
              s1_winner[k] = c;
            }
          }
        }
      }
      float s1_best = -INFINITY;
      for (const auto &[s, v] : *scored) s1_best = std::max(s1_best, v);
      double s1_z = 0.0;
      for (const auto &[s, v] : *scored) s1_z += std::exp((double)(v - s1_best));
      if (s1_z > 0.0) {
        for (const auto &blk : blocks) {
          if (blk.chosen || blk.aux || blk.abbr || (blk.frozen && !repick_frozen_)) continue;
          std::unordered_map<u32string, double> mass;
          std::unordered_map<u32string, std::pair<double, u32string>> shown;
          for (const auto &[s, v] : *scored) {
            if (s.size() != s1_winner.size()) continue;
            u32string part = s.substr(blk.a, blk.b - blk.a);
            double w = std::exp((double)(v - s1_best)) / s1_z;
            u32string cls = norm(part);
            mass[cls] += w;
            auto &sh = shown[cls];
            if (w > sh.first) sh = {w, part};
          }
          u32string cur = s1_winner.substr(blk.a, blk.b - blk.a), mine = norm(cur);
          double conf = mass[mine], alt_mass = 0.0;
          u32string alt;
          for (const auto &[cls, w] : mass)
            if (cls != mine && w > alt_mass) {
              alt_mass = w;
              alt = shown[cls].second;
            }
          if (alt.size() == cur.size()) {
            for (size_t k = 0; k < cur.size(); ++k)
              if (alt[k] != cur[k] && norm(u32string(1, alt[k])) == norm(u32string(1, cur[k]))) alt[k] = cur[k];
          }
          const bool is_tail = (&blk == &blocks.back() && no_typo);
          const bool real_to_scatter = cur.size() >= 2 && !m.lexicon.empty() &&
                                       m.lexicon.count(cur) > 0 && m.lexicon.count(alt) == 0;
          const bool tail_guard = is_tail && real_to_scatter;
          const bool mid_scatter_guard = !is_tail && real_to_scatter && !(conf < 0.05 && alt_mass > 0.70);
          const bool user_ok = !blk.user || (!m.lexicon.empty() && m.lexicon.count(cur) > 0 &&
                                             m.lexicon.count(alt) > 0 && conf < 0.05 && alt_mass > 0.85);
          if (user_ok && !tail_guard && !mid_scatter_guard && alt.size() == cur.size() && conf < repick_tau_ && alt_mass > conf) {
            s1_winner.replace(blk.a, cur.size(), alt);
          }
        }
      }
    }

    // 2. Build strict-superset candidate pool up to `reranker_topk_` (default 36).
    const size_t max_pool = (size_t)reranker_topk_;
    const size_t n_syl = keys.size();
    vector<std::pair<float, u32string>> ranked;
    ranked.reserve(scored->size());
    for (const auto &[s, v] : *scored) ranked.emplace_back(v, s);
    std::sort(ranked.begin(), ranked.end(), [](const auto &a, const auto &b) { return a.first > b.first; });

    vector<u32string> cands;
    cands.reserve(max_pool);
    std::unordered_set<u32string> seen_cands;
    auto add_pool = [&](const u32string &s) {
      if (!s.empty() && cands.size() < max_pool && seen_cands.insert(s).second) cands.push_back(s);
    };
    add_pool(s1_winner);
    add_pool(top);
    add_pool(given);
    for (const auto &s : sentences) add_pool(s);
    const size_t base_beam_k = std::min((size_t)22, ranked.size());
    for (size_t i = 0; i < base_beam_k; ++i) add_pool(ranked[i].second);

    // Check if all syllables are plain 2-letter typed codes (no chosen/abbr/fuzzy) for safe candidate synthesis.
    bool plain_2key = alts.empty() && s1_winner.size() == n_syl;
    for (const auto &b : blocks)
      if (b.chosen || b.abbr) plain_2key = false;
    string zrm;
    if (plain_2key) {
      zrm.reserve(2 * n_syl);
      for (const auto &k : keys) {
        if (k.size() != 2) {
          plain_2key = false;
          break;
        }
        zrm += k;
      }
    }

    if (plain_2key && cands.size() < max_pool) {
      // Priority A: Rime 500k `nova_wx` block overview alternatives (`blk.fields[5..6]`) spliced into `s1_winner`!
      for (const auto &blk : blocks) {
        if (blk.user || blk.b <= blk.a) continue;
        const size_t blen = blk.b - blk.a;
        int b_added = 0;
        for (size_t fk = 5; fk < blk.fields.size() && b_added < 2 && cands.size() < max_pool; ++fk) {
          u32string w = decode(split(blk.fields[fk], '\x1f')[0]);
          if (w.size() == blen && w != s1_winner.substr(blk.a, blen)) {
            u32string ns = s1_winner;
            ns.replace(blk.a, blen, w);
            size_t prev_sz = cands.size();
            add_pool(ns);
            if (cands.size() > prev_sz) ++b_added;
          }
        }
      }

      // Priority B: Boundary-aligned multi-char `m.code_lex` word substitutions (L=2..4, up to 8). Kept exactly as
      // evaluated on VERDICT 5051 (tools/rerank-fit/README.md): only whole-word spans on the base's lexicon cut or on
      // block boundaries; a span that cuts through a word has no comparable current score, so it is not proposed.
      vector<u32string> bases{s1_winner};
      if (!ranked.empty() && ranked[0].second.size() == n_syl && ranked[0].second != s1_winner)
        bases.push_back(ranked[0].second);
      if (!m.code_lex.empty() && !m.lexicon.empty() && m.lexicon_log_total > 0) {
        struct SubCand { float gain; u32string s; };
        vector<SubCand> wsubs;
        for (size_t bi = 0; bi < bases.size(); ++bi) {
          const u32string &base = bases[bi];
          vector<double> bdp(n_syl + 1, -1e30);
          vector<size_t> bprev(n_syl + 1, 0);
          bdp[0] = 0.0;
          for (size_t i = 0; i < n_syl; ++i) {
            if (bdp[i] < -1e29) continue;
            for (size_t j = i + 1; j <= std::min(n_syl, i + (size_t)4); ++j) {
              auto it = m.lexicon.find(base.substr(i, j - i));
              double w = (it != m.lexicon.end()) ? (std::log((double)it->second) - m.lexicon_log_total)
                                                 : (j == i + 1 ? -m.lexicon_log_total - 2.0 : -1e30);
              if (w > -1e29 && bdp[i] + w > bdp[j]) {
                bdp[j] = bdp[i] + w;
                bprev[j] = i;
              }
            }
          }
          vector<bool> is_cut(n_syl + 1, false);
          is_cut[0] = is_cut[n_syl] = true;
          for (size_t j = n_syl; j > 0; j = bprev[j]) is_cut[bprev[j]] = true;
          // Also mark Rime's block boundaries as valid substitution cuts!
          for (const auto &blk : blocks) {
            if (blk.a <= n_syl) is_cut[blk.a] = true;
            if (blk.b <= n_syl) is_cut[blk.b] = true;
          }
          for (size_t i = 0; i < n_syl; ++i) {
            if (!is_cut[i]) continue;
            for (size_t L = 2; L <= 4 && i + L <= n_syl; ++L) {
              if (!is_cut[i + L]) continue;
              auto it = m.code_lex.find(zrm.substr(2 * i, 2 * L));
              if (it == m.code_lex.end()) continue;
              u32string cur_sub = base.substr(i, L);
              float cur_lp = (float)(bdp[i + L] - bdp[i]);
              for (size_t wi = 0; wi < it->second.size() && wi < 4; ++wi) {
                const auto &[lp, w] = it->second[wi];
                if (w != cur_sub && lp > -14.5f)
                  wsubs.push_back({(lp - cur_lp) - 0.8f * (float)bi, base.substr(0, i) + w + base.substr(i + L)});
              }
            }
          }
        }
        std::sort(wsubs.begin(), wsubs.end(), [](const SubCand &a, const SubCand &b) { return a.gain > b.gain; });
        int added_w = 0;
        for (const auto &sc : wsubs) {
          if (added_w >= 8 || cands.size() >= max_pool) break;
          size_t prev_sz = cands.size();
          add_pool(sc.s);
          if (cands.size() > prev_sz) ++added_w;
        }
      }

      // Priority C: Beam-to-Winner Recombination (`s1_winner` X `ranked[0..5]`, up to 5)
      {
        int added_x = 0;
        for (size_t bi = 0; bi < ranked.size() && bi < 6 && added_x < 5; ++bi) {
          const u32string &b = ranked[bi].second;
          if (b.size() != n_syl || b == s1_winner) continue;
          vector<size_t> diffs;
          for (size_t i = 0; i < n_syl; ++i)
            if (s1_winner[i] != b[i]) diffs.push_back(i);
          if (diffs.size() < 2) continue;
          for (size_t pos : diffs) {
            if (added_x >= 5 || cands.size() >= max_pool) break;
            u32string crossed = s1_winner;
            crossed[pos] = b[pos];
            size_t prev_sz = cands.size();
            add_pool(crossed);
            if (cands.size() > prev_sz) ++added_x;
          }
        }
      }

      // Priority D: K-best `m.code_lex` Viterbi (`K = 2`)
      if (!m.code_lex.empty() && cands.size() < max_pool) {
        vector<vector<std::pair<float, u32string>>> dp(n_syl + 1);
        dp[0].push_back({0.f, U""});
        for (size_t i = 0; i < n_syl; ++i) {
          if (dp[i].empty()) continue;
          for (size_t L = 1; L <= 6 && i + L <= n_syl; ++L) {
            auto it = m.code_lex.find(zrm.substr(2 * i, 2 * L));
            if (it == m.code_lex.end()) continue;
            for (size_t wi = 0; wi < it->second.size() && wi < 4; ++wi) {
              const auto &[w_lp, w] = it->second[wi];
              for (const auto &[psc, ptxt] : dp[i]) dp[i + L].push_back({psc + w_lp - 2.4f, ptxt + w});
            }
          }
          if (i + 1 <= n_syl && !dp[i + 1].empty()) {
            auto &vec = dp[i + 1];
            std::sort(vec.begin(), vec.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
            vector<std::pair<float, u32string>> keep;
            for (auto &item : vec) {
              bool dup = false;
              for (const auto &k : keep)
                if (k.second == item.second) {
                  dup = true;
                  break;
                }
              if (!dup) {
                keep.push_back(std::move(item));
                if (keep.size() == 5) break;
              }
            }
            vec.swap(keep);
          }
        }
        for (size_t k = 0; k < dp[n_syl].size() && k < 2; ++k) add_pool(dp[n_syl][k].second);
      }

      // Priority E: Contextual 1-Char Left-Logit Grafts on `s1_winner` (`d1 > -2.0f`, remaining slots)
      if (!m.mixed_bpe && cands.size() < max_pool) {
        bool pref_ok = true;
        for (size_t k = 1; k < n_syl; ++k)
          if (node(m, s1_winner.substr(0, k)) < 0) {
            pref_ok = false;
            break;
          }
        if (pref_ok) {
          m.flush();
          struct SubCand { float gain; u32string s; };
          vector<SubCand> csubs;
          for (size_t i = 0; i < n_syl; ++i) {
            const string &code = keys[i];
            auto ait = m.allowed.find(code);
            if (ait == m.allowed.end()) continue;
            int pnode = node(m, s1_winner.substr(0, i));
            if (pnode < 0) continue;
            float base_step = m.lm.logp(pnode, token(m, s1_winner[i])) + (float)reading_w_ * m.reading_lp(code, s1_winner[i]);
            char32_t best_c1 = 0;
            float best_d1 = -1e9f;
            for (const auto &[tid, ch] : ait->second) {
              if (ch == s1_winner[i]) continue;
              float d = (m.lm.logp(pnode, tid) + (float)reading_w_ * m.reading_lp(code, ch)) - base_step;
              if (d > best_d1) {
                best_d1 = d;
                best_c1 = ch;
              }
            }
            if (best_c1 && best_d1 > -2.0f) {
              u32string ns = s1_winner;
              ns[i] = best_c1;
              csubs.push_back({best_d1, std::move(ns)});
            }
          }
          std::sort(csubs.begin(), csubs.end(), [](const SubCand &a, const SubCand &b) { return a.gain > b.gain; });
          for (const auto &sc : csubs) {
            if (cands.size() >= max_pool) break;
            add_pool(sc.s);
          }
        }
      }
    }
    // Fill any remaining slots up to `max_pool` from `ranked`
    for (size_t i = base_beam_k; i < ranked.size() && cands.size() < max_pool; ++i) add_pool(ranked[i].second);

    // Ensure every candidate in `cands` has an exact Stage-1 score in `*scored`
    bool need_s1_flush = false;
    for (const auto &c : cands) {
      if (scored->count(c)) continue;
      bool ok = true;
      if (m.mixed_bpe) {
        if (node(m, c) < 0) ok = false;
      } else {
        for (size_t k = 1; k < c.size(); ++k)
          if (node(m, c.substr(0, k)) < 0) {
            ok = false;
            break;
          }
      }
      if (ok) need_s1_flush = true;
    }
    if (need_s1_flush) m.flush();
    vector<u32string> valid_cands;
    valid_cands.reserve(cands.size());
    for (const auto &c : cands) {
      if (!scored->count(c)) {
        float sc = score(m, c, &words, &keys, &alts);
        if (!std::isfinite(sc)) continue;
        scored->emplace(c, sc);
      }
      valid_cands.push_back(c);
    }
    cands.swap(valid_cands);
    if (cands.size() < 2) return false;

    // Cache key: trailing context + candidate list
    size_t ctx_from = history_.size() > (size_t)reranker_context_chars_
                          ? history_.size() - (size_t)reranker_context_chars_
                          : 0;
    string rr_key = encode(history_.substr(ctx_from));
    rr_key.push_back('\x1e');
    if (rr->co_char && !m.mixed_bpe && plain_2key) {
      rr_key += zrm;
      rr_key.push_back('\x1d');
    }
    for (const auto &c : cands) {
      rr_key += encode(c);
      rr_key.push_back('\x1f');
    }

    const bool allow_co_char = (rr->co_char != nullptr && !m.mixed_bpe && !m.general && plain_2key);
    std::shared_ptr<const Model> s1_lex_ptr = (allow_co_char && g_model.get() == &m) ? g_model : nullptr;
    const string co_zrm = allow_co_char ? zrm : "";

    auto apply_blend = [&](const RerankBatchResult &res) {
      vector<u32string> eval_cands = cands;
      for (const auto &ec : res.extra_cands) eval_cands.push_back(ec);

      // Add full candidate nodes (for `extra_cands` Stage-1 scores and `m.punct_ids` clause-end `s1_eos`)
      bool need_flush = false;
      vector<int> s1_end_nodes(eval_cands.size(), -1);
      if (!m.mixed_bpe && !m.general) {
        for (size_t i = 0; i < eval_cands.size(); ++i) {
          const u32string &c = eval_cands[i];
          bool ok = true;
          for (size_t k = 1; k <= c.size(); ++k) {
            int nd = node(m, c.substr(0, k));
            if (nd < 0) { ok = false; break; }
            if (k == c.size()) s1_end_nodes[i] = nd;
          }
          if (ok) need_flush = true;
        }
        if (need_flush) m.flush();
      }

      const bool dual_mode = !res.co_scores.empty() && !m.mixed_bpe && !m.general;
      // `reranker_weight` (rw) scales the reranker's own evidence in every fusion below: 1.0 is the evaluated
      // setting, larger trusts the reranker more, smaller trusts the main model more, 0 disables Stage-2 (has_rr).
      // The main-model weights are the values the fusion was tuned with at rw = 1.0.
      const float rw = (float)reranker_w_;
      const float w_med = dual_mode ? (0.35f / 1.15f) : 0.60f;
      const float w_lg = dual_mode ? (0.20f / 1.15f) : 0.f;
      const float w_rd = 0.85f;
      const float w_wp = dual_mode ? (0.85f * 0.15f) : 0.15f;

      static const string kEmpty;
      struct BlendRow {
        u32string c;
        float s2_tot = 0.f;
        float s2_nl = 0.f;
        float eos_nl = 0.f;
        float med_lm = 0.f;
        float rd_full = 0.f;
        float lg_lm = 0.f;
        int nw = 0;
        bool is_s1 = false;
      };
      vector<BlendRow> rows;
      rows.reserve(eval_cands.size());
      for (size_t idx = 0; idx < eval_cands.size(); ++idx) {
        const u32string &c = eval_cands[idx];
        auto it2 = res.s2_scores.find(c);
        if (it2 == res.s2_scores.end()) continue;

        int nw = (int)c.size();
        float wr_pen = 0.f;
        vector<bool> vmask;
        analyze_candidate_words(m, c, &words, &keys, &alts, &nw, &wr_pen, &vmask);

        float rd_chars = 0.f;
        float med_lm = 0.f;
        bool med_ok = true;
        if (!m.mixed_bpe && !m.general && c.size() == keys.size()) {
          for (size_t k = 0; k < c.size(); ++k) {
            int p = node(m, c.substr(0, k));
            if (p < 0) { med_ok = false; break; }
            int tok = token(m, c[k]);
            float lp = m.lm.logp(p, tok);
            bool in_w = vmask[k] || (k < words.size() && words[k] == c[k]);
            bool typed = !in_w && keys[k].size() == 2;
            float fpen = 0.f;
            const string &rcode = typed ? resolve_reading(m, keys[k], c[k], &alts, &fpen) : kEmpty;
            bool unseen = (tok == m.unk && is_han(c[k]) && !in_w);
            bool rare = typed && m.is_rare(rcode, c[k]);
            med_lm += (unseen || rare) ? std::min(lp, kUnseen) : lp;
            if (typed) rd_chars += m.reading_lp(rcode, c[k]) - fpen / (float)std::max(0.1, reading_w_);
          }
          if (med_ok && s1_end_nodes[idx] >= 0 && !m.punct_ids.empty()) {
            float mx = -1e30f;
            vector<float> plps(m.punct_ids.size());
            for (size_t pi = 0; pi < m.punct_ids.size(); ++pi) {
              plps[pi] = m.lm.logp(s1_end_nodes[idx], m.punct_ids[pi]);
              if (plps[pi] > mx) mx = plps[pi];
            }
            double z_e = 0.0;
            for (float v : plps) z_e += std::exp((double)(v - mx));
            med_lm += kCharEosWeight * (mx + (float)std::log(z_e));
          }
        } else {
          auto it1 = scored->find(c);
          if (it1 == scored->end()) continue;
          for (size_t k = 0; k < c.size() && k < keys.size(); ++k) {
            bool in_w = vmask[k] || (k < words.size() && words[k] == c[k]);
            if (!in_w && keys[k].size() == 2) {
              float fpen = 0.f;
              const string &rcode = resolve_reading(m, keys[k], c[k], &alts, &fpen);
              rd_chars += m.reading_lp(rcode, c[k]);
            }
          }
          med_lm = it1->second - (float)reading_w_ * rd_chars - wr_pen;
        }
        if (!med_ok) continue;

        float lg_lm = 0.f;
        if (dual_mode) {
          auto it_co = res.co_scores.find(c);
          if (it_co == res.co_scores.end()) continue;
          lg_lm = it_co->second;
        }
        float eos_nl = 0.f;
        if (auto ite = res.s2_eos.find(c); ite != res.s2_eos.end()) eos_nl = ite->second;
        float s2_nl = it2->second - kRerankEosWeight * eos_nl;
        rows.push_back({c, it2->second, s2_nl, eos_nl, med_lm, rd_chars + wr_pen, lg_lm, nw, c == s1_winner});
      }
      if (rows.empty()) return false;

      std::unordered_map<u32string, float> blended;
      blended.reserve(rows.size());
      float best_sc = -INFINITY;
      u32string best_c;

      // Calibrated 5-fold eval0 CV linear fusion for general-BPE Stage-2 rerankers:
      //   - <=1024D single-reranker (Nova-1 Large 0.6B / Qwen2.5-0.5B)
      //   - >1024D single-reranker (Nova-1 Ultra 1.7B, VERDICT Daily19 91.83%+, r3 95.60%)
      //   - >1024D dual-mode (`co_char.gguf` + Nova-1 Ultra 1.7B, VERDICT 5051 Cal 90.31%, Daily19 92.31%)
      const bool use_calibrated_single =
          !dual_mode && !m.mixed_bpe && !m.general && !rr->lm.is_hybrid() &&
          !res.s2_eos.empty() && rows.size() >= 2;
      const bool use_calibrated_dual =
          dual_mode && !m.mixed_bpe && !m.general && !rr->lm.is_hybrid() && rr->lm.d_model() > 1024 &&
          !res.s2_eos.empty() && rows.size() >= 2;
      if (use_calibrated_single) {
        const bool is_ultra = rr->lm.d_model() > 1024;
        const size_t nr = rows.size();
        float s2_nl_max = -1e30f, eos_max = -1e30f, med_max = -1e30f, rd_max = -1e30f, s2_tot_max = -1e30f;
        int nw_min = 1 << 20;
        for (const auto &r : rows) {
          s2_nl_max = std::max(s2_nl_max, r.s2_nl);
          eos_max = std::max(eos_max, r.eos_nl);
          med_max = std::max(med_max, r.med_lm);
          rd_max = std::max(rd_max, r.rd_full);
          s2_tot_max = std::max(s2_tot_max, r.s2_tot);
          nw_min = std::min(nw_min, r.nw);
        }
        size_t s2_t1 = 0, s2_t2 = nr, med_t1 = 0, med_t2 = nr;
        for (size_t i = 0; i < nr; ++i) {
          if (rows[i].s2_tot > rows[s2_t1].s2_tot) { s2_t2 = s2_t1; s2_t1 = i; }
          else if (i != s2_t1 && (s2_t2 == nr || rows[i].s2_tot > rows[s2_t2].s2_tot)) { s2_t2 = i; }
          if (rows[i].med_lm > rows[med_t1].med_lm) { med_t2 = med_t1; med_t1 = i; }
          else if (i != med_t1 && (med_t2 == nr || rows[i].med_lm > rows[med_t2].med_lm)) { med_t2 = i; }
        }
        double z_s2_1 = 0.0, z_s2_2 = 0.0, z_m_1 = 0.0, z_m_2 = 0.0;
        for (const auto &r : rows) {
          z_s2_1 += std::exp((double)(r.s2_tot - s2_tot_max));
          z_s2_2 += std::exp((double)(r.s2_tot - s2_tot_max) * 0.5);
          z_m_1 += std::exp((double)(r.med_lm - med_max));
          z_m_2 += std::exp((double)(r.med_lm - med_max) * 0.5);
        }
        const float lz_s2_1 = (float)std::log(z_s2_1 + 1e-30);
        const float lz_s2_2 = (float)std::log(z_s2_2 + 1e-30);
        const float lz_m_1 = (float)std::log(z_m_1 + 1e-30);
        const float lz_m_2 = (float)std::log(z_m_2 + 1e-30);
        bool has_ctx = false;
        for (char32_t ch : history_) {
          if (ch != U' ' && ch != U'\t' && ch != U'\r' && ch != U'\n' && ch != U'　') { has_ctx = true; break; }
        }
        const float no_ctx = has_ctx ? 0.0f : 1.0f;
        const float char_len = std::max(1.0f, (float)rows[0].c.size());

        for (size_t i = 0; i < nr; ++i) {
          const auto &r = rows[i];
          // reranker-derived features are scaled by rw (see above); main-model ones are not
          const float s2_rel = rw * (r.s2_nl - s2_nl_max);
          const float eos_rel = rw * (r.eos_nl - eos_max);
          const float med_rel = r.med_lm - med_max;
          const float rd_rel = r.rd_full - rd_max;
          const float nw_rel = (float)(r.nw - nw_min);
          const float is_s1 = r.is_s1 ? 1.0f : 0.0f;
          const float is_s2_t1 = (i == s2_t1) ? rw : 0.0f;
          const float both_t1 = is_s1 * is_s2_t1;
          const float is_m_t2 = (i == med_t1 || i == med_t2) ? 1.0f : 0.0f;
          const float is_s2_t2 = (i == s2_t1 || i == s2_t2) ? rw : 0.0f;
          const float lsm_s2_1 = rw * ((r.s2_tot - s2_tot_max) - lz_s2_1);
          const float lsm_m_1 = med_rel - lz_m_1;
          const float lsm_s2_2 = rw * (0.5f * (r.s2_tot - s2_tot_max) - lz_s2_2);
          const float lsm_m_2 = 0.5f * med_rel - lz_m_2;

          // Scale by 2.0f so softmax(sc) posterior matches true ~89-91% accuracy for block confidence highlighting.
          const float lin = is_ultra
                                ? (+0.0284f * s2_rel + 0.2854f * eos_rel + 0.0213f * med_rel + 0.0289f * rd_rel -
                                   0.2039f * nw_rel + 0.1171f * is_s1 + 0.0890f * is_s2_t1 + 0.0807f * both_t1 +
                                   0.0638f * is_m_t2 + 0.0484f * is_s2_t2 + 0.1853f * lsm_s2_1 + 0.0213f * lsm_m_1 +
                                   0.0927f * lsm_s2_2 + 0.0107f * lsm_m_2 - 0.0161f * (no_ctx * s2_rel) +
                                   0.0755f * (no_ctx * med_rel) + 0.0237f * (no_ctx * is_s1) +
                                   0.0876f * (s2_rel / char_len) + 0.1086f * (med_rel / char_len))
                                : (+0.001037f * s2_rel + 0.260199f * eos_rel + 0.058881f * med_rel + 0.045323f * rd_rel -
                                   0.229851f * nw_rel + 0.154228f * is_s1 + 0.102679f * is_s2_t1 + 0.077753f * both_t1 +
                                   0.104316f * is_m_t2 + 0.078661f * is_s2_t2 + 0.144136f * lsm_s2_1 + 0.058873f * lsm_m_1 +
                                   0.072068f * lsm_s2_2 + 0.029437f * lsm_m_2 - 0.015905f * (no_ctx * s2_rel) +
                                   0.084094f * (no_ctx * med_rel) + 0.024788f * (no_ctx * is_s1) +
                                   0.102433f * (s2_rel / char_len) + 0.137838f * (med_rel / char_len));
          const float sc = 2.0f * lin;
          blended.emplace(r.c, sc);
          if (sc > best_sc) {
            best_sc = sc;
            best_c = r.c;
          }
        }
      } else if (use_calibrated_dual) {
        const size_t nr = rows.size();
        float s2_nl_max = -1e30f, eos_max = -1e30f, med_max = -1e30f, lg_max = -1e30f, rd_max = -1e30f, s2_tot_max = -1e30f;
        int nw_min = 1 << 20;
        size_t s2_t1 = 0;
        for (size_t i = 0; i < nr; ++i) {
          const auto &r = rows[i];
          s2_nl_max = std::max(s2_nl_max, r.s2_nl);
          eos_max = std::max(eos_max, r.eos_nl);
          med_max = std::max(med_max, r.med_lm + r.rd_full);
          lg_max = std::max(lg_max, r.lg_lm + r.rd_full);
          rd_max = std::max(rd_max, r.rd_full);
          s2_tot_max = std::max(s2_tot_max, r.s2_tot);
          nw_min = std::min(nw_min, r.nw);
          if (r.s2_tot > rows[s2_t1].s2_tot) s2_t1 = i;
        }
        double z_s2 = 0.0, z_med = 0.0, z_lg = 0.0;
        for (const auto &r : rows) {
          z_s2 += std::exp((double)(r.s2_tot - s2_tot_max));
          z_med += std::exp((double)((r.med_lm + r.rd_full) - med_max));
          z_lg += std::exp((double)((r.lg_lm + r.rd_full) - lg_max));
        }
        const float lz_s2 = (float)std::log(z_s2 + 1e-30);
        const float lz_med = (float)std::log(z_med + 1e-30);
        const float lz_lg = (float)std::log(z_lg + 1e-30);
        bool has_ctx = false;
        for (char32_t ch : history_) {
          if (ch != U' ' && ch != U'\t' && ch != U'\r' && ch != U'\n' && ch != U'　') { has_ctx = true; break; }
        }
        const float no_ctx = has_ctx ? 0.0f : 1.0f;
        const float char_len = std::max(1.0f, (float)rows[0].c.size());
        for (size_t i = 0; i < nr; ++i) {
          const auto &r = rows[i];
          const float s2_rel = rw * (r.s2_nl - s2_nl_max);
          const float eos_rel = rw * (r.eos_nl - eos_max);
          const float u_rel = rw * (r.s2_tot - s2_tot_max);
          const float med_rel = (r.med_lm + r.rd_full) - med_max;
          const float lg_rel = (r.lg_lm + r.rd_full) - lg_max;
          const float rd_rel = r.rd_full - rd_max;
          const float nw_rel = (float)(r.nw - nw_min);
          const float is_s1 = r.is_s1 ? 1.0f : 0.0f;
          const float is_17 = (i == s2_t1) ? rw : 0.0f;
          const float sc = 2.0f * (
              +0.0349f * s2_rel + 0.2791f * eos_rel + 0.0078f * med_rel + 0.0509f * lg_rel +
              0.0414f * rd_rel - 0.1772f * nw_rel + 0.0900f * is_s1 + 0.0736f * is_17 +
              0.0592f * (is_s1 * is_17) + 0.1884f * (u_rel - rw * lz_s2) + 0.0078f * (med_rel - lz_med) +
              0.0509f * (lg_rel - lz_lg) + 0.0007f * (no_ctx * u_rel) + 0.0623f * (no_ctx * med_rel) +
              0.0989f * (u_rel / char_len));
          blended.emplace(r.c, sc);
          if (sc > best_sc) {
            best_sc = sc;
            best_c = r.c;
          }
        }
      } else {
        for (const auto &r : rows) {
          float m_bon = dual_mode
                            ? (1.20f * ((r.is_s1 ? 0.70f : 0.f) +
                                        (!res.co_winner.empty() && r.c == res.co_winner ? 0.50f : 0.f)))
                            : (r.is_s1 ? 1.40f : 0.f);
          float sc = rw * r.s2_tot + w_med * r.med_lm + w_lg * r.lg_lm + w_rd * r.rd_full - w_wp * (float)r.nw + m_bon;
          blended.emplace(r.c, sc);
          if (sc > best_sc) {
            best_sc = sc;
            best_c = r.c;
          }
        }
      }
      if (blended.empty()) return false;
      *scored = std::move(blended);
      if (rr_winner) *rr_winner = std::move(best_c);
      if (s1_winner_out) *s1_winner_out = s1_winner;
      if (rr_dbg) {
        char buf[96];
        snprintf(buf, sizeof buf, " rr=%zu/%.1fms", eval_cands.size(), res.ms);
        *rr_dbg = buf;
      }
      return true;
    };

    ensure_rerank_worker();
    // 3. Check cache first (covers both repeated refreshes and async worker completion)
    {
      std::lock_guard<std::mutex> lk(rr_state_->mu);
      if (rr_state_->cached_key == rr_key && !rr_state_->cached_res.s2_scores.empty()) {
        return apply_blend(rr_state_->cached_res);
      }
      if (rr_state_->failed_key == rr_key) return false;
    }

    // 4. Synchronous path (used when reranker_idle_ms <= 0 or NOVA_RERANKER_SYNC=1 for eval/bench)
    if (sync_mode) {
      RerankBatchResult res;
      if (!score_reranker_batch(*rr_state_, *rr, s1_lex_ptr.get(), history_, history_clipped_word_,
                                reranker_context_chars_, context_chars_, (float)reading_w_, co_zrm, words, cands, &res))
        return false;
      {
        std::lock_guard<std::mutex> lk(rr_state_->mu);
        rr_state_->cached_key = rr_key;
        rr_state_->cached_res = res;
      }
      return apply_blend(res);
    }

    // 5. Idle pause fired: enqueue job if not already running for this exact rr_key, then wait briefly
    {
      std::unique_lock<std::mutex> lk(rr_state_->mu);
      bool already_running = rr_state_->running && rr_state_->running_key == rr_key;
      if (!already_running && !(rr_state_->has_pending && rr_state_->pending.key == rr_key)) {
        rr_state_->gen++;
        rr_state_->pending = {rr_state_->gen, rr_key, rr, s1_lex_ptr, history_, history_clipped_word_,
                              reranker_context_chars_, context_chars_, (float)reading_w_, co_zrm, words, cands};
        rr_state_->has_pending = true;
        rr_state_->cv_job.notify_one();
      }
      rr_state_->cv_done.wait_for(lk, std::chrono::milliseconds(40), [&] {
        return rr_state_->cached_key == rr_key || rr_state_->failed_key == rr_key || rr_state_->stop;
      });
      if (rr_state_->cached_key == rr_key && !rr_state_->cached_res.s2_scores.empty()) {
        return apply_blend(rr_state_->cached_res);
      }
      if (rr_state_->failed_key == rr_key) return false;
    }
    // Still computing in background: schedule a short follow-up poll tick without blocking the UI thread.
    request_idle_ms(ctx, 50);
    return false;
  }

  // nova_sentences leaves the orange marks and the order of typo fixes to this filter only once
  // property nova_lm_ready is "1"; with the plugin or the model missing it keeps doing both.
  void announce(rime::Context *ctx) {
    if (announced_ || !ctx) return;
    announced_ = true;
    ctx->set_property("nova_lm_ready", "1");
  }

  int token(const Model &m, char32_t c) const {
    if (!m.mixed_bpe && c >= U'A' && c <= U'Z') c += 32;  // legacy BERT lowercases
    auto it = m.vocab.find(c);
    return it == m.vocab.end() ? m.unk : it->second;
  }

  void reset_transient_state() {
    tail_input_.clear();
    tail_saved_ = KeyMemory();
    shown_top_.clear();
    shown_orange_.clear();
    shown_picked_.clear();
    last_ages_.clear();
    last_marks_.clear();
    prev_top_.clear();
    last_top_.clear();
    prev_input_.clear();
    last_out_tree_.clear();
    last_out_keys_.clear();
    last_out_top_.clear();
    last_keys_.clear();
    mem_input_.clear();
    last_bounds_.clear();
    last_out_orange_.clear();
    last_out_blocks_ = 0;
  }

  // Consumes explicit nova_lm_reset or idle timeout. Returns true if history_ was non-empty and cleared.
  bool expire_history(rime::Context *ctx, std::chrono::steady_clock::time_point now, bool reset_transient) {
    const char *reason = nullptr;
    if (ctx && !ctx->get_property("nova_lm_reset").empty()) {
      ctx->set_property("nova_lm_reset", "");
      if (reset_transient) reset_transient_state();
      if (!history_.empty()) reason = "reset";
    } else if (context_timeout_ > 0 && !history_.empty() && last_commit_time_.time_since_epoch().count() > 0 &&
               now - last_commit_time_ >= std::chrono::seconds(context_timeout_)) {
      reason = "timeout";
    }
    if (!reason) return false;
    history_.clear();
    last_commit_time_ = {};
    if (log_on()) log_line(string("context reset\t") + reason);
    return true;
  }

  // Valid root + trailing context (+ optional pinyin-conditioned lookahead prefix); reserve 128 positions for candidates.
  void prepare(Model &m, const vector<string> *pinyin_keys = nullptr) {
    vector<int> want{m.cls};
    size_t chars = (size_t)std::max(0, context_chars_);
    size_t budget = (size_t)std::max(0, std::min(m.lm.max_pos(), 2048) - 129);
    if (m.bpe_v3) {
      for (int t : m.nl_toks) want.push_back(t);
      u32string trimmed = context_text();
      while (!trimmed.empty() && trimmed.back() == U' ') trimmed.pop_back();
      size_t bpe_chars = std::max(chars, (size_t)180);
      auto ids = context_helpers::context_tokens(m.tok, trimmed, bpe_chars, budget, history_clipped_word_);
      want.insert(want.end(), ids.begin(), ids.end());
    } else if (m.general || m.mixed_bpe) {
      auto ids = context_helpers::context_tokens(m.tok, context_text(), chars, budget, history_clipped_word_);
      want.insert(want.end(), ids.begin(), ids.end());
    } else {
      auto text = context_helpers::trailing_history(context_text(), std::min(chars, budget), false);
      for (char32_t c : text) want.push_back(token(m, c));
    }
    if (m.lm.has_pinyin_cond() && pinyin_keys && !pinyin_keys->empty()) {
      want.push_back(m.lm.pinyin_sep_id());
      for (const string &k : *pinyin_keys) {
        if (want.size() + 4 >= budget) break;
        auto it = m.pinyin_tok.find(k);
        if (it != m.pinyin_tok.end()) {
          want.push_back(it->second);
        } else {
          for (char ch : k) {
            auto lt = m.pinyin_tok.find(string(1, ch));
            if (lt != m.pinyin_tok.end()) want.push_back(lt->second);
            else want.push_back(token(m, (char32_t)(unsigned char)ch));
          }
        }
      }
      want.push_back(m.lm.gen_sep_id());
    }
    if (m.owner == this && want == context_) return;
    if (m.lm.is_hybrid()) {
      if (!m.lm.set_hybrid_context(want)) throw std::runtime_error("hybrid context exceeds model capacity");
      m.owner = this;
      context_ = want;
      tail_ = (int)want.size() - 1;
      reset_tree();
      return;
    }
    m.lm.truncate(0);
    int parent = -1;
    for (int t : want) {
      parent = m.lm.add(parent, t);
      if (parent < 0) throw std::runtime_error("context exceeds model capacity");
    }
    m.lm.flush(true);  // only final context node logits are needed!
    m.owner = this;
    context_ = want;
    tail_ = parent;
    reset_tree();
  }

  // ---- Pillar 4: Sentence-level App + Context Domain Router (for LoRA Expert Bank) ----
  static string route_domain(const string &app_id, const u32string &hist) {
    string low;
    low.reserve(app_id.size());
    for (unsigned char c : app_id) low.push_back((char)std::tolower(c));
    auto has_any = [&](std::initializer_list<const char *> pats) {
      for (const char *p : pats)
        if (low.find(p) != string::npos) return true;
      return false;
    };
    if (!low.empty()) {
      if (has_any({"xcode", "vscode", "code.exe", "cursor", "terminal", "iterm", "warp", "ghostty",
                   "alacritty", "jetbrains", "intellij", "pycharm", "devenv", "windowsterminal", "windsurf"}))
        return "tech";
      if (has_any({"wechat", "xinwe", "qq", "telegram", "slack", "discord", "messages", "feishu", "lark", "dingtalk"}))
        return "chat";
      if (has_any({"pages", "word", "wps", "notion", "obsidian", "mail", "outlook", "keynote"}))
        return "formal";
    }
    if (!hist.empty()) {
      size_t from = hist.size() > 120 ? hist.size() - 120 : 0;
      string tail_u8 = encode(hist.substr(from));
      for (const char *kw : {"函数", "接口", "线程", "内存", "编译", "代码", "模型", "服务器", "数据库", "延迟"})
        if (tail_u8.find(kw) != string::npos) return "tech";
      for (const char *kw : {"患者", "症状", "诊断", "剂量", "处方", "手术", "抗凝", "心梗", "门诊"})
        if (tail_u8.find(kw) != string::npos) return "medical";
      for (const char *kw : {"合同", "条款", "违约", "诉讼", "法院", "原告", "被告", "仲裁", "法条"})
        if (tail_u8.find(kw) != string::npos) return "legal";
    }
    return "general";
  }

  // ---- Pillar 5: <0.1ms IDF Document Copy-Bias + Local Decaying Personal Entity Soft Memory ----
  static bool is_stop_han(char32_t c) {
    static const std::unordered_set<char32_t> kStop{
        U'的', U'地', U'得', U'了', U'在', U'是', U'和', U'与', U'把', U'被', U'给', U'到', U'就', U'也',
        U'都', U'不', U'很', U'这', U'那', U'有', U'我', U'你', U'他', U'她', U'它', U'们', U'着', U'过',
        U'会', U'要', U'能', U'可', U'还', U'只', U'才', U'但', U'而', U'或', U'为', U'因', U'所', U'以',
        U'对', U'从', U'向', U'上', U'下', U'中', U'里', U'个', U'一', U'二', U'三', U'四', U'五', U'六',
        U'七', U'八', U'九', U'十', U'两', U'没', U'说', U'去', U'来', U'做', U'看', U'想', U'让', U'用',
    };
    return kStop.count(c) > 0;
  }

  static int64_t current_day() {
    auto secs = std::chrono::duration_cast<std::chrono::seconds>(
                    std::chrono::system_clock::now().time_since_epoch())
                    .count();
    return secs / 86400;
  }

  static string personal_memory_path() {
    return (rime::Service::instance().deployer().user_data_dir / "nova_lm" / "personal_memory.tsv").string();
  }

  void load_personal_memory() {
    personal_mem_.clear();
    std::ifstream in(personal_memory_path());
    if (!in) return;
    const int64_t today = current_day();
    string line;
    while (std::getline(in, line)) {
      if (line.empty() || line[0] == '#') continue;
      auto f = split(line, '\t');
      if (f.size() < 3) continue;
      u32string w = decode(f[0]);
      if (w.size() < 2 || w.size() > 4) continue;
      float cnt = strtof(f[1].c_str(), nullptr);
      int64_t day = strtoll(f[2].c_str(), nullptr, 10);
      if (cnt <= 0.f) continue;
      double age = std::max<double>(0.0, (double)(today - day));
      float decayed = cnt * (float)std::exp(-age / 30.0);
      if (decayed >= 0.25f) personal_mem_[w] = {decayed, today};
    }
  }

  void save_personal_memory() {
    personal_mem_dirty_ = false;
    string dir = log_dir();
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    string tmp = personal_memory_path() + ".tmp";
    std::ofstream out(tmp, std::ios::trunc);
    if (!out) return;
    out << "# Nova local personal entity soft memory (word\\tcount\\tday)\n";
    for (const auto &[w, e] : personal_mem_) {
      if (e.count >= 0.25f) out << encode(w) << '\t' << e.count << '\t' << e.day << '\n';
    }
    out.close();
    std::filesystem::rename(tmp, personal_memory_path(), ec);
  }

  // ---- What the user chose, and the Lua side's undo / forget (nova_learn, nova_pairs) ----
  // Out-of-lexicon runs count for copy bias and personal memory only when the user chose them (blocks marked 1, x or w,
  // or a whole alternative the user picked): decoded runs committed with space are often wrong. A commit keeps what it
  // changed (undo_) until the next key; Backspace right after it (nova_lm_undo) takes the changes back. Deleted and
  // replaced words (nova_lm_forget) leave personal memory and copy bias.

  static bool all_chosen(const vector<bool> &chosen, size_t end, size_t len) {
    if (end < len || end > chosen.size()) return false;
    for (size_t i = end - len; i < end; i++)
      if (!chosen[i]) return false;
    return true;
  }

  // Called before a commit changes a word; the first call keeps how it was.
  void keep_memory(const u32string &w) {
    if (!undo_.valid) return;
    auto it = personal_mem_.find(w);
    undo_.memory.emplace(w, it == personal_mem_.end() ? std::make_pair(false, PersonalEntry{}) : std::make_pair(true, it->second));
  }
  void keep_chosen(const u32string &w) {
    if (!undo_.valid) return;
    auto it = chosen_oov_.find(w);
    undo_.chosen.emplace(w, it == chosen_oov_.end() ? std::make_pair(false, (uint64_t)0) : std::make_pair(true, it->second));
  }
  void keep_forgotten(const u32string &w) {
    if (undo_.valid) undo_.forgotten.emplace(w, forgotten_.count(w) > 0);
  }

  void begin_commit_undo() {
    undo_ = CommitUndo{};
    undo_.valid = true;
    undo_.history_before = history_;
    undo_.clipped_before = history_clipped_word_;
    undo_.time_before = last_commit_time_;
  }

  // Out-of-lexicon runs inside what the user chose count for copy bias from now on; a word chosen again is no longer
  // forgotten. `chosen` as in record_personal_memory.
  void note_chosen(const Model &m, const u32string &text, const vector<bool> &chosen) {
    bool changed = false;
    extract_salient_spans(m, text, [&](const u32string &w, uint32_t cnt, size_t end) {
      if (w.size() < 2 || w.size() > 4 || !all_chosen(chosen, end, w.size())) return;
      if (forgotten_.count(w)) {
        keep_forgotten(w);
        forgotten_.erase(w);
        changed = true;
      }
      if (cnt == 0) {
        keep_chosen(w);
        chosen_oov_[w] = ++chosen_seq_;
        changed = true;
      }
    });
    if (chosen_oov_.size() > 2048) {  // keep the 1536 chosen last
      vector<std::pair<uint64_t, u32string>> items;
      items.reserve(chosen_oov_.size());
      for (const auto &[w, seq] : chosen_oov_) items.emplace_back(seq, w);
      std::nth_element(items.begin(), items.begin() + 512, items.end());
      for (size_t k = 0; k < 512; ++k) {
        keep_chosen(items[k].second);
        chosen_oov_.erase(items[k].second);
      }
    }
    if (changed) doc_bias_src_.clear();
  }

  // nova_lm_forget: words the user deleted (Shift+Delete) or replaced, one per line, see nova_learn.lua. Personal memory
  // is saved at once.
  void take_forget(rime::Context *ctx) {
    string list = ctx->get_property("nova_lm_forget");
    if (list.empty()) return;
    ctx->set_property("nova_lm_forget", "");
    bool memory = false;
    for (const auto &line : split(list, '\n')) {
      if (line.empty()) continue;
      u32string w = decode(line);
      keep_memory(w);
      keep_chosen(w);
      keep_forgotten(w);
      if (personal_mem_.erase(w)) memory = true;
      chosen_oov_.erase(w);
      doc_bias_.erase(w);
      forgotten_.insert(w);
    }
    doc_bias_src_.clear();
    rebuild_mem_index();
    if (memory && personal_memory_) save_personal_memory();
    if (log_on()) {
      string words = list;
      std::replace(words.begin(), words.end(), '\n', ' ');
      log_line("forget\t" + words + (memory ? "\tmemory" : ""));
    }
  }

  // nova_lm_undo (nova_pairs, see nova_undo.lua): the key right after a commit was Backspace. Personal memory and copy
  // bias go back to how they were before that commit (saved at once); its text leaves the end of the context unless the
  // context changed since (a reset, the frontend's surrounding text, another commit). Returns true if the context changed.
  bool take_undo(rime::Context *ctx) {
    if (ctx->get_property("nova_lm_undo").empty()) return false;
    ctx->set_property("nova_lm_undo", "");
    if (!undo_.valid) {
      if (log_on()) log_line("undo\tnothing");
      return false;
    }
    for (const auto &[w, was] : undo_.memory) {
      if (was.first) personal_mem_[w] = was.second;
      else personal_mem_.erase(w);
    }
    for (const auto &[w, was] : undo_.chosen) {
      if (was.first) chosen_oov_[w] = was.second;
      else chosen_oov_.erase(w);
    }
    for (const auto &[w, was] : undo_.forgotten) {
      if (was) forgotten_.insert(w);
      else forgotten_.erase(w);
    }
    const bool context = history_ == undo_.history_after;
    if (context) {
      history_ = undo_.history_before;
      history_clipped_word_ = undo_.clipped_before;
      last_commit_time_ = undo_.time_before;
    }
    const bool memory = !undo_.memory.empty();
    undo_ = CommitUndo{};
    doc_bias_src_.clear();
    rebuild_mem_index();
    if (memory && personal_memory_) save_personal_memory();
    if (log_on()) {
      size_t from = history_.size() > (size_t)context_chars_ ? history_.size() - context_chars_ : 0;
      log_line(string("undo\tmemory=") + (memory ? "1" : "0") + "\tcontext=" + (context ? "reverted" : "kept") +
               "\t" + encode(history_.substr(from)));
    }
    return context;
  }

  // On every key: a pending undo is about the last commit; after it, that commit can no longer be undone.
  bool take_lua_notices(rime::Context *ctx) {
    bool changed = take_undo(ctx);
    if (undo_.valid) undo_ = CommitUndo{};
    take_forget(ctx);
    return changed;
  }

  // Forward max-match segments `text` into (a) rare lexicon words and (b) OOV single-char entity runs.
  // emit(word, lexicon count (0: OOV), where the word ends in `text`).
  template <typename Fn>
  static void extract_salient_spans(const Model &m, const u32string &text, Fn &&emit) {
    if (text.size() < 2 || m.lexicon.empty()) return;
    const size_t n = text.size();
    size_t i = 0;
    u32string oov_run;
    size_t oov_end = 0;
    auto flush_oov = [&] {
      // Split OOV run at stop characters; emit 2..4-char entity candidates inside surviving spans.
      const size_t run_from = oov_end - oov_run.size();
      size_t p = 0;
      while (p < oov_run.size()) {
        while (p < oov_run.size() && is_stop_han(oov_run[p])) ++p;
        size_t q = p;
        while (q < oov_run.size() && !is_stop_han(oov_run[q])) ++q;
        const size_t len = q - p;
        if (len >= 2 && len <= 4) {
          emit(oov_run.substr(p, len), (uint32_t)0, run_from + q);
          if (len >= 3) {
            for (size_t s = 0; s + 2 <= len; ++s) emit(oov_run.substr(p + s, 2), (uint32_t)0, run_from + p + s + 2);
          }
        }
        p = q;
      }
      oov_run.clear();
    };
    while (i < n) {
      if (!is_han(text[i])) {
        flush_oov();
        ++i;
        continue;
      }
      size_t best_len = 1;
      uint32_t best_cnt = 0;
      const size_t lim = std::min(n, i + (size_t)4);
      for (size_t j = lim; j >= i + 2; --j) {
        bool all_han = true;
        for (size_t k = i; k < j; ++k)
          if (!is_han(text[k])) { all_han = false; break; }
        if (!all_han) continue;
        auto it = m.lexicon.find(text.substr(i, j - i));
        if (it != m.lexicon.end()) {
          best_len = j - i;
          best_cnt = it->second;
          break;
        }
      }
      if (best_len >= 2) {
        flush_oov();
        emit(text.substr(i, best_len), best_cnt, i + best_len);
        i += best_len;
      } else {
        oov_run.push_back(text[i]);
        oov_end = i + 1;
        ++i;
      }
    }
    flush_oov();
  }

  // chosen[i]: text[i] is inside what the user chose explicitly (see the commit handler). Lexicon words are recorded
  // either way; out-of-lexicon runs only when all of their characters were chosen.
  void record_personal_memory(const Model &m, const u32string &text, const vector<bool> &chosen) {
    if (text.size() < 2 || m.lexicon.empty()) return;
    const int64_t today = current_day();
    bool touched = false;
    extract_salient_spans(m, text, [&](const u32string &w, uint32_t cnt, size_t end) {
      if (cnt >= 30000) return;  // skip common words
      if (w.size() < 2 || w.size() > 4) return;
      if (cnt == 0 && !all_chosen(chosen, end, w.size())) return;
      keep_memory(w);
      auto &e = personal_mem_[w];
      if (e.day > 0 && today > e.day) e.count *= (float)std::exp(-(double)(today - e.day) / 30.0);
      e.count = std::min(100.f, e.count + (cnt == 0 ? 1.5f : 1.0f));
      e.day = today;
      touched = true;
    });
    if (!touched) return;
    // Cap table at 4096 entries by pruning lowest-count items.
    if (personal_mem_.size() > 4096) {
      vector<std::pair<float, u32string>> items;
      items.reserve(personal_mem_.size());
      for (const auto &[w, e] : personal_mem_) items.emplace_back(e.count, w);
      std::nth_element(items.begin(), items.begin() + 1024, items.end(),
                       [](const auto &a, const auto &b) { return a.first < b.first; });
      for (size_t k = 0; k < 1024; ++k) {
        keep_memory(items[k].second);
        personal_mem_.erase(items[k].second);
      }
    }
    personal_mem_dirty_ = true;
    doc_bias_src_.clear();
    rebuild_mem_index();
    if (++personal_mem_commits_ >= 8) {
      personal_mem_commits_ = 0;
      save_personal_memory();
    }
  }

  void rebuild_doc_bias(const Model &m) {
    if (!copy_bias_) {
      doc_bias_.clear();
      doc_bias_src_.clear();
      return;
    }
    if (doc_bias_src_ == history_) return;
    doc_bias_src_ = history_;
    doc_bias_.clear();
    if (history_.size() < 2 || m.lexicon.empty()) return;
    const size_t n = history_.size();
    const size_t s1_win_start = n > (size_t)context_chars_ ? n - (size_t)context_chars_ : 0;
    extract_salient_spans(m, history_, [&](const u32string &w, uint32_t cnt, size_t end_pos) {
      if (w.size() < 2 || w.size() > 4) return;
      // Deleted or replaced by the user; out-of-lexicon runs only when the user chose them (see note_chosen).
      if (forgotten_.count(w) || (cnt == 0 && !chosen_oov_.count(w))) return;
      float bonus = 0.f;
    if (cnt == 0) {
      bonus = 4.0f;  // OOV entity / person name / custom term
    } else if (cnt < 80000) {
        bonus = std::min(2.6f, 0.75f + 0.32f * std::log(80000.0f / (float)cnt));
      } else {
        return;
      }
      // Words beyond Stage-1's 30-char window need full copy-bias; words inside 30 chars get mild boost.
      if (end_pos > s1_win_start && cnt > 0) bonus *= 0.65f;
      bonus *= (float)copy_bias_scale_;
      auto it = doc_bias_.find(w);
      if (it == doc_bias_.end() || bonus > it->second) doc_bias_[w] = bonus;
    });
    // A forgotten word that left the context is done with: committed again later, it counts again.
    for (auto it = forgotten_.begin(); it != forgotten_.end();)
      it = history_.find(*it) == u32string::npos ? forgotten_.erase(it) : std::next(it);
    rebuild_mem_index();
  }

  void rebuild_mem_index() {
    mem_by_last_.clear();
    auto insert_word = [&](const u32string &w, float bonus) {
      if (w.size() < 2 || bonus <= 0.f) return;
      auto &vec = mem_by_last_[w.back()];
      for (auto &[ew, eb] : vec) {
        if (ew == w) {
          if (bonus > eb) eb = bonus;
          return;
        }
      }
      vec.emplace_back(w, bonus);
    };
    for (const auto &[w, b] : doc_bias_) insert_word(w, b);
    for (const auto &[w, e] : personal_mem_) {
      if (e.count >= 1.0f) insert_word(w, std::min(2.0f, 0.55f * std::log1p(e.count)));
    }
  }

  // Zero-allocation suffix lookup for (prefix + last_ch) inside run_beam() and score().
  float suffix_memory_bonus_parts(const u32string &prefix, char32_t last_ch) const {
    if (mem_by_last_.empty() || prefix.empty()) return 0.f;
    auto it = mem_by_last_.find(last_ch);
    if (it == mem_by_last_.end()) return 0.f;
    float best = 0.f;
    const size_t plen = prefix.size();
    for (const auto &[w, b] : it->second) {
      const size_t need = w.size() - 1;
      if (need > plen || b <= best) continue;
      bool match = true;
      for (size_t k = 0; k < need; ++k) {
        if (prefix[plen - need + k] != w[k]) { match = false; break; }
      }
      if (match) best = b;
    }
    return best;
  }

  float sentence_memory_bonus(const u32string &s) const {
    if (mem_by_last_.empty() || s.size() < 2) return 0.f;
    float sum = 0.f;
    for (size_t k = 1; k < s.size(); ++k) {
      auto it = mem_by_last_.find(s[k]);
      if (it == mem_by_last_.end()) continue;
      float best = 0.f;
      for (const auto &[w, b] : it->second) {
        const size_t need = w.size() - 1;
        if (need > k || b <= best) continue;
        bool match = true;
        for (size_t j = 0; j < need; ++j) {
          if (s[k - need + j] != w[j]) { match = false; break; }
        }
        if (match) best = b;
      }
      sum += best;
    }
    return sum;
  }

  void reset_tree() {
    prefixes_.clear();
    token_prefixes_.clear();
    hybrid_cache_.clear();
    general_tokens_.clear();
    beams_.assign(1, {{U"", 0.f}});
    beam_keys_.clear();
    last_beam_width_ = 0;
    bpe_saved_dp_.clear();
    bpe_step_sigs_.clear();
    bpe_last_beam_ = 0;
  }

  const vector<int> &general_tokens(Model &m, const u32string &s) {
    auto it = general_tokens_.find(s);
    if (it != general_tokens_.end()) return it->second;
    return general_tokens_.emplace(s, m.tok.encode(encode(s))).first->second;
  }

  // Mode B sentence preparation: batch-score uncached sentences for hybrid models (sharing LCP),
  // or add every proper token prefix (ids[0..n-2]) to the shared prefix tree for dense general BPE models.
  bool prepare_general_sentences(Model &m, const vector<u32string> &sentences) {
    if (m.lm.is_hybrid()) {
      vector<u32string> missing;
      vector<vector<int>> batch;
      for (const auto &s : sentences) {
        if (hybrid_cache_.count(s)) continue;
        missing.push_back(s);
        batch.push_back(general_tokens(m, s));
      }
      if (missing.empty()) return true;
      vector<float> scores;
      if (!m.lm.score_hybrid_candidates(batch, &scores) || scores.size() != missing.size()) return false;
      for (size_t i = 0; i < missing.size(); ++i) hybrid_cache_.emplace(missing[i], scores[i]);
      return true;
    }
    for (const auto &s : sentences) {
      const auto &ids = general_tokens(m, s);
      if (ids.size() <= 1) continue;
      vector<context_helpers::Piece> pieces;
      pieces.reserve(ids.size() - 1);
      for (size_t k = 0; k + 1 < ids.size(); ++k) pieces.push_back({ids[k], 0, 0});
      if (token_prefixes_.add(m.lm, tail_, pieces) < 0) return false;
    }
    return true;
  }

  // Node of a candidate prefix; adds missing ancestors. -1 when the tree is full.
  int node(Model &m, const u32string &prefix) {
    if (prefix.empty()) return tail_;
    auto it = prefixes_.find(prefix);
    if (it != prefixes_.end()) return it->second;
    if (m.mixed_bpe) {
      int id = token_prefixes_.add(m.lm, tail_, context_helpers::candidate_tokens(m.tok, prefix));
      if (id >= 0) prefixes_.emplace(prefix, id);
      return id;
    }
    int parent = node(m, prefix.substr(0, prefix.size() - 1));
    if (parent < 0) return -1;
    int id = m.lm.add(parent, token(m, prefix.back()));
    if (id >= 0) prefixes_.emplace(prefix, id);
    return id;
  }

  // Log-probability of a whole sentence. Every proper prefix must be in the tree and flushed.
  //
  // A Chinese character outside the vocabulary is scored as [UNK], which stands for every such
  // character at once and so gets far more probability than any one of them deserves: 奀我知道了
  // beat 嗯我知道了. Such a character counts as kUnseen at most, below any in-vocabulary homophone,
  // so it stays only where every candidate has one. `words` exempts the characters the decoder put
  // there inside a word of two or more (暴殄天物, 山莨菪碱): the dictionary vouches for those.
  //
  // The same cap holds for a character typed with a rare reading of it (nova_rare.txt): GPT-2 sees
  // only the characters, so 是从 (从 read zòng, 140 against 1294801 for cōng) read better to it than
  // 失踪 for uizs and was re-picked. The decoder had 失踪 first; 万象 keeps such readings so they can
  // be typed, and leaves the order to the word weights GPT-2 does not see. `keys` holds the code of
  // each place; inside a word of the decoder's (放纵, 首都) the reading is not touched.
  //
  // Outside such a word every typed character also gets reading_weight * ln P(code | character),
  // the share of that reading among the character's single-character weights: the decoder's side
  // of the score, which GPT-2 alone does not see. Characters with one reading get 0.
  static constexpr float kFuzzyBeamScale = 0.4f;  // cost=2.5 (one fuzzy rule) -> 1.0 nat

  // Parses `nova_qp_alt` (`code:alt,cost|...;...`) into 2-letter code -> [(alt_code, penalty_nats)].
  static AltMap parse_qp_alt(const string &prop) {
    AltMap out;
    if (prop.empty()) return out;
    for (const auto &entry : split(prop, ';')) {
      size_t colon = entry.find(':');
      if (colon != 2) continue;
      string code = entry.substr(0, 2);
      vector<std::pair<string, float>> items;
      for (const auto &item : split(entry.substr(colon + 1), '|')) {
        size_t comma = item.find(',');
        string alt = comma == string::npos ? item : item.substr(0, comma);
        if (alt.size() != 2 || alt == code) continue;
        float cost = comma == string::npos ? 2.5f : strtof(item.c_str() + comma + 1, nullptr);
        if (cost <= 0.f) cost = 2.5f;
        items.emplace_back(std::move(alt), cost * kFuzzyBeamScale);
      }
      if (!items.empty()) out.emplace(std::move(code), std::move(items));
    }
    return out;
  }

  static bool allowed_has(const Model &m, const string &code, char32_t c) {
    auto it = m.allowed.find(code);
    if (it == m.allowed.end()) return false;
    for (const auto &p : it->second)
      if (p.second == c) return true;
    return false;
  }

  // Resolves the reading code (exact or lowest-cost fuzzy alt) for character `c` at typed `code`.
  static const string &resolve_reading(const Model &m, const string &code, char32_t c, const AltMap *alts,
                                       float *fuzzy_pen) {
    *fuzzy_pen = 0.f;
    if (!alts || alts->empty() || allowed_has(m, code, c)) return code;
    auto it = alts->find(code);
    if (it == alts->end()) return code;
    const string *best = nullptr;
    float best_pen = INFINITY;
    for (const auto &[alt_code, pen] : it->second) {
      if (pen < best_pen && allowed_has(m, alt_code, c)) {
        best = &alt_code;
        best_pen = pen;
      }
    }
    if (best) {
      *fuzzy_pen = best_pen;
      return *best;
    }
    return code;
  }

  float score(Model &m, const u32string &s, const u32string *words = nullptr, const vector<string> *keys = nullptr,
              const AltMap *alts = nullptr) {
    static const string kEmpty;
    float total = 0;
    if (m.general) {
      if (m.lm.is_hybrid()) {
        auto it = hybrid_cache_.find(s);
        if (it == hybrid_cache_.end()) return -INFINITY;
        total = it->second;
      } else {
        const auto &ids = general_tokens(m, s);
        int parent = tail_;
        for (size_t k = 0; k < ids.size(); ++k) {
          if (parent < 0) return -INFINITY;
          total += m.lm.logp(parent, ids[k]);
          if (k + 1 < ids.size()) parent = token_prefixes_.child(parent, ids[k]);
        }
      }
      for (size_t k = 0; k < s.size(); ++k) {
        bool in_word = words && k < words->size() && (*words)[k] == s[k];
        bool typed = keys && k < keys->size() && !in_word && (*keys)[k].size() == 2;
        if (typed) {
          float fpen = 0.f;
          const string &rcode = resolve_reading(m, (*keys)[k], s[k], alts, &fpen);
          total -= fpen;
          total += reading_w_ * m.reading_lp(rcode, s[k]);
          if (m.is_rare(rcode, s[k]) && !m.is_wr_attested(rcode, s[k])) total -= 8.f;
        }
      }
      total += word_reading_penalty(m, s, words, keys, alts);
      total += sentence_memory_bonus(s);
      return total;
    }
    if (m.mixed_bpe) {
      int parent = tail_;
      for (const auto &p : context_helpers::candidate_tokens(m.tok, s)) {
        if (parent < 0) return -INFINITY;
        float lp = m.lm.logp(parent, p.token);
        // Reading penalties still refer to a single Chinese character's code.
        size_t k = p.begin;
        bool han = p.end == k + 1 && is_han(s[k]);
        bool in_word = words && k < words->size() && (*words)[k] == s[k];
        bool typed = han && keys && k < keys->size() && !in_word && (*keys)[k].size() == 2;
        bool unseen = han && p.token == m.unk && !in_word;
        float fpen = 0.f;
        const string &rcode = typed ? resolve_reading(m, (*keys)[k], s[k], alts, &fpen) : kEmpty;
        bool rare = typed && m.is_rare(rcode, s[k]);
        total += unseen || rare ? std::min(lp, kUnseen) : lp;
        if (typed) total += reading_w_ * m.reading_lp(rcode, s[k]) - fpen;
        parent = token_prefixes_.child(parent, p.token);
      }
      total += word_reading_penalty(m, s, words, keys, alts);
      return total;
    }
    for (size_t k = 0; k < s.size(); k++) {
      int tok = token(m, s[k]);
      float lp = m.lm.logp(node(m, s.substr(0, k)), tok);
      bool in_word = words && k < words->size() && (*words)[k] == s[k];
      bool unseen = tok == m.unk && is_han(s[k]) && !in_word;
      bool typed = keys && k < keys->size() && !in_word && (*keys)[k].size() == 2;  // not chosen by the user
      float fpen = 0.f;
      const string &rcode = typed ? resolve_reading(m, (*keys)[k], s[k], alts, &fpen) : kEmpty;
      bool rare = typed && m.is_rare(rcode, s[k]);
      total += unseen || rare ? std::min(lp, kUnseen) : lp;
      if (typed) total += reading_w_ * m.reading_lp(rcode, s[k]) - fpen;
    }
    total += word_reading_penalty(m, s, words, keys, alts);
    total += sentence_memory_bonus(s);
    return total;
  }
  static bool syllable_matches(const string &typed, const string &expected, const AltMap *alts) {
    if (typed == expected) return true;
    if (!alts || alts->empty()) return false;
    auto it = alts->find(typed);
    if (it == alts->end()) return false;
    for (const auto &[alt_code, _] : it->second) {
      if (alt_code == expected) return true;
    }
    return false;
  }
  // Word-level polyphone reading guard: segments `s` with `m.lexicon` and penalizes any multi-char
  // polyphone word whose dictionary readings do not match the user's typed codes (e.g. 六级 from luji).
  static float word_reading_penalty(const Model &m, const u32string &s, const u32string *words,
                                    const vector<string> *keys, const AltMap *alts) {
    if (m.word_readings.empty() || m.lexicon.empty() || !keys || keys->size() != s.size() || s.size() < 2) return 0.f;
    bool has_poly = false;
    for (size_t k = 0; k < s.size(); ++k) {
      bool in_word = words && k < words->size() && (*words)[k] == s[k];
      if (!in_word && (*keys)[k].size() == 2 && m.polyphone_chars.count(s[k]) > 0) {
        has_poly = true;
        break;
      }
    }
    if (!has_poly) return 0.f;
    const size_t n = s.size();
    vector<double> dp(n + 1, -1e30);
    vector<size_t> prev(n + 1, 0);
    dp[0] = 0.0;
    for (size_t i = 0; i < n; ++i) {
      if (dp[i] < -1e29) continue;
      const size_t limit = std::min(n, i + (size_t)4);
      for (size_t j = i + 1; j <= limit; ++j) {
        auto it = m.lexicon.find(s.substr(i, j - i));
        double w = (it != m.lexicon.end())
                       ? (std::log((double)it->second) - m.lexicon_log_total)
                       : (j == i + 1 ? -m.lexicon_log_total : -1e30);
        if (w < -1e29) continue;
        if (dp[i] + w > dp[j]) {
          dp[j] = dp[i] + w;
          prev[j] = i;
        }
      }
    }
    float penalty = 0.f;
    for (size_t j = n; j > 0;) {
      size_t i = prev[j];
      if (j - i >= 2) {
        bool all_typed = true, all_in_word = true;
        for (size_t k = i; k < j; ++k) {
          if ((*keys)[k].size() != 2) {
            all_typed = false;
            break;
          }
          if (!(words && k < words->size() && (*words)[k] == s[k])) all_in_word = false;
        }
        if (all_typed && !all_in_word) {
          auto it = m.word_readings.find(s.substr(i, j - i));
          if (it != m.word_readings.end()) {
            bool matched = false;
            for (const string &vc : it->second) {
              bool ok = true;
              for (size_t k = i; k < j; ++k) {
                if (!syllable_matches((*keys)[k], vc.substr((k - i) * 2, 2), alts)) {
                  ok = false;
                  break;
                }
              }
              if (ok) {
                matched = true;
                break;
              }
            }
            if (!matched) penalty += kUnseen;
          }
        }
      }
      j = i;
    }
    return penalty;
  }
  static constexpr float kUnseen = -20.f;  // nats
  static bool is_han(char32_t c) {
    return (c >= 0x3400 && c <= 0x9fff) || (c >= 0xf900 && c <= 0xfaff) || (c >= 0x20000 && c <= 0x3ffff);
  }

  // Typo fixes from nova_sentences come as alternatives of the t line, each
  // `text\x1f\x1fto\x1ffrom\x1fcode\x1fkind\x1fsentence`: the corrected code, the kind of edit
  // (n neighbour key, s swapped keys, d extra key, i missing key) and the whole decoded sentence.
  // GPT-2 scores the sentences; the best kTypoAlts stay, without the last two parts.
  void rerank_typo(Model &m, string &line) {
    vector<string> fields = split(line, '\t');
    if (fields.size() <= 5) return;
    struct Fix { string field; float score; };
    vector<Fix> fixes;
    vector<u32string> sentences;
    for (size_t k = 5; k < fields.size(); k++) {
      vector<string> p = split(fields[k], '\x1f');
      if (p.size() < 7 || p[6].empty()) return;  // not from a GPT-2-aware nova_sentences: keep as is
      sentences.push_back(decode(p[6]));
      fixes.push_back({p[0] + "\x1f\x1f" + p[2] + "\x1f" + p[3] + "\x1f" + p[4], kTypoCost(p[5][0])});
    }
    auto add = [&] {
      if (m.general) return prepare_general_sentences(m, sentences);
      for (const auto &s : sentences) {
        if (m.mixed_bpe) {
          if (node(m, s) < 0) return false;
        } else for (size_t k = 0; k < s.size(); k++)
          if (node(m, s.substr(0, k)) < 0) return false;
      }
      return true;
    };
    if (!add()) {  // tree full: keep the context, start the prefixes over
      if (m.lm.is_hybrid()) return;
      m.lm.truncate((int)context_.size());
      reset_tree();
      if (!add()) return;
    }
    m.flush();
    const char *dump_path = getenv("NOVA_FIX_DUMP");
    FILE *dump = dump_path ? fopen(dump_path, "a") : nullptr;
    for (size_t i = 0; i < fixes.size(); i++) {
      float lp = score(m, sentences[i]);
      if (dump) {
        vector<string> p = split(fields[5 + i], '\x1f');
        fprintf(dump, "%s\t#lm\t%s\t%s\t%zu\t%.3f\n", fields[3].c_str(), p[4].c_str(), p[5].c_str(), sentences[i].size(), lp);
      }
      fixes[i].score = lp + kTypoPerChar * sentences[i].size() - fixes[i].score;
    }
    if (dump) fclose(dump);
    std::stable_sort(fixes.begin(), fixes.end(), [](const Fix &a, const Fix &b) { return a.score > b.score; });
    fields.resize(5);
    for (size_t i = 0; i < fixes.size() && i < (size_t)kTypoAlts; i++) fields.push_back(fixes[i].field);
    std::ostringstream os;
    for (size_t k = 0; k < fields.size(); k++) os << (k ? "\t" : "") << fields[k];
    line = os.str();
  }
  static constexpr int kTypoAlts = 3;
  static constexpr float kTypoPerChar = 0.0f;  // nats per character, offsets length differences
  static float kTypoCost(char kind) { return kind == 'n' || kind == 's' ? 1.0f : 2.5f; }

  // Adds every proper prefix of the sentences and the current beam; false when the tree is full.
  bool add_all(Model &m, const vector<u32string> &sentences, size_t step) {
    if (m.general) return prepare_general_sentences(m, sentences);
    for (const auto &s : sentences) {
      if (m.mixed_bpe) {
        if (node(m, s) < 0) return false;
      } else for (size_t k = 1; k < s.size(); k++)
        if (node(m, s.substr(0, k)) < 0) return false;
    }
    for (const auto &b : beams_[step])
      if (node(m, b.text) < 0) return false;
    return true;
  }

  // Code-constrained beam from the longest still-valid step to the end. Steps whose code (or
  // chosen character and fuzzy alt signature) has not changed since the last key are reused.
  static string beam_step_key(const string &key, const AltMap &alts) {
    if (key.size() != 2 || alts.empty()) return key;
    auto it = alts.find(key);
    if (it == alts.end()) return key;
    string out = key;
    for (const auto &[alt_code, pen] : it->second) {
      out += '|';
      out += alt_code;
    }
    return out;
  }

  struct BpeHyp {
    int parent_node = -1;
    int last_tid = -1;
    int node = -1;
    u32string text;
    float score = 0.f;
    bool prot = false;
  };

  // Single-Model Native BPE + Lexicon-Guided Beam Search v3 (Nova-1 Large 0.6B & Nova-1 Ultra 1.7B).
  // Incrementally reuses flushed prefix beam states (`bpe_saved_dp_`) across keystrokes so long-sentence
  // typing stays ~10-20 ms/key while retaining full multi-token BPE + 1-span lexicon graft accuracy.
  bool run_bpe_v3(Model &m, const vector<Block> &blocks, const vector<string> &keys, const u32string &top,
                  const vector<u32string> &sentences, const AltMap &alts, int beam_w,
                  std::unordered_map<u32string, float> *out_scored, u32string *out_winner, bool *tree_full) {
    *tree_full = false;
    const size_t n_syl = keys.size();
    if (!m.bpe_v3 || n_syl == 0 || top.size() != n_syl || tail_ < 0) return false;
    const int BEAM = std::max(4, std::min(beam_w, 12));
    const int PROT_SLOTS = 4;
    const int MAX_GRAFTS = 20;
    const bool is_ultra = m.lm.d_model() > 1024;
    // End-of-sentence weight, halved from 0.55 (Large) / 0.70 (Ultra). The full weight lets the tail of a half-typed
    // sentence pull earlier, already displayed characters into a different reading. On eval1 (sentence by sentence,
    // end style) halving cut changes of characters four or more positions back from 860 to 729 (Large) and 831 to 652
    // (Ultra); whole-sentence accuracy moved -5 / -1 sentences (not significant). Quarter or zero starts to cost
    // sentence-final accuracy.
    const float EOS_W = is_ultra ? 0.35f : 0.275f;
    const float W_RD = is_ultra ? 0.80f : 0.85f;
    const float W_LEX = 0.06f;
    const float W_NW = is_ultra ? 0.00f : 0.20f;
    const float WR_MISMATCH_PEN = 4.5f;

    vector<string> raw_codes(n_syl);
    for (size_t k = 0; k < n_syl; ++k) raw_codes[k] = keys[k].size() >= 2 ? keys[k].substr(0, 2) : keys[k];
    vector<char32_t> pinned(n_syl, U'\0');
    bool all_pinned = true;
    // Frozen blocks (text before a pick, beside a learned boundary, an unchanged input) keep their text like chosen
    // ones: the whole-sentence search must not rewrite them, as the per-block path does not.
    for (const auto &blk : blocks) {
      if (blk.chosen || blk.aux || blk.abbr || (blk.frozen && !repick_frozen_)) {
        for (size_t k = blk.a; k < blk.b && k < n_syl; ++k) pinned[k] = top[k];
      } else {
        all_pinned = false;
      }
    }

    auto span_matches_pin = [&](size_t i, const u32string &u) -> bool {
      for (size_t off = 0; off < u.size(); ++off) {
        if (pinned[i + off] && pinned[i + off] != u[off]) return false;
      }
      return true;
    };

    string zrm;
    zrm.reserve(2 * n_syl);
    for (const auto &c : raw_codes) zrm += c;

    vector<u32string> cands;
    std::unordered_set<u32string> seen_c;
    auto add_c = [&](const u32string &s) {
      if (s.size() == n_syl && span_matches_pin(0, s) && seen_c.insert(s).second) cands.push_back(s);
    };

    if (!all_pinned) {
      vector<string> sigs(n_syl);
      for (size_t k = 0; k < n_syl; ++k) {
        string sg = beam_step_key(raw_codes[k], alts);
        if (pinned[k]) {
          sg += '#';
          sg += encode(u32string(1, pinned[k]));
        }
        sigs[k] = std::move(sg);
      }
      if (bpe_last_beam_ < BEAM) {
        bpe_saved_dp_.clear();
        bpe_step_sigs_.clear();
      }
      bpe_last_beam_ = BEAM;
      size_t lcp = 0;
      while (lcp < n_syl && lcp < bpe_step_sigs_.size() && sigs[lcp] == bpe_step_sigs_[lcp] &&
             lcp + 1 < bpe_saved_dp_.size()) {
        ++lcp;
      }
      const size_t reuse = (lcp >= 6) ? (lcp - 5) : 0;
      beam_from_ = (int)reuse;

      auto expand_from = [&](size_t i, const vector<BpeHyp> &src_vec, const std::unordered_set<int> &prot_tids,
                             size_t min_dst, vector<vector<BpeHyp>> &dp) {
        if (pinned[i]) {
          // Single-char pinned advance (handles chosen, aux-narrowed, and abbreviated syllables cleanly).
          string p_u8 = encode(u32string(1, pinned[i]));
          auto enc = m.tok.encode(p_u8);
          if (enc.size() == 1 && i + 1 >= min_dst && i + 1 <= n_syl) {
            int ptid = enc[0];
            auto &dst = dp[i + 1];
            for (const auto &h : src_vec) {
              if (h.node < 0) continue;
              dst.push_back({h.node, ptid, -1, h.text + u32string(1, pinned[i]), h.score + m.lm.logp(h.node, ptid), false});
            }
            return;
          }
        }
        for (size_t L = 1; L <= 6 && i + L <= n_syl; ++L) {
          if (i + L < min_dst) continue;
          if (L == 1) {
            auto it = m.zrm_to_toks.find(raw_codes[i]);
            if (it != m.zrm_to_toks.end()) {
              auto &dst = dp[i + 1];
              for (size_t hi = 0; hi < src_vec.size(); ++hi) {
                const auto &h = src_vec[hi];
                if (h.node < 0) continue;
                for (const auto &opt : it->second) {
                  if (!span_matches_pin(i, opt.text)) continue;
                  float sc = h.score + m.lm.logp(h.node, opt.tid) + opt.rd_lp;
                  bool is_prot = (hi < 4 && !prot_tids.empty() && prot_tids.count(opt.tid) > 0);
                  dst.push_back({h.node, opt.tid, -1, h.text + opt.text, sc, is_prot});
                }
              }
            }
            if (!pinned[i] && !alts.empty()) {
              auto ait = alts.find(raw_codes[i]);
              if (ait != alts.end()) {
                auto &dst = dp[i + 1];
                for (const auto &[alt_code, pen] : ait->second) {
                  auto fit = m.zrm_to_toks.find(alt_code);
                  if (fit == m.zrm_to_toks.end()) continue;
                  for (const auto &h : src_vec) {
                    if (h.node < 0) continue;
                    for (const auto &opt : fit->second) {
                      float sc = h.score + m.lm.logp(h.node, opt.tid) + opt.rd_lp - pen;
                      dst.push_back({h.node, opt.tid, -1, h.text + opt.text, sc, false});
                    }
                  }
                }
              }
            }
          } else {
            if (zrm.size() < 2 * (i + L)) continue;
            auto it = m.zrm_to_toks.find(zrm.substr(2 * i, 2 * L));
            if (it == m.zrm_to_toks.end()) continue;
            auto &dst = dp[i + L];
            for (size_t hi = 0; hi < src_vec.size(); ++hi) {
              const auto &h = src_vec[hi];
              if (h.node < 0) continue;
              for (const auto &opt : it->second) {
                if (!span_matches_pin(i, opt.text)) continue;
                float sc = h.score + m.lm.logp(h.node, opt.tid) + opt.rd_lp;
                bool is_prot = (hi < 4 && !prot_tids.empty() && prot_tids.count(opt.tid) > 0);
                dst.push_back({h.node, opt.tid, -1, h.text + opt.text, sc, is_prot});
              }
            }
          }
        }
      };

      // First tokens of lexicon words (2-4 syllables) starting at syllable i; they get protected beam slots.
      auto prot_at = [&](size_t i) {
        std::unordered_set<int> prot_tids;
        if (zrm.size() == 2 * n_syl) {
          for (size_t L = 2; L <= 4 && i + L <= n_syl; ++L) {
            auto it_lj = m.zrm_to_lex_jumps.find(zrm.substr(2 * i, 2 * L));
            if (it_lj == m.zrm_to_lex_jumps.end()) continue;
            for (const auto &lj : it_lj->second) {
              if (!lj.tids.empty() && span_matches_pin(i, lj.text)) prot_tids.insert(lj.tids[0]);
            }
          }
        }
        return prot_tids;
      };

      vector<vector<BpeHyp>> dp(n_syl + 1);
      if (reuse == 0) {
        dp[0].push_back({-1, -1, tail_, U"", 0.f, false});
        bpe_saved_dp_.assign(1, dp[0]);
        bpe_step_sigs_.clear();
      } else {
        bpe_saved_dp_.resize(reuse + 1);
        bpe_step_sigs_.resize(reuse);
        dp[reuse] = bpe_saved_dp_[reuse];
        size_t start_replay = reuse > 6 ? reuse - 6 : 0;
        // Replayed expansions must protect the same lexicon tokens as a cold build would, or the same
        // typed string yields different candidates depending on whether the prefix cache was reused.
        for (size_t r = start_replay; r < reuse; ++r) {
          expand_from(r, bpe_saved_dp_[r], prot_at(r), reuse + 1, dp);
        }
      }

      for (size_t i = reuse; i < n_syl; ++i) {
        if (i > reuse) {
          auto &vec = dp[i];
          std::sort(vec.begin(), vec.end(), [](const BpeHyp &a, const BpeHyp &b) { return a.score > b.score; });
          vector<BpeHyp> pruned;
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
              int ch = token_prefixes_.child(h.parent_node, h.last_tid);
              if (ch >= 0) {
                h.node = ch;
              } else {
                vector<context_helpers::Piece> ps{{h.last_tid, 0, 0}};
                h.node = token_prefixes_.add(m.lm, h.parent_node, ps);
                if (h.node < 0) {
                  *tree_full = true;
                  return false;
                }
                any_added = true;
              }
            }
          }
          if (any_added) m.flush();
          if (bpe_saved_dp_.size() == i) {
            bpe_saved_dp_.push_back(vec);
            bpe_step_sigs_.push_back(sigs[i - 1]);
          }
        }
        if (dp[i].empty()) continue;

        expand_from(i, dp[i], prot_at(i), i + 1, dp);

        for (size_t L = 1; L <= 6 && i + L <= n_syl; ++L) {
          auto &dst = dp[i + L];
          if ((int)dst.size() > BEAM * 6) {
            std::sort(dst.begin(), dst.end(), [](const BpeHyp &a, const BpeHyp &b) {
              if (a.prot != b.prot) return a.prot > b.prot;
              return a.score > b.score;
            });
            vector<BpeHyp> kept;
            kept.reserve(BEAM * 4);
            int np = 0;
            vector<BpeHyp> rest;
            for (auto &h : dst) {
              if (h.prot && np < PROT_SLOTS * 3) { kept.push_back(std::move(h)); np++; }
              else rest.push_back(std::move(h));
            }
            if ((int)rest.size() > BEAM * 3) {
              std::nth_element(rest.begin(), rest.begin() + BEAM * 3, rest.end(),
                               [](const BpeHyp &a, const BpeHyp &b) { return a.score > b.score; });
              rest.resize(BEAM * 3);
            }
            for (auto &h : rest) kept.push_back(std::move(h));
            dst.swap(kept);
          }
        }
      }

      auto &fin = dp[n_syl];
      std::sort(fin.begin(), fin.end(), [](const BpeHyp &a, const BpeHyp &b) { return a.score > b.score; });
      for (const auto &h : fin) {
        add_c(h.text);
        if ((int)cands.size() >= std::max(BEAM, 16)) break;
      }

      // 1-span 500k lexicon word grafts (`L=2..4`) on top-3 beam survivors
      if (!cands.empty() && zrm.size() == 2 * n_syl) {
        struct Graft { float lp; u32string s; };
        vector<Graft> grafts;
        size_t n_base = std::min((size_t)3, cands.size());
        for (size_t bi = 0; bi < n_base; ++bi) {
          const u32string &base = cands[bi];
          for (size_t i = 0; i < n_syl; ++i) {
            for (size_t L = 2; L <= 4 && i + L <= n_syl; ++L) {
              auto it = m.code_lex.find(zrm.substr(2 * i, 2 * L));
              if (it == m.code_lex.end()) continue;
              u32string cur = base.substr(i, L);
              for (const auto &[lp, w] : it->second) {
                if (w != cur && span_matches_pin(i, w))
                  grafts.push_back({lp - 1.0f * (float)bi, base.substr(0, i) + w + base.substr(i + L)});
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
    }

    // Always include Rime decoder's top, upstream sentences (incl. recent 的/地/得 & carry_), and block overview alts!
    add_c(top);
    for (const auto &s : sentences) add_c(s);
    for (const auto &blk : blocks) {
      if (blk.chosen || blk.aux || blk.abbr || blk.user || (blk.frozen && !repick_frozen_) || blk.b <= blk.a) continue;
      const size_t blen = blk.b - blk.a;
      int b_added = 0;
      for (size_t fk = 5; fk < blk.fields.size() && b_added < 2; ++fk) {
        u32string w = decode(split(blk.fields[fk], '\x1f')[0]);
        if (w.size() == blen && w != top.substr(blk.a, blen)) {
          u32string ns = top;
          ns.replace(blk.a, blen, w);
          size_t prev_sz = cands.size();
          add_c(ns);
          if (cands.size() > prev_sz) ++b_added;
        }
      }
    }
    if (cands.empty()) return false;

    // Exact canonical BPE + clause-end EOS + dictionary rescore in ONE shared-prefix tree flush!
    vector<const vector<int> *> seqs;
    vector<int> end_nodes;
    seqs.reserve(cands.size());
    end_nodes.reserve(cands.size());
    bool any_new_nodes = false;
    for (const auto &c : cands) {
      const auto &ids = general_tokens(m, c);
      vector<context_helpers::Piece> ps;
      ps.reserve(ids.size());
      for (int id : ids) ps.push_back({id, 0, 0});
      int prev_lm_sz = m.lm.size();
      int en = ps.empty() ? tail_ : token_prefixes_.add(m.lm, tail_, ps);
      if (en < 0) {
        *tree_full = true;
        return false;
      }
      if (m.lm.size() > prev_lm_sz) any_new_nodes = true;
      seqs.push_back(&ids);
      end_nodes.push_back(en);
    }
    if (any_new_nodes) m.flush();

    auto word_ok = [&](const u32string &w, size_t pos) -> bool {
      bool has_poly = false;
      for (char32_t ch : w)
        if (m.polyphone_chars.count(ch)) { has_poly = true; break; }
      if (!has_poly) return true;
      auto it = m.word_readings.find(w);
      if (it == m.word_readings.end()) return true;
      for (const string &vc : it->second) {
        if (vc.size() != 2 * w.size()) continue;
        bool ok = true;
        for (size_t k = 0; k < w.size(); ++k) {
          if (!pinned[pos + k] && !syllable_matches(raw_codes[pos + k], vc.substr(2 * k, 2), &alts)) {
            ok = false;
            break;
          }
        }
        if (ok) return true;
      }
      return false;
    };

    float best_sc = -INFINITY;
    u32string best_c = top;
    out_scored->clear();
    out_scored->reserve(cands.size());
    for (size_t ci = 0; ci < cands.size(); ++ci) {
      const auto &ids = *seqs[ci];
      if (ids.empty()) continue;
      int nd = tail_;
      float s2 = 0.f;
      bool ok = true;
      for (int id : ids) {
        s2 += m.lm.logp(nd, id);
        nd = token_prefixes_.child(nd, id);
        if (nd < 0) { ok = false; break; }
      }
      if (!ok) continue;
      float eos_lp = 0.f;
      if (!m.punct_ids.empty()) {
        float mx = -1e30f;
        vector<float> plps(m.punct_ids.size());
        for (size_t pi = 0; pi < m.punct_ids.size(); ++pi) {
          plps[pi] = m.lm.logp(nd, m.punct_ids[pi]);
          if (plps[pi] > mx) mx = plps[pi];
        }
        double z_e = 0.0;
        for (float v : plps) z_e += std::exp((double)(v - mx));
        eos_lp = mx + (float)std::log(z_e);
      }

      float lex_lp = 0.f;
      int nw = (int)n_syl;
      float wr_pen = 0.f;
      float rd_single = 0.f;
      if (!m.lexicon.empty() && m.lexicon_log_total > 0) {
        vector<double> ldp(n_syl + 1, -1e30);
        vector<int> wcnt(n_syl + 1, 0);
        vector<size_t> prev(n_syl + 1, 0);
        ldp[0] = 0.0;
        for (size_t i = 0; i < n_syl; ++i) {
          if (ldp[i] < -1e29) continue;
          for (size_t j = i + 1; j <= std::min(n_syl, i + (size_t)4); ++j) {
            auto it = m.lexicon.find(cands[ci].substr(i, j - i));
            double w = (it != m.lexicon.end()) ? (std::log((double)it->second) - m.lexicon_log_total)
                                               : (j == i + 1 ? -m.lexicon_log_total - 2.0 : -1e30);
            if (w > -1e29 && ldp[i] + w > ldp[j]) {
              ldp[j] = ldp[i] + w;
              wcnt[j] = wcnt[i] + 1;
              prev[j] = i;
            }
          }
        }
        lex_lp = (float)ldp[n_syl];
        nw = wcnt[n_syl];
        for (size_t j = n_syl; j > 0;) {
          size_t i = prev[j];
          if (j - i >= 2) {
            bool any_unpinned = false;
            for (size_t k = i; k < j; ++k)
              if (!pinned[k]) any_unpinned = true;
            if (any_unpinned && !word_ok(cands[ci].substr(i, j - i), i)) wr_pen -= WR_MISMATCH_PEN;
          } else if (!pinned[i]) {
            float fpen = 0.f;
            const string &rcode = resolve_reading(m, raw_codes[i], cands[ci][i], &alts, &fpen);
            rd_single += m.reading_lp(rcode, cands[ci][i]) - fpen / std::max(0.1f, W_RD);
            if (m.is_rare(rcode, cands[ci][i]) && !m.is_wr_attested(rcode, cands[ci][i])) wr_pen -= 12.f;
          }
          j = i;
        }
      }
      float sc = s2 + EOS_W * eos_lp + W_RD * (rd_single + wr_pen) + W_LEX * lex_lp - W_NW * (float)nw +
                 sentence_memory_bonus(cands[ci]);
      out_scored->emplace(cands[ci], sc);
      if (sc > best_sc) {
        best_sc = sc;
        best_c = cands[ci];
      }
    }
    if (out_scored->empty()) return false;
    // Keep sentence-final `de` as `的` while right context has not yet been typed (matches character-LM rule).
    if (!best_c.empty() && !pinned.back() && raw_codes.back() == "de" && top.back() == U'的' &&
        (best_c.back() == U'地' || best_c.back() == U'得')) {
      u32string fixed_de = best_c;
      fixed_de.back() = U'的';
      if (out_scored->count(fixed_de)) best_c = std::move(fixed_de);
    }
    *out_winner = std::move(best_c);
    return true;
  }

  bool run_beam(Model &m, const vector<string> &keys, const vector<std::pair<int, char32_t>> &fixed,
                const AltMap &alts, int beam_limit) {
    if (m.general) {
      beams_.assign(1, {{U"", 0.f}});
      beam_keys_.clear();
      last_beam_width_ = 0;
      return true;
    }
    // The code beam expands one Han character per syllable. A fixed non-Han
    // run may re-tokenize previous characters; decoder sentences handle that case.
    if (m.mixed_bpe && std::any_of(fixed.begin(), fixed.end(), [](const auto &x) {
          return x.second && !is_han(x.second);
        })) {
      beams_.assign(1, {{U"", 0.f}});
      beam_keys_.clear();
      last_beam_width_ = 0;
      return true;
    }
    if (last_beam_width_ < beam_limit) {
      beams_.assign(1, {{U"", 0.f}});
      beam_keys_.clear();
    }
    last_beam_width_ = beam_limit;
    vector<string> step_keys;
    step_keys.reserve(keys.size());
    for (const auto &k : keys) step_keys.push_back(beam_step_key(k, alts));
    size_t step = 0;
    while (step < step_keys.size() && step < beam_keys_.size() && step_keys[step] == beam_keys_[step] &&
           step + 1 < beams_.size())
      step++;
    beams_.resize(step + 1);
    beam_keys_.resize(step);
    beam_from_ = (int)step;
    for (; step < keys.size(); step++) {
      for (const auto &b : beams_[step])
        if (node(m, b.text) < 0) return false;
      m.lm.flush();
      struct StepOpt {
        int tok;
        char32_t c;
        const string *code;
        float pen;
      };
      vector<StepOpt> options;
      if (fixed[step].second) {
        options.push_back({fixed[step].first, fixed[step].second, &keys[step], 0.f});
      } else {
        string code2 = keys[step].substr(0, 2);
        auto it = m.allowed.find(code2);
        if (it != m.allowed.end()) {
          options.reserve(it->second.size());
          for (const auto &[tok, c] : it->second) options.push_back({tok, c, &keys[step], 0.f});
        }
        auto ait = keys[step].size() == 2 ? alts.find(keys[step]) : alts.end();
        if (ait != alts.end()) {
          std::unordered_map<char32_t, size_t> seen;
          seen.reserve(options.size() * 2 + 16);
          for (size_t idx = 0; idx < options.size(); idx++) seen.emplace(options[idx].c, idx);
          for (const auto &[alt_code, pen] : ait->second) {
            auto a_allowed = m.allowed.find(alt_code);
            if (a_allowed == m.allowed.end()) continue;
            for (const auto &[tok, c] : a_allowed->second) {
              auto sit = seen.find(c);
              if (sit == seen.end()) {
                seen.emplace(c, options.size());
                options.push_back({tok, c, &alt_code, pen});
              } else if (pen < options[sit->second].pen) {
                options[sit->second].code = &alt_code;
                options[sit->second].pen = pen;
              }
            }
          }
        }
        if (options.empty()) {
          beams_.resize(step + 1);  // no character has this code: the beam stops here
          return true;
        }
      }
      vector<Beam> next;
      for (const auto &b : beams_[step]) {
        int parent = node(m, b.text);
        for (const auto &opt : options) {
          float s = b.score + m.lm.logp(parent, opt.tok) - opt.pen;
          if (!fixed[step].second) s += reading_w_ * m.reading_lp(*opt.code, opt.c);
          if (!mem_by_last_.empty() && !b.text.empty()) {
            s += suffix_memory_bonus_parts(b.text, opt.c);
          }
          if ((int)next.size() == beam_limit && s <= next.back().score) continue;
          u32string text = b.text;
          text.push_back(opt.c);
          auto at = std::upper_bound(next.begin(), next.end(), s, [](float v, const Beam &x) { return v > x.score; });
          next.insert(at, {std::move(text), s});
          if ((int)next.size() > beam_limit) next.pop_back();
        }
      }
      beams_.push_back(std::move(next));
      beam_keys_.push_back(step_keys[step]);
    }
    return true;
  }

  // Names, see the header. `pr` holds the five tag probabilities of every character of `top` (O, B-PER, I-PER, B-LOC,
  // I-LOC). Names are cut by the rule the head was trained with (retrain distill/ner_ltp.py spans): B starts one, I of the
  // same type continues it, an I after anything else starts one, fewer than two characters is none; kept when the least
  // probability of the chosen tags inside is at least entity_threshold; at most kEntityMax characters.
  // A name touching a block the user chose, the focused block, one narrowed by aux letters, or one with an abbreviated
  // syllable stays as it is. Blocks are cut only at syllable boundaries of a key that is the typed input (a key the input
  // does not spell letter by letter cannot be cut). Only the blocks change, never a character.
  // A block that nova_sentences would freeze on the next key (frozen_lines: not the last, two characters or more, share
  // at least 50 or age at least 2, outside the last decoder word) must end in a block that it freezes too, else the name
  // is left alone: one character would otherwise be decoded again, or merged with the last block, and the frozen text
  // would change. The reverse holds too: characters of the last decoder word, which nova_sentences leaves open because
  // the next syllables may still change the whole word, must not end in a block it freezes (a name that starts before
  // that word and would be frozen whole is left alone). The merged block takes the larger age and share of its parts,
  // at least the age a frozen block needs if any part was frozen. Marks: '&' two or more blocks made one; '%' (a name
  // cut out of one block) is no longer made.
  void merge_entities(Model &m, vector<Block> &blocks, const u32string &top, const vector<float> &pr, size_t typo_lines,
                      const std::function<double(Block &)> &assess, int *merged, int *split_out) {
    const size_t n = top.size();
    if (pr.size() != 5 * n) return;
    vector<int> tag(n);
    vector<float> conf(n);
    for (size_t k = 0; k < n; k++) {
      int t = 0;
      for (int j = 1; j < 5; j++)
        if (pr[5 * k + j] > pr[5 * k + t]) t = j;
      tag[k] = t;
      conf[k] = pr[5 * k + t];
    }
    vector<std::pair<size_t, size_t>> names;
    for (size_t i = 0; i < n;) {
      if (!tag[i]) {
        i++;
        continue;
      }
      int kind = tag[i] <= 2 ? 1 : 3;
      size_t j = i + 1;
      while (j < n && tag[j] == kind + 1) j++;
      float least = 1.f;
      for (size_t k = i; k < j; k++) least = std::min(least, conf[k]);
      if (j - i >= 2 && j - i <= kEntityMax && least >= entity_thr_) names.emplace_back(i, j);
      i = j;
    }
    if (names.empty()) return;

    // The last decoder word, as nova_sentences keeps it in nova_tree_groups: its blocks are not frozen.
    long long open_from = -1;
    if (typo_lines == 0) {
      rime::Context *ctx = engine_->context();
      string groups = ctx ? ctx->get_property("nova_tree_groups") : "";
      string last_to = blocks.back().fields[2];
      for (const auto &line : split(groups, '\n')) {
        size_t colon = line.find(':');
        if (colon != string::npos && line.substr(colon + 1) == last_to) open_from = atoll(line.c_str());
      }
    }
    std::set<string> used_bounds;  // `byte offset:left code:right code` lines of nova_bounds_used: the offsets
    if (rime::Context *ctx = engine_->context())
      for (const auto &line : split(ctx->get_property("nova_bounds_used"), '\n')) {
        size_t colon = line.find(':');
        if (colon != string::npos) used_bounds.insert(line.substr(0, colon));
      }
    auto share_of = [](const Block &b) {
      auto parts = split(b.fields[4], '\x1f');
      return parts.size() > 1 ? atoi(parts[1].c_str()) : 0;
    };
    auto age_of = [](const Block &b) {
      size_t at = b.fields[0].find('a');
      return at == string::npos ? 0 : atoi(b.fields[0].c_str() + at + 1);
    };
    // Would nova_sentences freeze this block on the next key, were it block `i` of `list`?
    auto freezes = [&](const vector<Block> &list, size_t i, bool by_value) {
      const Block &b = list[i];
      return i + 1 < list.size() + typo_lines && b.b - b.a >= 2 && !(open_from >= 0 && atoll(b.fields[1].c_str()) >= open_from) &&
             (!by_value || share_of(b) >= 50 || age_of(b) >= 2);
    };
    // A block's piece [lo, hi) of its characters: block with the key, bytes and text of the piece.
    auto piece = [&](const Block &src, size_t lo, size_t hi) {
      vector<size_t> lens = syllable_lens(src.fields[3]);
      size_t from = atol(src.fields[1].c_str()), off_lo = 0, off_hi = 0;
      for (size_t k = 0; k < hi; k++) {
        if (k < lo) off_lo += lens[k];
        off_hi += lens[k];
      }
      Block nb = src;
      nb.fields = {string("0") + (src.frozen ? "s" : "") + "a" + std::to_string(age_of(src)), std::to_string(from + off_lo),
                   std::to_string(from + off_hi), src.fields[3].substr(off_lo, off_hi - off_lo), ""};
      nb.a = src.a + lo;
      nb.b = src.a + hi;
      nb.fields[4] = encode(top.substr(nb.a, nb.b - nb.a)) + "\x1f" + std::to_string(share_of(src));
      nb.alt.clear();
      nb.mark = 0;
      return nb;
    };
    auto cuttable = [&](const Block &b) {
      vector<size_t> lens = syllable_lens(b.fields[3]);
      return lens.size() == b.b - b.a && b.fields[3].size() == (size_t)(atol(b.fields[2].c_str()) - atol(b.fields[1].c_str()));
    };

    for (auto [x, y] : names) {
      size_t p = blocks.size(), q = 0;
      for (size_t i = 0; i < blocks.size(); i++)
        if (blocks[i].a < y && blocks[i].b > x) {
          if (p == blocks.size()) p = i;
          q = i;
        }
      if (p == blocks.size()) continue;
      if (p == q) continue;  // already one block, or inside one block: not cut out (see the header)
      bool skip = false;
      for (size_t i = p; i <= q; i++) skip = skip || blocks[i].chosen || blocks[i].focus || blocks[i].aux || blocks[i].abbr;
      const bool cut_l = blocks[p].a < x, cut_r = blocks[q].b > y;
      // A boundary nova_sentences took from nova_bounds (the user's [ ] choices) is forgotten at commit when no
      // block edge is left there, so a name is not merged across one.
      for (size_t i = p; i < q; i++) skip = skip || used_bounds.count(blocks[i].fields[2]);
      if (skip || (cut_l && !cuttable(blocks[p])) || (cut_r && !cuttable(blocks[q]))) continue;
      // frozen text must stay frozen
      bool was_frozen = false;
      for (size_t i = p; i <= q; i++) was_frozen = was_frozen || freezes(blocks, i, true);
      vector<Block> made;  // what replaces blocks p..q
      if (cut_l) made.push_back(piece(blocks[p], 0, x - blocks[p].a));
      Block e = piece(blocks[p], x - blocks[p].a, p == q ? y - blocks[p].a : blocks[p].b - blocks[p].a);
      bool all_frozen = blocks[p].frozen;
      int age = age_of(blocks[p]), share = share_of(blocks[p]);
      for (size_t i = p + 1; i <= q; i++) {
        Block t = piece(blocks[i], 0, i == q ? y - blocks[i].a : blocks[i].b - blocks[i].a);
        e.fields[2] = t.fields[2];
        e.fields[3] += t.fields[3];
        e.swapped = e.swapped || blocks[i].swapped;
        e.de = e.de || blocks[i].de;
        all_frozen = all_frozen && blocks[i].frozen;
        age = std::max(age, age_of(blocks[i]));
        share = std::max(share, share_of(blocks[i]));
      }
      e.b = y;
      e.frozen = all_frozen;
      if (was_frozen) age = std::max(age, 2);
      e.fields[0] = string("0") + (all_frozen ? "s" : "") + "a" + std::to_string(age);
      e.fields[4] = encode(top.substr(x, y - x)) + "\x1f" + std::to_string(share);
      e.mark = q > p ? '&' : '%';
      made.push_back(std::move(e));
      if (cut_r) made.push_back(piece(blocks[q], y - blocks[q].a, blocks[q].b - blocks[q].a));
      vector<Block> view(blocks.begin(), blocks.begin() + p);  // the blocks as they would be after the change
      view.insert(view.end(), made.begin(), made.end());
      view.insert(view.end(), blocks.begin() + q + 1, blocks.end());
      bool ok = true;
      for (size_t i = 0; i < made.size(); i++)
        for (size_t j = p; j <= q; j++) {
          if (blocks[j].a >= made[i].b || blocks[j].b <= made[i].a) continue;
          if (freezes(blocks, j, true) && !freezes(view, p + i, false)) ok = false;
          // text of the last decoder word stays open
          if (open_from >= 0 && atoll(blocks[j].fields[1].c_str()) >= open_from && freezes(view, p + i, true)) ok = false;
        }
      if (!ok) continue;
      for (auto &b : made) assess(b);
      blocks.erase(blocks.begin() + p, blocks.begin() + q + 1);
      blocks.insert(blocks.begin() + p, made.begin(), made.end());
      (made.size() > 0 && made[cut_l ? 1 : 0].mark == '&' ? *merged : *split_out)++;
    }
  }
  static constexpr size_t kEntityMax = 6;

  // A re-picked block keeps the edges of the decoder's words: for zjuibuuixm the decoder has 咱|时不时|先, GPT-2
  // re-picks 暂, 时不实 and 现, and 时不实 is no word. Every run of adjacent re-picked blocks that holds such a block
  // (two characters or more, not in nova_lexicon.txt) is cut again into lexicon words by count, as lexicon_split in
  // nova_sentences.lua does: 暂时|不|实现. Blocks GPT-2 left alone keep their edges: the lexicon has no 王毅 or 过道里,
  // which the decoder and the entity head put together. Only the blocks change, never a character. Runs stop at
  // blocks the user chose, the focused block, blocks narrowed by aux letters, frozen ones, ones with an abbreviated
  // syllable or a key the input does not spell letter by letter, and at boundaries from nova_bounds.
  //
  // With the segmentation head in the model file, its cuts replace the lexicon's: the head tags the final first
  // sentence (a block starts at character k when its chance is 0.5 or more), and a run is cut again wherever a word
  // of the head joins characters of two blocks. The head knows names and words outside the lexicon.
  void resegment(Model &m, vector<Block> &blocks, const u32string &top, const std::function<double(Block &)> &assess) {
    if (blocks.size() < 2) return;
    vector<bool> head_cut;  // per character of top: a block starts here, by the segmentation head; empty = lexicon
    if (!m.general && m.lm.has_seg() && (!m.mixed_bpe || context_helpers::character_aligned(m.tok, top))) {
      bool any_swapped = false;
      for (const auto &b : blocks) any_swapped = any_swapped || b.swapped;
      if (!any_swapped) return;
      vector<int> chain;
      vector<float> pr;
      bool ok = true;
      for (size_t k = 1; ok && k <= top.size(); k++) {
        int id = node(m, top.substr(0, k));
        if (id < 0) ok = false;
        else chain.push_back(id);
      }
      if (ok) m.lm.flush();
      if (ok && m.lm.seg_probs(chain, &pr)) {
        head_cut.assign(top.size() + 1, true);
        for (size_t k = 1; k < top.size(); k++) head_cut[k] = pr[2 * k + 1] >= 0.5f;
      }
    }
    if (head_cut.empty() && m.lexicon.empty()) return;
    auto known = [&](const u32string &w) { return m.lexicon.count(w) > 0; };
    std::set<string> used_bounds;
    if (rime::Context *ctx = engine_->context())
      for (const auto &line : split(ctx->get_property("nova_bounds_used"), '\n')) {
        size_t colon = line.find(':');
        if (colon != string::npos) used_bounds.insert(line.substr(0, colon));
      }
    auto age_of = [](const Block &b) {
      size_t at = b.fields[0].find('a');
      return at == string::npos ? 0 : atoi(b.fields[0].c_str() + at + 1);
    };
    auto free_block = [&](const Block &b) {
      vector<size_t> lens = syllable_lens(b.fields[3]);
      return !b.chosen && !b.focus && !b.aux && !b.abbr && !b.frozen && !b.mark && lens.size() == b.b - b.a &&
             b.fields[3].size() == (size_t)(atol(b.fields[2].c_str()) - atol(b.fields[1].c_str()));
    };
    auto broken = [&](const Block &b) {
      return b.swapped && b.b - b.a >= 2 && !known(top.substr(b.a, b.b - b.a));
    };
    for (size_t p = 0; p < blocks.size(); p++) {
      if (!free_block(blocks[p])) continue;
      size_t q = p;
      while (q + 1 < blocks.size() && free_block(blocks[q + 1]) && !used_bounds.count(blocks[q].fields[2]) &&
             blocks[q].swapped && blocks[q + 1].swapped)
        q++;
      bool any = !head_cut.empty();  // the head: the word check below decides
      for (size_t i = p; i <= q; i++) any = any || broken(blocks[i]);
      if (!any) {
        p = q;
        continue;
      }
      const size_t x0 = blocks[p].a, n = blocks[q].b - x0;
      vector<size_t> cuts;  // word ends, relative to x0
      if (!head_cut.empty()) {
        for (size_t j = 1; j <= n; j++)
          if (j == n || head_cut[x0 + j]) cuts.push_back(j);
      } else {
        // Best cut of the run's text: sum of ln(count / total) per word; a single character not in the list counts 1.
        vector<double> best(n + 1, -INFINITY);
        vector<size_t> from(n + 1, 0);
        best[0] = 0;
        for (size_t i = 0; i < n; i++) {
          if (best[i] == -INFINITY) continue;
          for (size_t j = i + 1; j <= n && j - i <= kWordMax; j++) {
            auto it = m.lexicon.find(top.substr(x0 + i, j - i));
            double count = it != m.lexicon.end() ? it->second : (j - i == 1 ? 1 : 0);
            if (count <= 0) continue;
            double s = best[i] + std::log(count) - m.lexicon_log_total;
            if (s > best[j]) {
              best[j] = s;
              from[j] = i;
            }
          }
        }
        for (size_t j = n; j > 0; j = from[j]) cuts.push_back(j);
        std::reverse(cuts.begin(), cuts.end());
      }
      // Byte offset in the input and key of every character of the run.
      vector<size_t> at{(size_t)atol(blocks[p].fields[1].c_str())};
      vector<string> keys;
      vector<int> ages;
      vector<bool> swapped;
      for (size_t i = p; i <= q; i++) {
        size_t off = 0;
        for (size_t len : syllable_lens(blocks[i].fields[3])) {
          keys.push_back(blocks[i].fields[3].substr(off, len));
          off += len;
          at.push_back(at.back() + len);
          ages.push_back(age_of(blocks[i]));
          swapped.push_back(blocks[i].swapped);
        }
      }
      // The new cut is taken only where a lexicon word joins characters of two blocks (暂+时, 实+现): the blocks such
      // words touch take it, the others keep their edges. A block that is no word is not just split (所租, 林炎).
      vector<bool> hit(q - p + 1, false);
      auto block_of = [&](size_t rel) {
        size_t i = p;
        while (blocks[i].b <= x0 + rel) i++;
        return i - p;
      };
      {
        size_t lo = 0;
        for (size_t hi : cuts) {
          size_t first = block_of(lo), last = block_of(hi - 1);
          if (first != last && (m.lexicon.empty() || hi - lo < 2 || known(top.substr(x0 + lo, hi - lo))))
            for (size_t i = first; i <= last; i++) hit[i] = true;
          lo = hi;
        }
      }
      if (std::find(hit.begin(), hit.end(), true) == hit.end()) {
        p = q;
        continue;
      }
      auto make = [&](size_t lo, size_t hi) {
        Block nb = blocks[p];
        nb.a = x0 + lo;
        nb.b = x0 + hi;
        string key;
        int age = 0;
        bool sw = false;
        for (size_t k = lo; k < hi; k++) {
          key += keys[k];
          age = std::max(age, ages[k]);
          sw = sw || swapped[k];
        }
        nb.fields = {"0a" + std::to_string(age), std::to_string(at[lo]), std::to_string(at[hi]), key,
                     encode(top.substr(nb.a, nb.b - nb.a)) + "\x1f"};
        nb.swapped = sw;
        nb.de = false;
        nb.alt.clear();
        assess(nb);
        return nb;
      };
      vector<Block> made;
      for (size_t i = 0; i <= q - p; i++) {
        if (!hit[i]) {
          made.push_back(blocks[p + i]);
          continue;
        }
        size_t k = i;
        while (k + 1 <= q - p && hit[k + 1]) k++;
        size_t lo = blocks[p + i].a - x0, gh = blocks[p + k].b - x0;
        for (size_t hi : cuts)
          if (hi > lo && hi <= gh) {
            made.push_back(make(lo, hi));
            lo = hi;
          }
        // A word may start inside this group and end in a block that did not take the cut (hi > gh, skipped above):
        // keep the leftover characters as one block so the tree still covers every character of the top sentence.
        if (lo < gh) made.push_back(make(lo, gh));
        i = k;
      }
      const size_t count = made.size();
      blocks.erase(blocks.begin() + p, blocks.begin() + q + 1);
      blocks.insert(blocks.begin() + p, std::make_move_iterator(made.begin()), std::make_move_iterator(made.end()));
      resegments_++;
      p += count - 1;
    }
  }
  static constexpr size_t kWordMax = 8;

  bool rewrite(Model &m, const string &tree, vector<u32string> sentences, string *out, string *info) {
    vector<Block> blocks;
    vector<string> keys;  // code of each syllable, plus the chosen character when the block is chosen
    vector<std::pair<int, char32_t>> fixed;
    u32string top;
    // Typo tail (t flag): raw letters after a syllable that does not parse, with corrected codes
    // from nova_sentences as alternatives. Passed through as is; GPT-2 does not score it.
    vector<string> typo_lines;
    bool typo_alts = false;
    for (const auto &line : split(tree, '\n')) {
      if (line.empty()) continue;
      Block blk;
      blk.fields = split(line, '\t');
      if (blk.fields.size() < 5) return false;
      const string &flags = blk.fields[0];
      if (flags.find('t') < flags.find('a')) {
        typo_lines.push_back(line);
        typo_alts = typo_alts || blk.fields.size() > 5;
        continue;
      }
      blk.chosen = flags[0] == '1';
      blk.focus = flags.find('f') < flags.find('a');
      blk.aux = flags.find('x') < flags.find('a');
      blk.frozen = flags.find('s') < flags.find('a');
      blk.user = flags.find('w') < flags.find('a');
      vector<string> codes = codes_of(blk.fields[3]);
      u32string text = decode(split(blk.fields[4], '\x1f')[0]);
      if (codes.empty() || codes.size() != text.size()) return false;
      for (const auto &c : codes) blk.abbr = blk.abbr || c[1] == kWildcard;
      blk.a = top.size();
      blk.b = blk.a + text.size();
      for (size_t k = 0; k < codes.size(); k++) {
        keys.push_back(blk.chosen ? codes[k] + encode(text.substr(k, 1)) : codes[k]);
        fixed.emplace_back(blk.chosen ? std::make_pair(token(m, text[k]), text[k]) : std::make_pair(0, U'\0'));
      }
      top += text;
      blocks.push_back(std::move(blk));
    }
    if (blocks.empty()) return false;
    // Blocks the user chose (1), narrowed with an aux code (x) or that are learned words (w), as typed: committed,
    // only out-of-lexicon runs inside these go into copy bias and personal memory (see the commit handler).
    vector<std::pair<size_t, size_t>> chosen_spans;
    for (const auto &blk : blocks)
      if (blk.chosen || blk.aux || blk.user) chosen_spans.emplace_back(blk.a, blk.b);
    rime::Context *rctx = engine_->context();
    const string alts_prop = rctx ? rctx->get_property("nova_qp_alt") : "";
    const string overview_prop = rctx ? rctx->get_property("nova_overview_mode") : "";
    const string cur_inp = rctx ? rctx->input() : "";
    const bool is_idle_now = rctx && !cur_inp.empty() && rctx->get_property("nova_idle_state") == cur_inp;
    const bool rr_sync_now = reranker_sync_ || reranker_idle_ms_ <= 0;
    // reranker_weight 0 switches the reranker off: no Stage-2 work at all.
    const bool has_rr = reranker_w_ > 0.0 && reranker_ready() != nullptr;
    // Fast-path for odd Shuangpin keys (trailing incomplete consonant where nova_sentences freezes all blocks):
    // every block is frozen and syllable keys/context/mode are unchanged, so the previous rewritten tree is exact.
    if (!is_idle_now && !rr_sync_now && !repick_frozen_ && typo_lines.empty() && !last_out_tree_.empty() &&
        keys == last_out_keys_ && top == last_out_top_ && blocks.size() == last_out_blocks_ &&
        alts_prop == last_out_alts_ && overview_prop == last_out_overview_ && history_ == last_out_history_) {
      bool all_plain_frozen = true;
      for (const auto &blk : blocks) {
        if (!blk.frozen || blk.focus || blk.aux || blk.chosen || blk.abbr) {
          all_plain_frozen = false;
          break;
        }
      }
      if (all_plain_frozen) {
        if (has_rr && (int)keys.size() >= reranker_min_syllables_) {
          if (rr_state_) {
            std::lock_guard<std::mutex> lk(rr_state_->mu);
            rr_state_->gen++;
          }
          request_idle_ms(rctx, reranker_idle_ms_);
        }
        *out = last_out_tree_;
        *info = " cached_frozen";
        shown_top_ = last_out_top_;
        prev_top_ = last_out_top_;
        last_keys_ = keys;
        mem_input_ = cur_inp;
        shown_orange_ = last_out_orange_;
        shown_picked_ = chosen_spans;
        retexted_ = !sentences.empty() && shown_top_ != sentences[0];
        return true;
      }
    }
    if (m.lm.lora_count() > 0) {
      string dom = route_domain(app_id_, history_);
      int lid = m.lm.find_lora(dom);
      if (lid != m.lm.active_lora()) {
        m.lm.set_active_lora(lid);
        context_.clear();
        tail_ = -1;
        reset_tree();
      }
    }
    rebuild_doc_bias(m);
    prepare(m, nullptr);
    const size_t est_tokens = m.general ? top.size() * 3 : top.size();
    if (est_tokens + context_.size() + 2 > (size_t)m.lm.max_pos()) return false;
    const u32string given = top;  // the tree's text, before anything here changes it
    // Short inputs (1-2 syllables) with no left context are better served by the dictionary + userdb:
    // still score them for orange hints, but do not override the first choice. With context (text committed
    // before, not cleared by nova_lm_reset or context_timeout) GPT-2 repicks as usual: on nova-eval, the last
    // 1/2 characters of a sentence typed after the text before them are right 94.9%/99.0% with the repick,
    // 50.5%/90.9% without; with no context, skipping it is better (single characters 68.0% -> 73.6%).
    const bool can_repick = repick_ && ((int)keys.size() >= repick_min_syllables_ || (!history_.empty() && !surrounding_new_sentence_) || !pending_u32_.empty());
    // 的/地/得, see the header. `recent` are the places still open to GPT-2.
    vector<std::pair<size_t, Block *>> recent;
    if (can_repick && de_margin_ >= 0)
      for (auto &blk : blocks) {
        if (blk.chosen || blk.aux || blk.frozen) continue;
        for (size_t k = blk.a; k < blk.b; k++) {
          if (keys[k] != "de" || !is_de(top[k])) continue;
          if (k + kDeWindow >= top.size()) {
            recent.emplace_back(k, &blk);
          } else if (k < last_top_.size() && is_de(last_top_[k]) && last_top_[k] != top[k]) {
            top[k] = last_top_[k];
            blk.de = true;
          }
        }
      }
    sentences.erase(std::remove_if(sentences.begin(), sentences.end(), [&](const u32string &s) { return s.size() != top.size(); }),
                    sentences.end());
    if (std::find(sentences.begin(), sentences.end(), top) == sentences.end()) sentences.insert(sentences.begin(), top);
    for (const auto &[k, blk] : recent)
      for (char32_t c : kDe)
        if (c != top[k]) {
          u32string v = top;
          v[k] = c;
          if (std::find(sentences.begin(), sentences.end(), v) == sentences.end()) sentences.push_back(std::move(v));
        }
    if (carry_.size() == top.size()) {  // see the header: the last key's sentence around the chosen blocks
      u32string carry = carry_;
      for (const auto &blk : blocks)
        if (blk.chosen) carry.replace(blk.a, blk.b - blk.a, top, blk.a, blk.b - blk.a);
      if (std::find(sentences.begin(), sentences.end(), carry) == sentences.end()) sentences.push_back(carry);
    }

    // Display memory (memory_syllables_ > 0): how much of the last key's sentence still stands, 0 = none. Only while
    // the user types on at the end: deleting, a focused block, a pick (nova_open_from) or a [ / ] recut
    // (nova_redecode) leave the sentence to the model as before.
    auto memory_bound = [&](const u32string &t) -> size_t {
      if (memory_syllables_ <= 0 || tail_guess_now_ || last_top_.empty() || !rctx || t.empty()) return 0;
      const string in_now = rctx->input();
      if (in_now.empty() || in_now.size() < mem_input_.size()) return 0;
      for (const auto &blk : blocks)
        if (blk.focus) return 0;
      string rd = rctx->get_property("nova_redecode");
      size_t c2 = rd.find(':');
      if (c2 != string::npos) c2 = rd.find(':', c2 + 1);
      if (c2 != string::npos && rd.substr(c2 + 1) == in_now) return 0;
      if (!rctx->get_property("nova_open_from").empty()) return 0;
      // The character being typed never counts toward the window: in quanpin the letters of one syllable keep the
      // sentence length, and the window must not slide until the next syllable starts (as at a 自然码 even key).
      size_t settled = std::min(last_top_.size(), t.size() - 1);
      settled = settled > (size_t)memory_syllables_ ? settled - memory_syllables_ : 0;
      for (size_t i = 0; i < settled; i++)
        if (i >= last_keys_.size() || i >= keys.size() || keys[i] != last_keys_[i]) {
          settled = i;
          break;
        }
      // Keep the cut where neither the last key's words nor this key's are torn apart with different characters on
      // the two sides: 八桂|档案 then 把|归档|按钮 cannot keep 八 (八归档按钮), so it keeps nothing; 很难|往前走 then
      // 很|难忘|前走了 keeps 往 (前走 is the same in both).
      for (size_t c = settled; c > 0;) {
        size_t nc = c;
        for (size_t k = 0; k + 1 < last_bounds_.size(); k++)
          if (last_bounds_[k] < c && c < last_bounds_[k + 1]) {
            const size_t ob = last_bounds_[k + 1];
            if (ob > t.size() || t.compare(c, ob - c, last_top_, c, ob - c) != 0) nc = std::min(nc, last_bounds_[k]);
          }
        for (const auto &blk : blocks)
          if (blk.a < c && c < blk.b && t.compare(blk.a, c - blk.a, last_top_, blk.a, c - blk.a) != 0)
            nc = std::min(nc, blk.a);
        if (nc == c) break;
        c = nc;
        settled = c;
      }
      return settled;
    };
    // The remembered sentence (remembered blocks + this key's tail) is scored with the decoder's sentences, so a
    // restored block's share compares it with the model's reading instead of reading 0 when the beam pruned it.
    if (const size_t bound = memory_bound(top)) {
      u32string cand = top;
      for (const auto &blk : blocks) {
        if (blk.b > bound) break;
        if (blk.chosen || blk.aux || blk.abbr || blk.frozen) continue;
        cand.replace(blk.a, blk.b - blk.a, last_top_, blk.a, blk.b - blk.a);
      }
      if (cand != top && std::find(sentences.begin(), sentences.end(), cand) == sentences.end()) sentences.push_back(cand);
    }
    const AltMap alts = parse_qp_alt(alts_prop);
    const int cur_beam = (has_rr && (is_idle_now || rr_sync_now)) ? beam_ : std::min(beam_, 20);
    std::unordered_map<u32string, float> scored;
    u32string bpe_winner;
    bool bpe_applied = false;
    if (m.bpe_v3) {
      // Only a full tree is worth a rebuild and retry; any other failure is deterministic for this input. Either way,
      // if the BPE search does not produce a result the key falls back to the decoder-scored path below instead of
      // skipping the rerank.
      for (int attempt = 0;; attempt++) {
        bool tree_full = false;
        if (run_bpe_v3(m, blocks, keys, top, sentences, alts, 12, &scored, &bpe_winner, &tree_full)) {
          bpe_applied = true;
          break;
        }
        if (!tree_full || attempt) break;
        m.lm.truncate((int)context_.size());
        reset_tree();
      }
      if (!bpe_applied) {
        scored.clear();
        bpe_winner.clear();
        // The BPE path never maintains the decoder beam: start it cold, but keep the BPE prefix cache.
        beams_.assign(1, {{U"", 0.f}});
        beam_keys_.clear();
        last_beam_width_ = 0;
      }
    }
    if (!bpe_applied) {
      for (int attempt = 0;; attempt++) {
        size_t step = 0;
        if (last_beam_width_ >= cur_beam) {
          while (step < keys.size() && step < beam_keys_.size() && beam_step_key(keys[step], alts) == beam_keys_[step] &&
                 step + 1 < beams_.size())
            step++;
        }
        bool ok = add_all(m, sentences, std::min(step, beams_.size() - 1)) && run_beam(m, keys, fixed, alts, cur_beam);
        if (ok) break;
        if (attempt || m.lm.is_hybrid()) return false;
        m.lm.truncate((int)context_.size());  // tree full: keep the context, start the prefixes over
        reset_tree();
      }
      // The entity head reads the first sentence whole, so its last node goes into this flush too. Without room in the
      // tree the head is skipped on this key (see below); the orange marks and repicks go on.
      if (!m.general && entity_ && m.lm.has_ent() && !sentences.empty() &&
          (!m.mixed_bpe || context_helpers::character_aligned(m.tok, sentences.front()))) node(m, sentences.front());
      m.flush();
    }

    // Sentence scores: decoder sentences and full-length beam sentences, without duplicates.
    u32string words(top.size(), U'\0');  // see score()
    for (const auto &blk : blocks)
      if (blk.b - blk.a > 1) words.replace(blk.a, blk.b - blk.a, top, blk.a, blk.b - blk.a);
    if (!bpe_applied) {
      for (const auto &s : sentences) scored.emplace(s, score(m, s, &words, &keys, &alts));
      if (beams_.size() == top.size() + 1)
        for (const auto &b : beams_.back())
          scored.emplace(b.text, b.score + word_reading_penalty(m, b.text, &words, &keys, &alts));
    }

    // Single-model dual-mode self-rerank: active typing stays 100% KV-cached causal; on pause (or
    // NOVA_SELF_RERANK=1 / "w_causal,w_py"), re-score top-24 candidates with the SAME model using
    // `[CLS] + ctx + [PY_SEP] + full_zrm + [GEN_SEP]` lookahead + clause-end `0.25 * eos_lp`.
    if (m.lm.has_pinyin_cond() && !has_rr && !m.general && (int)keys.size() >= 3 && typo_lines.empty()) {
      const char *sr_env = getenv("NOVA_SELF_RERANK");
      const bool sr_disabled = sr_env && !strcmp(sr_env, "0");
      const bool sr_force = sr_env && strcmp(sr_env, "0") != 0 && sr_env[0] != '\0';
      if (!sr_disabled) {
        if (!is_idle_now && !rr_sync_now && !sr_force) {
          request_idle_ms(rctx, reranker_idle_ms_);
        } else {
          float w_causal = 0.5f, w_py = 1.0f;
          if (sr_force && strchr(sr_env, ',')) {
            char *endp = nullptr;
            w_causal = strtof(sr_env, &endp);
            if (endp && *endp == ',') w_py = strtof(endp + 1, nullptr);
          }
          auto eos_bonus = [&](const u32string &cand) -> float {
            if (m.punct_ids.empty()) return 0.f;
            int en = node(m, cand);
            if (en < 0) return 0.f;
            float mx = -1e30f;
            vector<float> plps(m.punct_ids.size());
            for (size_t pi = 0; pi < m.punct_ids.size(); ++pi) {
              plps[pi] = m.lm.logp(en, m.punct_ids[pi]);
              if (plps[pi] > mx) mx = plps[pi];
            }
            double ez = 0.0;
            for (float v : plps) ez += std::exp((double)(v - mx));
            return kCharEosWeight * (mx + (float)std::log(ez));
          };
          vector<std::pair<float, u32string>> ranked;
          ranked.reserve(scored.size());
          for (const auto &[s, sc] : scored) ranked.emplace_back(sc, s);
          std::sort(ranked.begin(), ranked.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
          vector<u32string> pool;
          std::unordered_map<u32string, float> causal_sc;
          for (const auto &[sc, s] : ranked) {
            if (pool.size() < 24 || s == top) {
              pool.push_back(s);
              causal_sc.emplace(s, sc);
            }
          }
          if (!pool.empty()) {
            // Add final char nodes on causal tree for exact clause-end eos_lp
            bool causal_eos_ok = !m.punct_ids.empty();
            if (causal_eos_ok) {
              for (const auto &s : pool)
                if (node(m, s) < 0) { causal_eos_ok = false; break; }
              if (causal_eos_ok) {
                m.flush();
                for (const auto &s : pool) causal_sc[s] += eos_bonus(s);
              }
            }
            prepare(m, &keys);
            bool py_ok = add_all(m, pool, 0);
            bool py_eos_ok = py_ok && !m.punct_ids.empty();
            if (py_eos_ok) {
              for (const auto &s : pool)
                if (node(m, s) < 0) { py_eos_ok = false; break; }
            }
            if (py_ok) {
              m.flush();
              std::unordered_map<u32string, float> fused;
              for (const auto &s : pool) {
                float py_s = score(m, s, &words, &keys, &alts) + (py_eos_ok ? eos_bonus(s) : 0.f);
                fused.emplace(s, w_causal * causal_sc[s] + w_py * py_s);
              }
              scored = std::move(fused);
            }
          }
        }
      }
    }
    string rr_dbg;
    u32string rr_winner, rr_s1_winner;
    const bool rr_applied =
        maybe_rerank_stage2(m, engine_->context(), blocks, top, given, sentences, words, keys, alts, recent,
                            typo_lines.empty(), can_repick, &scored, &rr_winner, &rr_s1_winner, &rr_dbg);
    float best = -INFINITY;
    for (const auto &[s, v] : scored) best = std::max(best, v);
    double z = 0;
    for (const auto &[s, v] : scored) z += std::exp(v - best);

    // nova_sentences counts how long a block has kept its text and freezes it after two syllables.
    // It decodes a re-picked block back to the decoder's text on every key, so the count for the
    // re-picked text is kept here: `step` is 1 when a syllable was completed since the last key.
    if (keys.size() < last_syllables_) last_ages_.clear();
    int step = keys.size() != last_syllables_ ? 1 : 0;
    // A block whose text is not the decoder's: the count goes on from the last key, and the
    // word-frequency share goes, it was the decoder text's.
    auto retext = [&](Block &blk, const u32string &t) {
      string text = encode(t);
      auto age = last_ages_.find(blk.fields[1] + ":" + blk.fields[2] + ":" + text);
      string &flags = blk.fields[0];
      flags = flags.substr(0, flags.find('a')) + "a" + std::to_string(age == last_ages_.end() ? 0 : age->second + step);
      blk.fields[4] = text + "\x1f";
    };
    if (!rr_applied && !bpe_applied) {
      const u32string decoded = top;  // each place is judged against the decoder's sentence
      auto it_mine = scored.find(decoded);
      float mine = it_mine == scored.end() ? -INFINITY : it_mine->second;
      for (const auto &[k, blk] : recent) {
        float most = -INFINITY;
        for (char32_t c : kDe) {
          u32string v = decoded;
          v[k] = c;
          auto it = scored.find(v);
          if (c == decoded[k] || it == scored.end()) continue;
          if (c != U'的' && k + 1 == decoded.size()) continue;  // 地 and 得 go before a word: not yet typed, not yet judged
          if (it->second > mine + (c == U'的' ? de_margin_plain_ : de_margin_) && it->second > most) {
            most = it->second;
            top[k] = c;
            blk->de = true;
          }
        }
      }
    }
    // Share of the sentences that agree with the block's text, and the best other text (its alternative).
    // Returns that other text's share.
    auto assess = [&](Block &blk) {
      std::unordered_map<u32string, double> mass;
      std::unordered_map<u32string, std::pair<double, u32string>> shown;  // class -> (weight, text)
      for (const auto &[s, v] : scored) {
        if (s.size() != top.size()) continue;
        u32string part = s.substr(blk.a, blk.b - blk.a);
        double w = std::exp(v - best) / z;
        u32string cls = norm(part);
        mass[cls] += w;
        auto &sh = shown[cls];
        if (w > sh.first) sh = {w, part};
      }
      u32string cur = top.substr(blk.a, blk.b - blk.a), mine = norm(cur);
      blk.conf = (float)mass[mine];
      double alt_mass = 0;
      blk.alt.clear();
      for (const auto &[cls, w] : mass)
        if (cls != mine && w > alt_mass) {
          alt_mass = w;
          blk.alt = shown[cls].second;
        }
      // Classes merge 的/地/得 and 他/她/它, so the alternative may swap 地 for 的 where the user's
      // text already had the right one (用力地区 -> 用力的去). Keep the shown character there:
      // it was typed with the same code, and the one-key fix should change only what differs.
      if (blk.alt.size() == cur.size())
        for (size_t k = 0; k < cur.size(); k++)
          if (blk.alt[k] != cur[k] && norm(u32string(1, blk.alt[k])) == norm(u32string(1, cur[k])))
            blk.alt[k] = cur[k];
      return alt_mass;
    };
    const bool has_rr_map = rr_applied && rr_winner.size() == top.size();
    const bool has_bpe_map = !has_rr_map && bpe_applied && bpe_winner.size() == top.size();
    // Character-level path (no reranker winner, no bpe_v3 winner): the highest-scoring whole sentence of the same
    // length wins, block by block, instead of judging every block by its own share (repick_tau). A block's share
    // splits over the many near-equal writings of the blocks around it, so a share-based test left right answers
    // unchanged (贱人 -> 见人, 知道 -> 之道, 器具 -> 齐聚: the model's share close to 1 for the sentence).
    u32string seg_winner;
    if (!rr_applied && !bpe_applied && can_repick) {
      // Blocks the sentence may not rewrite (picked, aux-code, abbreviated, user-picked, frozen unless repick_frozen_):
      // only sentences that keep their text there compete, else those blocks would stay while the rest follows a
      // sentence that wrote them differently, and the two halves would not fit together.
      vector<std::pair<size_t, size_t>> pinned;
      for (const auto &blk : blocks)
        if (blk.chosen || blk.aux || blk.abbr || blk.user || (blk.frozen && !repick_frozen_)) pinned.emplace_back(blk.a, blk.b);
      float bv = -INFINITY;
      for (const auto &[s, v] : scored) {
        if (s.size() != top.size() || v <= bv) continue;
        bool same = true;
        for (const auto &[pa, pb] : pinned)
          if (norm(s.substr(pa, pb - pa)) != norm(top.substr(pa, pb - pa))) {
            same = false;
            break;
          }
        if (!same) continue;
        bv = v;
        seg_winner = s;
      }
      // `top` already carries the 的/地/得 decision (recent, de_margin_): the sentence maximum must not undo it.
      for (size_t k = 0; k < seg_winner.size(); k++)
        if (is_de(top[k]) && is_de(seg_winner[k])) seg_winner[k] = top[k];
    }
    const bool has_seg_map = !seg_winner.empty() && seg_winner.size() == top.size();
    const bool has_map = has_rr_map || has_bpe_map || has_seg_map;
    const u32string &map_winner = has_rr_map ? rr_winner : (has_bpe_map ? bpe_winner : seg_winner);
    for (auto &blk : blocks) {
      if (blk.chosen) continue;
      if (blk.de) retext(blk, top.substr(blk.a, blk.b - blk.a));
      double alt_mass = assess(blk);
      u32string cur = top.substr(blk.a, blk.b - blk.a);
      u32string target = has_map ? map_winner.substr(blk.a, cur.size()) : blk.alt;
      // Guard unfinished sentence tails: when the trailing multi-char block is a real lexicon word
      // (e.g. 归档 after 把, before 按钮 is typed), do not overwrite it with an out-of-lexicon scatter
      // of characters (e.g. 鬼当) while right context has not yet been typed. Once right context arrives
      // it is no longer the tail and repicks normally (e.g. 把鬼当人看).
      const bool is_tail = (&blk == &blocks.back() && typo_lines.empty());
      const bool real_to_scatter = cur.size() >= 2 && !m.lexicon.empty() &&
                                   m.lexicon.count(cur) > 0 && m.lexicon.count(target) == 0;
      // The guard exists for character-level beams, which can stitch out-of-lexicon scatters (鬼当) before the right
      // context is typed. The bpe_v3 winner comes from a word-level search with lexicon jumps, so it is trusted at the
      // tail too: on nova-eval eval1 the guard only cost Large/Ultra 1-2% (句末「资料时」 kept as 「资料室」), and the
      // 把+gvdh / gvdhrfkj / tlih cases give the same results with or without it.
      // On the character-level whole-sentence path the guard lets go when the model is nearly sure: the block's own
      // share is under tail_release_conf_ and the other writing's share is over tail_release_alt_ (归档 after 把 has
      // 0.058 against 鬼当 0.713 and stays; 贱人 -> 见人 has a share near 1 for the other writing).
      const bool tail_released = has_seg_map && blk.conf < tail_release_conf_ && alt_mass > tail_release_alt_;
      const bool tail_real_word_guard = is_tail && real_to_scatter && !has_bpe_map && !tail_released;
      // Non-tail real lexicon words (e.g. 任意) may still be overwritten by out-of-lexicon scatter
      // when right context overwhelmingly demands it (e.g. 把鬼当人看), or when full-sentence MAP has verified right context.
      const bool mid_scatter_guard = !is_tail && real_to_scatter &&
                                     !(has_map || (blk.conf < 0.05f && alt_mass > 0.70));
      // Soft protection for user-picked words (w flag): out-of-lexicon custom names / plugin terms
      // stay hard-protected, while ordinary lexicon words that collided with a common word (e.g. 首道
      // vs 收到) yield to GPT-2 when sentence context overwhelmingly favors the alternative (>17x).
      const bool user_soft_override = blk.user && !m.lexicon.empty() &&
                                      m.lexicon.count(cur) > 0 && m.lexicon.count(target) > 0 &&
                                      blk.conf < 0.05f && (has_map || alt_mass > 0.85);
      // A focused block is repicked like an unfocused one: focusing (Tab, or the automatic move to the next block after
      // choosing one) must not flip its text back to the decoder's (器 -> 其). Its paged alternatives still come from
      // nova_sentences unchanged (see the blk.focus branch below); blocks the user chose stay protected (chosen).
      // The bpe_v3 winner leaves frozen blocks alone (run_bpe_v3 pins them); the reranker winner may rewrite them, it
      // runs at idle when the Lua side has frozen every block of an unchanged input. The whole-sentence winner of the
      // character-level path leaves them alone like the per-block path, unless repick_frozen_ (its candidates agree with `top` there).
      if (has_map) {
        if (can_repick && !blk.aux && !blk.abbr && (!blk.user || user_soft_override) &&
            (!blk.frozen || repick_frozen_ || has_rr_map) &&
            !tail_real_word_guard && !mid_scatter_guard && target.size() == cur.size() && target != cur) {
          top.replace(blk.a, cur.size(), target);
          retext(blk, target);
          assess(blk);
          if (blk.alt.empty()) blk.alt = cur;
          blk.swapped = true;
          swaps_++;
        }
        continue;
      }
      if (can_repick && !blk.aux && !blk.abbr && (!blk.user || user_soft_override) &&
          (!blk.frozen || repick_frozen_) && !tail_real_word_guard && !mid_scatter_guard && blk.alt.size() == cur.size() &&
          blk.conf < repick_tau_ && alt_mass > blk.conf) {
        top.replace(blk.a, cur.size(), blk.alt);
        retext(blk, blk.alt);
        blk.alt = cur;
        blk.conf = (float)alt_mass;
        blk.swapped = true;
        swaps_++;
      }
    }
    // Display memory: blocks wholly inside what the last key showed (but its last N characters) get the shown text
    // back; the model's reading (the shadow) becomes the block's first alternative and marks it orange when its
    // share beats the shown text's by memory_mark_ratio_. It never rewrites them by itself.
    int restored_n = 0;
    if (const size_t settled = memory_bound(top)) {
      for (auto &blk : blocks) {
        if (blk.b > settled) break;
        if (blk.chosen || blk.aux || blk.abbr || blk.frozen) continue;
        const u32string cur = top.substr(blk.a, blk.b - blk.a), mem = last_top_.substr(blk.a, blk.b - blk.a);
        if (cur == mem) continue;
        top.replace(blk.a, mem.size(), mem);
        retext(blk, mem);
        blk.alt_share = assess(blk);
        if (blk.alt.empty()) blk.alt = cur;
        blk.restored = true;
        blk.swapped = true;
        restored_n++;
      }
    }
    if (can_repick || restored_n) resegment(m, blocks, top, assess);

    // Promote high-confidence standalone 2-syllable fuzzy lexicon words (e.g. zhengde -> 真的,
    // shikao -> 思考, qinkuang -> 情况) when fuzzy algebra is active and GPT-2 overwhelmingly prefers
    // the fuzzy word over Rime's exact-only top choice, while protecting exact lexicon words.
    if (!can_repick && repick_ && !alts.empty() && keys.size() == 2 && typo_lines.empty() && !m.lexicon.empty()) {
      bool eligible = true;
      for (const auto &blk : blocks) {
        if (blk.chosen || blk.aux || blk.abbr || blk.focus || blk.user || blk.frozen) {
          eligible = false;
          break;
        }
      }
      if (eligible && top.size() == 2) {
        u32string best_s;
        float best_sc = -INFINITY;
        for (const auto &[s, sc] : scored) {
          if (s.size() == 2 && sc > best_sc) {
            best_sc = sc;
            best_s = s;
          }
        }
        auto it_top = scored.find(top);
        const double best_p = best_s.empty() ? 0.0 : std::exp((double)(best_sc - best)) / z;
        const double cur_p = (it_top != scored.end()) ? std::exp((double)(it_top->second - best)) / z : 0.0;
        const bool uses_fuzzy = best_s.size() == 2 &&
                                (!allowed_has(m, keys[0], best_s[0]) || !allowed_has(m, keys[1], best_s[1]));
        const bool cur_in_lex = m.lexicon.count(top) > 0;
        const bool margin_ok = cur_in_lex
                                   ? (cur_p < 0.05 && best_p >= 0.55 && best_p > cur_p * 10.0)
                                   : (cur_p < 0.08 && best_p >= 0.40 && best_p > cur_p * 5.0);
        if (best_s.size() == 2 && best_s != top && m.lexicon.count(best_s) > 0 && uses_fuzzy && margin_ok) {
          top = best_s;
          const bool was_merged = blocks.size() == 2;
          if (was_merged) {
            blocks[0].b = 2;
            blocks[0].fields[2] = blocks[1].fields[2];
            blocks[0].fields[3] += blocks[1].fields[3];
            blocks[0].fields[0] = "0oa0";
            blocks[0].fields.resize(5);
            blocks.resize(1);
          } else if (blocks.size() == 1) {
            string &flags = blocks[0].fields[0];
            size_t age = flags.find('a');
            string head = flags.substr(0, age);
            string tail = age == string::npos ? "" : flags.substr(age);
            string clean;
            for (char c : head)
              if (c != 'c') clean += c;
            if (clean.find('o') == string::npos) clean += 'o';
            flags = clean + tail;
          }
          if (blocks.size() == 1) {
            retext(blocks[0], best_s);
            assess(blocks[0]);
            if (!was_merged || blocks[0].alt.empty()) blocks[0].alt = given;
            blocks[0].swapped = true;
            swaps_++;
          }
        }
      }
    }

    // Person and place names, see the header: the entity head tags the final first sentence, and a name that
    // two or more blocks share is made one block.
    int ent_merged = 0, ent_split = 0;
    const bool entity_on = !m.general && entity_ && m.lm.has_ent() &&
                           (!m.mixed_bpe || context_helpers::character_aligned(m.tok, top));
    double ent_flush_ms = 0;
    auto ent_t0 = std::chrono::steady_clock::now();
    if (entity_on && blocks.size() > 1) {
      vector<int> chain;
      vector<float> pr;
      bool ok = true;
      for (size_t k = 1; ok && k <= top.size(); k++) {
        int id = node(m, top.substr(0, k));
        if (id < 0) ok = false;
        else chain.push_back(id);
      }
      if (ok) m.lm.flush();
      ent_flush_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - ent_t0).count();
      ok = ok && m.lm.ent_probs(chain, &pr);
      if (ok) {
        if (const char *dump_path = debug_ ? getenv("NOVA_ENT_DUMP") : nullptr) {
          if (FILE *dump = fopen(dump_path, "a")) {
            size_t from = history_.size() > (size_t)context_chars_ ? history_.size() - context_chars_ : 0;
            fprintf(dump, "%s\t%s\t", encode(history_.substr(from)).c_str(), encode(top).c_str());
            for (size_t i = 0; i < pr.size(); i++) fprintf(dump, i ? " %.6f" : "%.6f", pr[i]);
            fprintf(dump, "\n");
            fclose(dump);
          }
        }
        merge_entities(m, blocks, top, pr, typo_lines.size(), assess, &ent_merged, &ent_split);
      }
    }
    const double ent_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - ent_t0).count();
    if (entity_on)  // a block merged on an earlier key keeps its mark while it stays the same block
      for (auto &blk : blocks)
        if (!blk.mark) {
          auto it = last_marks_.find(blk.fields[1] + ":" + blk.fields[2] + ":" + encode(top.substr(blk.a, blk.b - blk.a)));
          if (it != last_marks_.end()) blk.mark = it->second;
        }

    // One candidate column when nothing is focused (see pick_overview in nova_sentences.lua). It hangs
    // under the leftmost orange or purple block right of the last chosen one, the model's alternative
    // first; once that block is chosen it turns green and the next tree hangs the column on the next one,
    // folding away when none is left on the right. With
    // no such block it stays where nova_sentences put it (the unfinished tail, a single short block); a
    // quanpin whole-input split comes first. While the model is on nova_sentences lists alternatives for every
    // block, so whichever block is picked here has them. Blocks narrowed by an aux code keep
    // nova_sentences' list and all the labels: the user is choosing there right now.
    const size_t kColumnAlts = 4;  // COLUMN_ALTS in nova_sentences: the panel stays short
    auto *ctx = engine_->context();
    const string overview_mode = ctx ? ctx->get_property("nova_overview_mode") : "";
    const bool overview_off = overview_mode == "off";
    const bool overview_focus_only = overview_mode == "focus_only";
    auto orange = [&](const Block &b) {
      return !b.chosen && !b.aux && (b.conf < tau_ || (b.restored && b.alt_share > b.conf * memory_mark_ratio_));
    };
    auto head_has = [](const Block &b, char c) {
      const string &flags = b.fields[0];
      return flags.find(c) < flags.find('a');
    };
    // The panel draws purple over orange, so a block GPT-2 marks orange drops nova_sentences'
    // purple flag: orange is the measured signal (90% of orange blocks are wrong).
    auto purple = [&](const Block &b) {
      return !b.chosen && !b.aux && head_has(b, 'c') && !orange(b) && !b.swapped;
    };
    bool any_aux = typo_alts, any_focus = false;
    for (const auto &b : blocks) {
      any_aux = any_aux || b.aux;
      any_focus = any_focus || b.focus;
    }
    if (has_rr_map && rr_s1_winner.size() == top.size()) {
      for (auto &blk : blocks) {
        if (!blk.chosen && !blk.aux && !blk.focus && !blk.abbr && blk.b <= top.size() &&
            top.substr(blk.a, blk.b - blk.a) != rr_s1_winner.substr(blk.a, blk.b - blk.a)) {
          blk.refined = true;
        }
      }
    }

    const bool single_block = blocks.size() == 1 && typo_lines.empty();
    // The column's entries for block i: suspicious blocks get the model's alternative (if orange) and
    // then nova_sentences' list; the fallback block keeps what nova_sentences gave it.
    auto column_alts = [&](int i, bool suspicious) {
      const Block &blk = blocks[i];
      vector<string> alts;
      const string own = split(blk.fields[4], '\x1f')[0];
      const size_t max_alts = kColumnAlts;
      const bool single_block_lm_alt = single_block && (blk.swapped || m.lexicon.empty() || m.lexicon.count(blk.alt) > 0);
      const bool lm_alt_added = (orange(blk) || single_block_lm_alt) && !blk.alt.empty() && encode(blk.alt) != own;
      if (lm_alt_added) alts.push_back(encode(blk.alt) + "\x1f\x1f" + blk.fields[2]);
      if (!suspicious && !blk.abbr && !single_block && i == 0 && blocks.size() > 1 && typo_lines.empty()) {
        // 保留全拼整串重切出的实词备选（如 xinxianquan->信息安全、gongjingai->宫颈癌、danganguan->档案馆）。
        const string &end_pos = blocks.back().fields[2];
        for (size_t k = 5; k < blk.fields.size() && alts.size() < max_alts; k++) {
          auto parts = split(blk.fields[k], '\x1f');
          if (parts.size() >= 3 && parts[2] == end_pos && parts[0] != own) alts.push_back(blk.fields[k]);
        }
        return alts;
      }
      for (size_t k = 5; k < blk.fields.size() && alts.size() < max_alts; k++) {
        string alt = split(blk.fields[k], '\x1f')[0];
        if (alt != own && !(lm_alt_added && alt == encode(blk.alt))) alts.push_back(blk.fields[k]);
      }
      return alts;
    };
    int column = -1;
    vector<string> column_list;
    if (!overview_off && !overview_focus_only && !any_aux && !any_focus) {
      // A quanpin input nova_sentences could read as one whole word (xinxianquan -> 信息安全) keeps that
      // list on the first block ahead of any suspicious block: the whole word is most likely what was meant.
      if (ctx && ctx->get_option("quanpin") && blocks.size() > 1 && !blocks[0].chosen && head_has(blocks[0], 'o')) {
        bool whole = false;
        for (size_t k = 5; k < blocks[0].fields.size() && !whole; k++) {
          auto parts = split(blocks[0].fields[k], '\x1f');
          whole = parts.size() >= 3 && parts[2] == blocks.back().fields[2];
        }
        if (whole) {
          column_list = column_alts(0, false);
          column = 0;
        }
      }
      // Only right of the last chosen block: the column moves on after a choice and folds away once the
      // right side is done, instead of jumping back to a block on the left that the choice re-decoded.
      int last_chosen = -1;
      for (int i = 0; i < (int)blocks.size(); i++)
        if (blocks[i].chosen) last_chosen = i;
      for (int i = last_chosen + 1; i < (int)blocks.size() && column < 0; i++)
        if (orange(blocks[i]) || purple(blocks[i])) {
          column_list = column_alts(i, true);
          if (!column_list.empty()) column = i;
        }
      // The fallback is only where nova_sentences hung the column for its own reasons (tail, single block):
      // a purple block it picked that GPT-2 re-picked or turned orange was already judged above.
      for (int i = 0; i < (int)blocks.size() && column < 0; i++)
        if (!blocks[i].chosen && head_has(blocks[i], 'o') && !head_has(blocks[i], 'c')) {
          column_list = column_alts(i, false);
          if (!column_list.empty()) column = i;
        }
    }

    for (int i = 0; i < (int)blocks.size(); i++) {
      Block &blk = blocks[i];
      string &flags = blk.fields[0];
      size_t age = flags.find('a');
      string head = flags.substr(0, age), tail = age == string::npos ? "" : flags.substr(age);
      const bool had_overview = head.find('o') != string::npos;
      string kept;
      for (char c : head)
        if (c != 'o' && c != 'u' && c != 'r' && !(c == 'c' && (orange(blk) || blk.swapped))) kept += c;
      if (blk.aux) {
        flags = kept + (had_overview ? "o" : "") + tail;
        continue;
      }
      if (blk.focus) {  // the focused block's paged list stays as nova_sentences made it
        if (orange(blk)) kept += 'u';
        flags = kept + tail;
        // ...except that an orange block's first page starts with the model's alternative, the first
        // entry its column showed before the block was focused (= on the column focuses it). Not while
        // ↓/↑ cycles (h): that list and its highlight come from nova_sentences.
        const bool first_page = tail.find('p') == string::npos || tail.find("p1/") != string::npos;
        const string own = split(blk.fields[4], '\x1f')[0];
        if (orange(blk) && first_page && tail.find('h') == string::npos && !blk.alt.empty() &&
            encode(blk.alt) != own) {
          const string alt = encode(blk.alt);
          bool listed = false;
          for (size_t k = 5; k < blk.fields.size() && !listed; k++) listed = split(blk.fields[k], '\x1f')[0] == alt;
          if (!listed)
            blk.fields.insert(blk.fields.begin() + 5, alt + "\x1f\x1f" + blk.fields[2] + "\x1f" + blk.fields[1]);
        }
        continue;
      }
      if (i == column) kept += 'o';
      if (orange(blk)) kept += 'u';
      if (blk.refined) kept += 'r';
      if (blk.mark) kept += blk.mark;
      flags = kept + tail;
      blk.fields.resize(5);
      if (i == column) blk.fields.insert(blk.fields.end(), column_list.begin(), column_list.end());
    }

    std::ostringstream os, dbg;
    for (size_t i = 0; i < blocks.size(); i++) {
      if (i) os << '\n';
      for (size_t k = 0; k < blocks[i].fields.size(); k++) os << (k ? "\t" : "") << blocks[i].fields[k];
      // per block: text=share% ('!' orange, '*' chosen by the user, '^' re-picked, '~' 的/地/得 changed), then /alternative
      dbg << ' ' << encode(top.substr(blocks[i].a, blocks[i].b - blocks[i].a)) << (blocks[i].chosen ? "*" : orange(blocks[i]) ? "!" : "")
          << (blocks[i].swapped ? "^" : "") << (blocks[i].de ? "~" : "") << (blocks[i].mark ? string(1, blocks[i].mark) : "") << '=' << (int)(100 * blocks[i].conf);
      if (!blocks[i].alt.empty()) dbg << '/' << encode(blocks[i].alt);
    }
    dbg << " flags=";  // what the panel gets, block by block
    for (size_t i = 0; i < blocks.size(); i++) dbg << (i ? "," : "") << blocks[i].fields[0];
    dbg << " mem=" << restored_n << " swaps=" << swaps_ << " recut=" << resegments_ << " tau=" << (int)(1000 * tau_) << "e-3 from=" << beam_from_ << "/" << keys.size() << " nodes=" << m.lm.size() << " sentences=" << scored.size() << rr_dbg;
    if (entity_on) dbg << " ents=" << ent_merged << "/" << ent_split << " ent_ms=" << ent_flush_ms << "+" << ent_ms - ent_flush_ms;
    for (auto &line : typo_lines) {
      rerank_typo(m, line);
      os << '\n' << line;
    }
    *out = os.str();
    *info = dbg.str();
    last_ages_.clear();
    for (const auto &blk : blocks) {
      const string &flags = blk.fields[0];
      size_t at = flags.find('a');
      last_ages_[blk.fields[1] + ":" + blk.fields[2] + ":" + split(blk.fields[4], '\x1f')[0]] = at == string::npos ? 0 : atoi(flags.c_str() + at + 1);
    }
    last_syllables_ = keys.size();
    last_marks_.clear();
    for (const auto &blk : blocks)
      if (blk.mark) last_marks_[blk.fields[1] + ":" + blk.fields[2] + ":" + encode(top.substr(blk.a, blk.b - blk.a))] = blk.mark;
    shown_top_ = top;
    prev_top_ = top;
    last_keys_ = keys;
    mem_input_ = rctx ? rctx->input() : string();
    last_bounds_.clear();
    for (const auto &blk : blocks) last_bounds_.push_back(blk.a);
    last_bounds_.push_back(top.size());
    retexted_ = top != given;
    for (const auto &blk : blocks)
      if (orange(blk)) shown_orange_.emplace_back(blk.a, blk.b);
    shown_picked_ = chosen_spans;
    if (typo_lines.empty()) {
      last_out_tree_ = *out;
      last_out_keys_ = keys;
      last_out_top_ = top;
      last_out_orange_ = shown_orange_;
      last_out_blocks_ = blocks.size();
      last_out_alts_ = alts_prop;
      last_out_overview_ = overview_prop;
      last_out_history_ = history_;
    } else {
      last_out_tree_.clear();
    }
    return true;
  }

  bool enabled_ = false, debug_ = false;
  string model_file_ = "nova_lm/gpt2.gguf", charmap_file_ = "nova_lm/charmap.tsv", rare_file_ = "nova_rare.txt";
  string lexicon_file_ = "nova_lexicon.txt";  // same file nova_sentences.lua reads
  string word_readings_file_ = "nova_word_readings.txt";
  string base_model_file_, active_model_file_;
  string reranker_file_, base_reranker_file_, active_reranker_file_;
  double tau_ = 0.075, base_tau_ = 0.075;
  double reranker_w_ = 1.0, base_reranker_w_ = 1.0;
  int reranker_topk_ = 36, reranker_idle_ms_ = 120, reranker_context_chars_ = 180, reranker_min_syllables_ = 3;
  bool reranker_gpu_ = true, reranker_sync_ = false, rr_announced_ = false;
  bool primary_gpu_ = true;  // nova_lm/primary_gpu: run general-BPE main models (Large / Ultra tiers) on the GPU
  std::shared_ptr<RerankState> rr_state_;
  std::thread rr_thread_;
  int sentences_ = 5, beam_ = 32, threads_ = 4, context_chars_ = 30, context_timeout_ = 300;
  bool drop_orange_ = true;  // nova_lm/drop_orange_context
  bool repick_ = false, repick_frozen_ = false;
  double repick_tau_ = 0.2, base_repick_tau_ = 0.2;
  // Sentence tail of the character-level path: a real lexicon word at the end is kept against an out-of-lexicon
  // rewriting unless its share is below tail_release_conf_ and the rewriting's share is above tail_release_alt_.
  double tail_release_conf_ = 0.02, tail_release_alt_ = 0.85;
  const Model *last_model_ptr_ = nullptr;
  int repick_min_syllables_ = 3;
  // Display memory (nova_lm/display_memory, N > 0): while the user types on at the end, the characters the last key
  // showed stay as they were except its last N; the model's other reading of them only marks the block orange (see
  // memory_bound in Apply). 0: off, every key may rewrite the whole sentence.
  int memory_syllables_ = 0, base_memory_syllables_ = 0;
  double memory_mark_ratio_ = 1.0;  // nova_lm/display_memory_mark: how much more share the other reading needs to mark
  vector<string> last_keys_;        // syllable code of each character of the last key's first sentence
  string mem_input_;                // the input the last key showed it for
  vector<size_t> last_bounds_;      // where the last key's blocks start, and its length
  bool entity_ = false;  // nova_lm/entity: merge person and place names, needs a model with the entity head
  double entity_thr_ = 0.8;  // nova_lm/entity_threshold: least probability of any character's tag inside a name
  std::unordered_map<string, char> last_marks_;  // `from:to:text` of the blocks marked '&' or '%' on the last key
  double reading_w_ = 0;  // weight of ln P(code | character), see score()
  bool announced_ = false;  // nova_lm_ready is set, see announce()
  int swaps_ = 0;  // blocks re-picked on the last key
  int resegments_ = 0;  // runs of blocks cut again on the last key, see resegment()
  // Blocks of the last key (`from:to:text`) and how many syllables each has kept its text.
  std::unordered_map<string, int> last_ages_;
  size_t last_syllables_ = 0;
  // 末尾单键简拼那一步之前给下一键用的记忆，和那一步的输入（见 Apply 里 nova_qp_tail 一段）。
  struct KeyMemory {
    std::unordered_map<string, int> ages;
    size_t syllables = 0;
    std::unordered_map<string, char> marks;
    u32string top;
    vector<string> keys;
    string input;
    vector<size_t> bounds;
  };
  KeyMemory tail_saved_;
  string tail_input_;
  bool tail_guess_now_ = false;  // this key is a 双拼简拼混输 tail-guess key (input == tail_input_)
  rime::connection commit_;
  u32string history_;
  // 标点暂存的前文（属性 nova_pending_prefix，原样和规整后各一份）；上屏时随整段一起进 history_。
  string pending_prefix_;
  u32string pending_u32_;
  u32string context_text() const { return pending_u32_.empty() ? history_ : history_ + pending_u32_; }
  std::chrono::steady_clock::time_point last_commit_time_{};
  // The first sentence of the last key and its orange blocks (offsets into it), for the commit.
  u32string shown_top_;
  vector<std::pair<size_t, size_t>> shown_orange_;
  // The input and first sentence of the last key, and that sentence when this key kept the input.
  string prev_input_;
  u32string prev_top_, carry_;
  u32string last_top_;  // the first sentence of the last key, whatever its input was
  float de_margin_ = 0.f, de_margin_plain_ = 2.f;  // nats toward 地/得 and toward 的, see the header; NOVA_DE_MARGIN with debug
  bool retexted_ = false;  // this key's first sentence is not the tree's text
  static constexpr size_t kDeWindow = 3;  // a `de` syllable is open while it is one of the last three
  vector<int> context_;
  int tail_ = -1, beam_from_ = 0;
  bool copy_bias_ = true, personal_memory_ = true, personal_mem_dirty_ = false;
  double copy_bias_scale_ = 1.0;
  int personal_mem_commits_ = 0;
  string app_id_, lora_bank_file_, lora_loaded_from_;
  u32string doc_bias_src_;
  std::unordered_map<u32string, float> doc_bias_;
  struct PersonalEntry {
    float count = 0.f;
    int64_t day = 0;
  };
  std::unordered_map<u32string, PersonalEntry> personal_mem_;
  // Out-of-lexicon runs the user chose (value: when, for pruning); only these get copy bias, see note_chosen.
  std::unordered_map<u32string, uint64_t> chosen_oov_;
  uint64_t chosen_seq_ = 0;
  // Words the user deleted or replaced (nova_lm_forget): no copy bias while the context still has them.
  std::unordered_set<u32string> forgotten_;
  // Blocks of the last key's first sentence that the user chose (marked 1, x or w), offsets as in shown_orange_.
  vector<std::pair<size_t, size_t>> shown_picked_;
  // What the last commit changed, until the next key (see take_undo): the words it touched in personal memory,
  // chosen_oov_ and forgotten_ as they were before (had it, old value), and the context before and after it.
  struct CommitUndo {
    bool valid = false;
    std::unordered_map<u32string, std::pair<bool, PersonalEntry>> memory;
    std::unordered_map<u32string, std::pair<bool, uint64_t>> chosen;
    std::unordered_map<u32string, bool> forgotten;
    u32string history_before, history_after;
    bool clipped_before = false;
    std::chrono::steady_clock::time_point time_before{};
  };
  CommitUndo undo_;
  std::unordered_map<char32_t, vector<std::pair<u32string, float>>> mem_by_last_;
  std::unordered_map<u32string, int> prefixes_;
  context_helpers::TokenPrefixes token_prefixes_;
  std::unordered_map<u32string, float> hybrid_cache_;
  std::unordered_map<u32string, vector<int>> general_tokens_;
  vector<vector<BpeHyp>> bpe_saved_dp_;
  vector<string> bpe_step_sigs_;
  int bpe_last_beam_ = 0;
  static bool ends_with_sentence_break(const u32string &raw) {
    size_t i = raw.size();
    bool saw_newline = false;
    while (i > 0) {
      char32_t c = raw[i - 1];
      if (c == U'\n' || c == U'\r') {
        saw_newline = true;
        --i;
        continue;
      }
      if (c == U' ' || c == U'\t' || c == U'\u3000' || c == U'\ufffc' || c == U'\u200b' || c == U'\ufeff') {
        --i;
        continue;
      }
      break;
    }
    if (saw_newline) return true;
    if (i == 0) return false;
    char32_t last = raw[i - 1];
    return last == U'。' || last == U'！' || last == U'？' || last == U'；' ||
           last == U'.' || last == U'!' || last == U'?' || last == U';';
  }

  bool history_clipped_word_ = false;
  bool surrounding_new_sentence_ = false;
  vector<vector<Beam>> beams_;
  vector<string> beam_keys_;
  int last_beam_width_ = 0;
  string last_out_tree_, last_out_alts_, last_out_overview_;
  vector<string> last_out_keys_;
  u32string last_out_top_, last_out_history_;
  vector<std::pair<size_t, size_t>> last_out_orange_;
  size_t last_out_blocks_ = 0;
};

}  // namespace nova_lm

static void rime_nova_lm_initialize() {
  rime::Registry::instance().Register("nova_lm_filter", new rime::Component<nova_lm::NovaLmFilter>);
}

static void rime_nova_lm_finalize() {
  {
    std::lock_guard<std::mutex> lock(nova_lm::g_rr_mutex);
    nova_lm::g_reranker.reset();
    nova_lm::g_rr_loaded_from.clear();
  }
  {
    std::lock_guard<std::mutex> lock(nova_lm::g_mutex);
    nova_lm::g_model.reset();
    nova_lm::g_loaded_from.clear();
  }
}

RIME_REGISTER_MODULE(nova_lm)
