#!/bin/bash
# 冻结块在通用 BPE 主模型（Nova-1 Large / Ultra）整句搜索里不被改写的回放：
# nova_sentences 标成冻结（树里的 s 标记）的块是用户刚选的词前面的字、学过的边界旁的块等，必须原样保留。
# 打到一半选一个词（Tab 聚焦第 N 块、按 1），再逐键打完剩下的音节，每个键之后选词时标 s 的块和用户选过的块
# 里的每个字都不能变。bpe_v3 的整句结果不钉住冻结块、rewrite() 又照整句结果改写时，这些字会被改掉
# （812 沿山 -> 燕山，504 东 -> 动，70 迅 -> 寻 等）。
# 用法：bash scripts/test-bpe-frozen.sh <model.gguf> [...]（模型文件不入库，没给就跳过）
# 用的是 build-release 里编好的 librime 和共享数据，用户目录是临时目录，退出时清理，不碰 ~/Library 下任何东西。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -gt 0 ] || { echo "跳过：没给模型文件"; exit 0; }
APP="$ROOT/build-release/Build/Products/Release/Squirrel.app"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
[ -d "$SS/build" ] && [ -f "$FW/librime.1.dylib" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
TMP=$(mktemp -d -t nova-bpe-frozen)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/frozen.cc" << 'EOF'
// Frozen-block gate driver: type m syllables, pick an alternative in block B, type the rest key by key,
// and check protected characters (blocks flagged s or user-chosen right after the pick) never change.
// Usage: frozen <shared> <user> <rows.tsv> <nrows> <pickblk> [rowfilter-id ...]   env FROZEN_VERBOSE=1
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <algorithm>
#include <map>
#include <string>
#include <thread>
#include <vector>
#include "librime/src/rime_api.h"
static RimeApi *api; static RimeSessionId s;
struct Blk { std::string flags; int from, to; std::string text; std::vector<std::string> alts; };
static std::vector<std::string> splitc(const std::string &x, char c) { std::vector<std::string> o; std::string cur; for (char ch : x) { if (ch == c) { o.push_back(cur); cur.clear(); } else cur += ch; } o.push_back(cur); return o; }
static std::string prop(const char *n) { static char buf[1 << 16]; buf[0] = 0; api->get_property(s, n, buf, sizeof buf); return buf; }
static std::vector<Blk> tree() {
  std::vector<Blk> v; std::string t = prop("nova_tree");
  for (auto &l : splitc(t, '\n')) { if (l.empty()) continue; auto f = splitc(l, '\t'); if (f.size() < 5) continue;
    Blk b; b.flags = f[0]; b.from = atoi(f[1].c_str()); b.to = atoi(f[2].c_str()); b.text = splitc(f[4], '\x1f')[0];
    for (size_t k = 5; k < f.size(); k++) b.alts.push_back(splitc(f[k], '\x1f')[0]); v.push_back(b); }
  return v;
}
static std::vector<std::string> utf8chars(const std::string &x) { std::vector<std::string> o; for (size_t i = 0; i < x.size();) { unsigned char b = x[i]; size_t n = b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4; o.push_back(x.substr(i, n)); i += n; } return o; }
static std::string tstr(const std::vector<Blk> &t) { std::string r; for (auto &b : t) { r += "[" + b.flags + " " + std::to_string(b.from) + "-" + std::to_string(b.to) + " " + b.text; for (auto &a : b.alts) { r += "|" + a; if (&a - &b.alts[0] >= 3) break; } r += "]"; } return r; }
static void key(int c, int m = 0) { api->process_key(s, c, m); RimeCommit cm = {0}; RIME_STRUCT_INIT(RimeCommit, cm); if (api->get_commit(s, &cm)) api->free_commit(&cm); }
// char at each 2-byte syllable position
static std::map<int, std::string> chars_of(const std::vector<Blk> &t) {
  std::map<int, std::string> m;
  for (auto &b : t) { auto cs = utf8chars(b.text); if ((int)cs.size() * 2 != b.to - b.from) continue; for (size_t k = 0; k < cs.size(); k++) m[b.from + 2 * k] = cs[k]; }
  return m;
}
int main(int argc, char **argv) {
  // frozen <shared> <user> <rows.tsv> <label> <id:pickblk>...  (argv[4] is the label)
  if (argc < 6) return 2;
  api = rime_get_api(); RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = argv[1]; tr.user_data_dir = argv[2]; tr.app_name = "rime.frozen"; tr.log_dir = ""; tr.min_log_level = 2;
  api->setup(&tr); api->initialize(&tr); if (api->start_maintenance(true)) api->join_maintenance_thread();
  s = api->create_session(); if (!api->select_schema(s, "nova")) return 1;
  api->set_option(s, "zrm", True); api->set_property(s, "nova_layout", "zrm");
  char r[16] = {0};
  for (int i = 0; i < 600; i++) { api->clear_composition(s); key('n'); key('i'); api->get_property(s, "nova_lm_ready", r, sizeof r); if (!strcmp(r, "1")) break; std::this_thread::sleep_for(std::chrono::milliseconds(50)); }
  if (strcmp(r, "1")) { fprintf(stderr, "lm not ready\n"); return 1; }
  api->clear_composition(s);
  std::string label = argv[4];
  int fails = 0;
  for (int ci = 5; ci < argc; ci++) {
    std::string spec = argv[ci]; size_t colon = spec.find(':'); std::string id = spec.substr(0, colon); int pickblk = atoi(spec.c_str() + colon + 1);
    FILE *in = fopen(argv[3], "r"); static char line[1 << 16]; fgets(line, sizeof line, in);
    std::vector<std::string> f; bool found = false;
    while (fgets(line, sizeof line, in)) { line[strcspn(line, "\r\n")] = 0; f = splitc(line, '\t'); if (f.size() >= 7 && f[0] == id) { found = true; break; } }
    fclose(in);
    if (!found) { printf("FAIL [%s/%s]: row not found\n", label.c_str(), spec.c_str()); fails++; continue; }
    std::string zrm = f[4], ctx = f[6];
    api->clear_composition(s); api->set_property(s, "nova_lm_reset", "1");
    { auto cs = utf8chars(ctx); std::string c; size_t st = cs.size() > 200 ? cs.size() - 200 : 0; for (size_t i = st; i < cs.size(); i++) c += cs[i];
      api->set_property(s, "nova_lm_surrounding", c.empty() ? "-" : c.c_str()); }
    int nsyl = zrm.size() / 2, m = std::max(4, nsyl / 2);
    for (int k = 0; k < 2 * m; k++) key((unsigned char)zrm[k]);
    auto t0 = tree();
    int bi = pickblk >= 0 ? pickblk : (int)t0.size() + pickblk;
    if (bi < 1 || bi >= (int)t0.size()) { printf("FAIL [%s/%s]: no block %d to pick: %s\n", label.c_str(), spec.c_str(), bi, tstr(t0).c_str()); fails++; continue; }
    key(0xff50); for (int k = 0; k <= bi; k++) key(0xff09);
    bool has = false; for (auto &b : tree()) if (b.flags.find('f') != std::string::npos && !b.alts.empty()) has = true;
    if (!has) { printf("FAIL [%s/%s]: focused block has no alternatives\n", label.c_str(), spec.c_str()); fails++; continue; }
    key('1');
    auto tp = tree();
    std::vector<Blk> prot;
    for (auto &b : tp) { std::string head = b.flags.substr(0, b.flags.find('a')); if (head.find('s') != std::string::npos || head[0] == '1') prot.push_back(b); }
    auto base = chars_of(prot);
    key(0xff57);
    int viol = 0; std::string first;
    for (int k = 2 * m; k < (int)zrm.size(); k++) {
      key((unsigned char)zrm[k]);
      auto now = chars_of(tree());
      for (auto &kv : base) { auto it = now.find(kv.first);
        if (it != now.end() && it->second != kv.second) { if (!viol) first = "key " + std::to_string(k) + " pos " + std::to_string(kv.first) + " " + kv.second + " -> " + it->second; viol++; } }
    }
    if (viol) { printf("FAIL [%s/%s]: frozen text changed %d times, first %s\n", label.c_str(), spec.c_str(), viol, first.c_str()); fails++; }
    else printf("PASS [%s/%s]: %zu protected chars unchanged over %d keys\n", label.c_str(), spec.c_str(), base.size(), (int)zrm.size() - 2 * m);
    api->clear_composition(s);
  }
  api->destroy_session(s); api->finalize(); return fails ? 1 : 0;
}
EOF
clang++ -std=c++17 -O2 "$TMP/frozen.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$TMP/frozen"
# 情景 id:选第几块（负数从最后一块数），id 是 scripts/bench/keylat-rows.tsv 的行。
CASES="812:3 503:3 66:3 504:-1 70:-1 130:-1 189:-1"
fail=0
for m in "$@"; do
  m="$(cd "$(dirname "$m")" && pwd)/$(basename "$m")"  # 写进 nova.custom.yaml 的要是绝对路径
  label=$(basename "$(dirname "$m")")
  # display_memory 默认开和关（0）各跑一遍：冻结块不该靠显示记忆才保得住。
  for mem in default 0; do
    user="$TMP/user-$mem"; mkdir -p "$user"
    { echo "patch:"; echo "  nova_lm/model: \"$m\""; [ "$mem" = 0 ] && echo "  nova_lm/display_memory: 0"; true; } > "$user/nova.custom.yaml"
    # shellcheck disable=SC2086
    "$TMP/frozen" "$SS" "$user" "$ROOT/scripts/bench/keylat-rows.tsv" "$label/memory-$mem" $CASES 2>/dev/null || fail=1
  done
done
exit $fail
