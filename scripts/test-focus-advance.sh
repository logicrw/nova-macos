#!/bin/bash
# 聚焦选词后焦点挪到下一块（nova_tree_keys 的 choose + nova_sentences 的 nova_focus_next）实机回放：
#   1. Tab 聚焦第一块，数字键选一个整块备选：焦点落在右边下一块的块尾（按重新解码后的新树），整块选中；
#   2. 再 Tab 到最后一块选词：退出焦点（光标回到末尾）；
#   3. 聚焦不改块的文字：Tab 聚焦前后各块的字一样；切词（qxciqi）选「切」「词」后焦点跳到最后一块，仍是模型选的「器」
#      （以前聚焦的块模型不管，退回解码器的「其」）。
# 不碰 ~/Library/NovaSquirrel，独立临时目录，退出即清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NOVA_APP:-$ROOT/build-release/Build/Products/Release/Squirrel.app}"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-focusadv); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/user" "$T/log" "$T/shared"
for item in "$SS"/*; do
  base="$(basename "$item")"
  if [ "$base" = lua ]; then ln -s "$ROOT/nova-schema/lua" "$T/shared/lua"; else ln -s "$item" "$T/shared/$base"; fi
done
cat > "$T/t.cc" <<'EOF'
#include <chrono>
#include <cstdio>
#include <cstring>
#include <sstream>
#include <string>
#include <thread>
#include <vector>
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static int failures = 0;
static void key(int k) { api->process_key(sid, k, 0); RIME_STRUCT(RimeCommit, cm); if (api->get_commit(sid, &cm)) api->free_commit(&cm); }
static std::string prop(const char* n) { static char b[16384]; b[0] = 0; api->get_property(sid, n, b, sizeof b); return b; }
struct Alt { std::string text; int to; int from; };
struct Block { std::string flags; int from, to; std::string text; std::vector<Alt> alts; };
static std::vector<Block> tree() {
  std::vector<Block> out; std::stringstream ss(prop("nova_tree")); std::string line;
  while (std::getline(ss, line)) {
    std::vector<std::string> f; size_t p = 0, q;
    while ((q = line.find('\t', p)) != std::string::npos) { f.push_back(line.substr(p, q - p)); p = q + 1; }
    f.push_back(line.substr(p));
    if (f.size() < 5) continue;
    Block b{f[0], std::stoi(f[1]), std::stoi(f[2]), f[4].substr(0, f[4].find('\x1f')), {}};
    for (size_t i = 5; i < f.size(); ++i) {  // 备选：文字 \x1f 份额 \x1f 止 [\x1f 起]
      std::vector<std::string> a; size_t p2 = 0, q2;
      while ((q2 = f[i].find('\x1f', p2)) != std::string::npos) { a.push_back(f[i].substr(p2, q2 - p2)); p2 = q2 + 1; }
      a.push_back(f[i].substr(p2));
      if (a.size() >= 3 && !a[2].empty()) b.alts.push_back({a[0], std::stoi(a[2]), a.size() >= 4 && !a[3].empty() ? std::stoi(a[3]) : b.from});
    }
    out.push_back(b);
  }
  return out;
}
static void expect(const char* name, bool ok, const std::string& info) {
  std::printf("%s [%s]: %s\n", ok ? "PASS" : "FAIL", name, info.c_str()); if (!ok) ++failures;
}
static std::string dump(const std::vector<Block>& t) {
  std::string s; for (auto& b : t) s += b.flags + "(" + std::to_string(b.from) + "-" + std::to_string(b.to) + ")" + b.text + " "; return s;
}
int main(int argc, char** argv) {
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = argv[1]; tr.user_data_dir = argv[2]; tr.log_dir = argv[3];
  tr.distribution_code_name = "Squirrel"; tr.distribution_name = "Nova"; tr.distribution_version = "1.0.6";
  tr.app_name = "rime.focusadv";
  api->setup(&tr); api->initialize(&tr); api->join_maintenance_thread();
  sid = api->create_session(); api->select_schema(sid, "nova");
  for (int i = 0; i < 60 && prop("nova_lm_ready") != "1"; ++i) { key('a'); std::this_thread::sleep_for(std::chrono::milliseconds(50)); key(0xff08); }
  api->clear_composition(sid);
  api->set_option(sid, "zrm", True); api->set_option(sid, "quanpin", False);
  api->set_property(sid, "nova_layout", "zrm"); api->set_property(sid, "nova_lm_reset", "1");

  // 找一句第一块有整块备选的（如「水平」->「水瓶」），归档这类块只有单字备选
  std::vector<Block> t0; int pick = 0;
  for (const char* in : {"uvpyhfhkuvpy", "uvpyhfhk", "jxjrhfhkdeuixn", "vsgorfdehvjxbu", "gvdhannqfhzl"}) {
    api->clear_composition(sid); api->set_property(sid, "nova_lm_reset", "1");
    for (const char* s = in; *s; ++s) key((unsigned char)*s);
    t0 = tree();
    key(0xff09);  // Tab：聚焦第一块
    pick = 0;
    for (auto& b : tree()) if (b.flags.find('f') != std::string::npos) {
      for (size_t i = 0; i < b.alts.size() && i < 9; ++i) if (b.alts[i].to == b.to && b.alts[i].from == b.from) { pick = (int)i + 1; break; }
      std::string al; for (auto& a : b.alts) al += a.text + "@" + std::to_string(a.from) + "-" + std::to_string(a.to) + " ";
      std::printf("INFO %s tree: %s| focused %s alts: %s pick=%d\n", in, dump(t0).c_str(), b.text.c_str(), al.c_str(), pick);
    }
    if (pick) break;
  }
  expect("tab_focus_first", t0.size() >= 2 && prop("nova_cursor") == std::to_string(t0[0].to), "cursor=" + prop("nova_cursor"));
  expect("has_whole_block_alt", pick >= 1 && pick <= 9, std::to_string(pick));
  key('0' + pick);
  auto t1 = tree();
  std::printf("INFO after pick: %s cursor=%s\n", dump(t1).c_str(), prop("nova_cursor").c_str());
  const std::string cur = prop("nova_cursor");
  bool at_second_end = t1.size() >= 2 && cur == std::to_string(t1[1].to) && t1[1].from == t1[0].to;
  expect("pick_moves_focus_to_next_block_end", at_second_end, "cursor=" + cur);
  expect("focus_next_consumed", prop("nova_focus_next").empty(), prop("nova_focus_next"));
  // 一直 Tab 到最后一块再选：退出焦点
  for (int i = 0; i < 8 && t1.size() && prop("nova_cursor") != std::to_string(t1.back().to); ++i) key(0xff09);
  int last_pick = 0;
  for (auto& b : tree()) if (b.flags.find('f') != std::string::npos)
    for (size_t i = 0; i < b.alts.size() && i < 9; ++i) if (b.alts[i].to == b.to && b.alts[i].from == b.from) { last_pick = (int)i + 1; break; }
  for (auto& b : tree()) if (b.flags.find('f') != std::string::npos) {
    std::string al; for (auto& x : b.alts) al += x.text + "@" + std::to_string(x.from) + "-" + std::to_string(x.to) + " ";
    std::printf("INFO last focused %s(%d-%d) alts: %s\n", b.text.c_str(), b.from, b.to, al.c_str());
  }
  expect("last_block_has_whole_alt", last_pick >= 1, std::to_string(last_pick));
  key('0' + last_pick);
  expect("pick_last_block_exits_focus", prop("nova_cursor").empty(), "cursor='" + prop("nova_cursor") + "'");

  // 3. 聚焦不改字。
  auto texts = [](const std::vector<Block>& t) { std::string s; for (auto& b : t) s += b.text + "|"; return s; };
  for (const char* in : {"qxciqi", "uvpyhfhkuvpy", "gvdhannqfhzl", "wodexyyu"}) {
    api->clear_composition(sid); api->set_property(sid, "nova_lm_reset", "1");
    for (const char* s = in; *s; ++s) key((unsigned char)*s);
    auto before = tree();
    key(0xff09);
    auto after = tree();
    expect((std::string("tab_keeps_text_") + in).c_str(), texts(before) == texts(after), texts(before) + " -> " + texts(after));
  }
  api->clear_composition(sid); api->set_property(sid, "nova_lm_reset", "1");
  for (const char* s = "qxciqi"; *s; ++s) key((unsigned char)*s);
  key(0xff50); key(0xff09); key('1'); key('['); key('3');
  auto t3 = tree();
  std::string focused_text;
  for (auto& b : t3) if (b.flags.find('f') != std::string::npos) focused_text = b.text;
  expect("advance_keeps_model_text", focused_text == "器", dump(t3));

  // 4. 多字块在块尾整块聚焦（whole=true）时：翻页单字列首音节而非尾音节，翻页选中首字后焦点推进到下一块。
  api->clear_composition(sid); api->set_property(sid, "nova_lm_reset", "1");
  for (const char* s = "xmhw"; *s; ++s) key((unsigned char)*s);
  key(0xff09);  // Tab：整块聚焦 [0,4)
  {
    auto tw = tree();
    expect("whole_block_focused_span",
           tw.size() == 1 && tw[0].from == 0 && tw[0].to == 4 && tw[0].flags.find('f') != std::string::npos
           && prop("nova_cursor") == "4",
           dump(tw) + " cursor=" + prop("nova_cursor"));
    std::string fa = prop("nova_focus_alts"), ln;
    std::stringstream ss(fa);
    int tail_chars = 0, head_chars = 0, dups = 0;
    bool has_current_first = false;
    std::vector<std::string> seen;
    while (std::getline(ss, ln)) {
      if (ln.empty()) continue;
      for (auto& p : seen) if (p == ln) ++dups;
      seen.push_back(ln);
      int f = 0, t = 0; char txt[64] = {0};
      if (std::sscanf(ln.c_str(), "%d:%d:%63s", &f, &t, txt) == 3) {
        if (f > 0) ++tail_chars;
        else if (t == 2) { ++head_chars; if (std::string(txt) == "鲜") has_current_first = true; }
      }
    }
    expect("whole_block_no_tail_chars", tail_chars == 0, "tail_chars=" + std::to_string(tail_chars));
    expect("whole_block_has_head_chars", head_chars >= 10, "head_chars=" + std::to_string(head_chars));
    expect("whole_block_has_current_first", has_current_first, has_current_first ? "has 鲜" : "missing 鲜");
    expect("whole_block_no_dup_alts", dups == 0, "dups=" + std::to_string(dups));
    // 翻到第 2 页并实际选中一个首音节单字（0-2）：应拆成 2 块，焦点推进到 [2,4) 块尾且消费 nova_focus_next。
    key(0xff56);  // Page_Down
    auto tp2 = tree();
    int xm_pick = 0;
    if (!tp2.empty()) {
      expect("whole_block_page2_marker", tp2[0].flags.find("p2/") != std::string::npos, tp2[0].flags);
      for (size_t i = 0; i < tp2[0].alts.size(); ++i)
        if (tp2[0].alts[i].from == 0 && tp2[0].alts[i].to == 2) { xm_pick = (int)i + 1; break; }
    }
    expect("whole_block_page2_has_head_pick", xm_pick >= 1, dump(tp2));
    if (xm_pick >= 1) {
      key('0' + xm_pick);
      auto ta = tree();
      expect("whole_block_pick_head_advances_to_tail",
             ta.size() == 2 && ta[1].from == 2 && ta[1].to == 4 && ta[1].flags.find('f') != std::string::npos
             && prop("nova_cursor") == "4" && prop("nova_focus_next").empty(),
             dump(ta) + " cursor=" + prop("nova_cursor") + " next=" + prop("nova_focus_next"));
    }
  }
  // 5. 3 字整块（wuhjui = 武汉市，[0,6)）在块尾整块聚焦时选首字：重解为 3 块，焦点推进到中间块 [2,4) 而非留在 6。
  api->clear_composition(sid); api->set_property(sid, "nova_lm_reset", "1");
  for (const char* s = "wuhjui"; *s; ++s) key((unsigned char)*s);
  key(0xff09);
  {
    auto t3b = tree();
    expect("tri_block_focused_whole_span",
           t3b.size() == 1 && t3b[0].from == 0 && t3b[0].to == 6 && t3b[0].flags.find('f') != std::string::npos
           && prop("nova_cursor") == "6",
           dump(t3b) + " cursor=" + prop("nova_cursor"));
    int p3 = 0;
    if (!t3b.empty()) {
      for (size_t i = 0; i < t3b[0].alts.size(); ++i)
        if (t3b[0].alts[i].from == 0 && t3b[0].alts[i].to == 2) { p3 = (int)i + 1; break; }
    }
    expect("tri_block_has_head_pick", p3 >= 1, dump(t3b));
    if (p3 >= 1) {
      key('0' + p3);
      auto t3a = tree();
      expect("tri_block_pick_head_advances_to_middle",
             t3a.size() == 3 && t3a[1].from == 2 && t3a[1].to == 4 && t3a[1].flags.find('f') != std::string::npos
             && prop("nova_cursor") == "4" && prop("nova_focus_next").empty(),
             dump(t3a) + " cursor=" + prop("nova_cursor"));
    }
  }
  api->destroy_session(sid); api->finalize();
  if (failures) { std::printf("FAILED %d\n", failures); return 1; }
  std::printf("ALL focus-advance checks PASSED\n");
  return 0;
}
EOF
clang++ -std=c++17 -O2 "$T/t.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/t"
(cd "$APP/Contents/MacOS" && "$T/t" "$T/shared" "$T/user" "$T/log")
