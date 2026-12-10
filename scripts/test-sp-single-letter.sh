#!/bin/bash
# 双拼单字母候选（keymap 插件 sp_single_letter: true + lua/nova_sentences.lua）实机回放：
#   1. 插件不开：双拼只打一个字母时面板不显示（nova_tree 是空行），首选是原样字母，空格上屏字母；
#   2. 插件开：同样的输入给普通候选列表，首选是中文（a 啊、n 你），空格上屏这个字；自然码、小鹤都试；
#   3. 插件开：打两个字母以后照常出词块树，和不开时一样。
# 不碰 ~/Library/NovaSquirrel，独立临时目录，退出即清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NOVA_APP:-$ROOT/build-release/Build/Products/Release/Squirrel.app}"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-spsingle); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/user" "$T/log" "$T/shared" "$T/keymap"
for item in "$SS"/*; do
  base="$(basename "$item")"
  if [ "$base" = lua ]; then ln -s "$ROOT/nova-schema/lua" "$T/shared/lua"; else ln -s "$item" "$T/shared/$base"; fi
done
printf 'sp_single_letter: true\n' > "$T/keymap/keys.yaml"

cat > "$T/t.cc" <<'CC'
#include <chrono>
#include <cstdio>
#include <string>
#include <thread>
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static int failures = 0, gen = 10;
static std::string S, commits;
static void key(int k) {
  api->process_key(sid, k, 0);
  RIME_STRUCT(RimeCommit, cm);
  if (api->get_commit(sid, &cm)) { if (cm.text) commits += cm.text; api->free_commit(&cm); }
}
static std::string prop(const char* n) { char b[8192] = {0}; api->get_property(sid, n, b, sizeof b); return b; }
static std::string first() {
  RimeCandidateListIterator it = {0}; std::string o;
  if (api->candidate_list_begin(sid, &it)) { if (api->candidate_list_next(&it)) o = it.candidate.text; api->candidate_list_end(&it); }
  return o;
}
static void reset(const char* layout, const char* keymap) {
  api->clear_composition(sid); commits.clear();
  const bool zrm = std::string(layout) == "zrm";
  api->set_option(sid, "zrm", zrm ? True : False); api->set_option(sid, "quanpin", False);
  api->set_property(sid, "nova_layout", layout);
  api->set_property(sid, "nova_layout_dir", zrm ? "" : (S + "/plugins/" + layout + "/").c_str());
  api->set_property(sid, "nova_keymap_dirs", keymap);
  api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
  api->set_property(sid, "nova_lm_reset", "1");
}
static void expect(const std::string& name, const std::string& got, const std::string& want) {
  const bool ok = got == want;
  if (!ok) ++failures;
  std::printf("%s [%s]: %s%s\n", ok ? "PASS" : "FAIL", name.c_str(), got.c_str(), ok ? "" : (" (want " + want + ")").c_str());
}
static void single(const char* layout, const char* km, const char* letter, const char* want_first, bool on) {
  const std::string tag = std::string(layout) + (on ? "_on_" : "_off_") + letter;
  reset(layout, km);
  key((unsigned char)letter[0]);
  expect(tag + "_tree", prop("nova_tree") == "\n" ? "hidden" : "shown", on ? "shown" : "hidden");
  expect(tag + "_first", first(), want_first);
  key(' ');
  expect(tag + "_space", commits, want_first);
}
int main(int argc, char** argv) {
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = argv[1]; tr.user_data_dir = argv[2]; tr.log_dir = argv[3];
  tr.distribution_code_name = "Squirrel"; tr.distribution_name = "Nova"; tr.distribution_version = "1.0.6";
  tr.app_name = "rime.spsingle";
  api->setup(&tr); api->initialize(&tr); api->join_maintenance_thread();
  S = argv[1]; const char* km = argv[4];
  sid = api->create_session(); api->select_schema(sid, "nova");
  for (int i = 0; i < 60 && prop("nova_lm_ready") != "1"; ++i) {
    key('a'); std::this_thread::sleep_for(std::chrono::milliseconds(50)); key(0xff08);
  }
  for (const char* layout : {"zrm", "flypy"}) {
    single(layout, "", "a", "a", false);
    single(layout, "", "n", "n", false);
    single(layout, km, "a", "啊", true);
    single(layout, km, "n", "你", true);
    // 两个字母以后照常出树，和不开时一样。
    std::string trees[2];
    for (int on = 0; on < 2; ++on) {
      reset(layout, on ? km : "");
      key('n'); key('i');
      trees[on] = prop("nova_tree");
    }
    expect(std::string(layout) + "_two_letters_same_tree", trees[1] == trees[0] && !trees[0].empty() ? "same" : "differ", "same");
  }
  api->destroy_session(sid); api->finalize();
  if (failures) { std::printf("FAILED %d\n", failures); return 1; }
  std::printf("ALL sp-single-letter checks PASSED\n");
  return 0;
}
CC
clang++ -std=c++17 -O2 "$T/t.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/t"
(cd "$APP/Contents/MacOS" && "$T/t" "$T/shared" "$T/user" "$T/log" "$T/keymap" 2>/dev/null)
