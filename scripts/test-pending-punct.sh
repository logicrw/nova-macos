#!/bin/bash
# 标点暂存（keymap 插件 pending_punctuation: true + lua/nova_pending_punctuation.lua + librime 补丁）实机回放：
#   1. 插件不开：「你好」+ 逗号的上屏与没合入前一样，不留暂存前文；
#   2. 打开：nihk , nihk ! 空格 -> 一次上屏「你好，你好！」，中途不上屏；
#   3. 只剩暂存时退格撤回上一次暂存，回到「nihk」继续改；Esc 全部清掉、不上屏；
#      全拼 / 小鹤退格删空当前分句时只删这一句，暂存前文保留（nova-windows#37）；
#   4. 有暂存时切英文（ascii_mode），暂存内容照常上屏，不丢。
# 不碰 ~/Library/NovaSquirrel，独立临时目录，退出即清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NOVA_APP:-$ROOT/build-release/Build/Products/Release/Squirrel.app}"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-pendpunct); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/user" "$T/log" "$T/shared" "$T/keymap"
for item in "$SS"/*; do
  base="$(basename "$item")"
  if [ "$base" = lua ]; then ln -s "$ROOT/nova-schema/lua" "$T/shared/lua"; else ln -s "$item" "$T/shared/$base"; fi
done
printf 'pending_punctuation: true\n' > "$T/keymap/keys.yaml"

cat > "$T/t.cc" <<'EOF'
#include <chrono>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static int failures = 0;
static std::string commits;
static void key(int k) {
  api->process_key(sid, k, 0);
  RIME_STRUCT(RimeCommit, cm);
  if (api->get_commit(sid, &cm)) { if (cm.text) commits += cm.text; api->free_commit(&cm); }
}
static void keys(const char* s) { for (; *s; ++s) key((unsigned char)*s); }
static std::string prop(const char* n) { char b[4096] = {0}; api->get_property(sid, n, b, sizeof b); return b; }
static std::string input() { const char* s = api->get_input(sid); return s ? s : ""; }
static void expect(const char* name, const std::string& got, const std::string& want) {
  if (got == want) std::printf("PASS [%s]: %s\n", name, got.c_str());
  else { std::printf("FAIL [%s]: got '%s' want '%s'\n", name, got.c_str(), want.c_str()); ++failures; }
}
static void reset(const char* keymap_dir, const char* gen) {
  api->clear_composition(sid);
  api->set_option(sid, "ascii_mode", False);
  api->set_option(sid, "ascii_punct", False);
  api->set_option(sid, "zrm", True);
  api->set_option(sid, "quanpin", False);
  api->set_property(sid, "nova_layout", "zrm");
  api->set_property(sid, "nova_keymap_dirs", keymap_dir);
  api->set_property(sid, "nova_plugins_gen", gen);
  api->set_property(sid, "nova_lm_reset", "1");
  commits.clear();
}
int main(int argc, char** argv) {
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = argv[1]; tr.user_data_dir = argv[2]; tr.log_dir = argv[3];
  tr.distribution_code_name = "Squirrel"; tr.distribution_name = "Nova"; tr.distribution_version = "1.0.6";
  tr.app_name = "rime.pendpunct";
  api->setup(&tr); api->initialize(&tr); api->join_maintenance_thread();
  sid = api->create_session(); api->select_schema(sid, "nova");
  const std::string dir = std::string(argv[4]) + "/";
  for (int i = 0; i < 60 && prop("nova_lm_ready") != "1"; ++i) {
    key('a'); std::this_thread::sleep_for(std::chrono::milliseconds(50)); key(0xff08);
  }

  // 1. 插件不开：逗号不暂存。
  reset("", "1");
  keys("nihk,");
  expect("off_no_prefix", prop("nova_pending_prefix"), "");
  expect("off_commits_on_comma", commits, "你好，");

  // 2. 打开：两句暂存，空格一次上屏。
  reset(dir.c_str(), "2");
  keys("nihk,");
  expect("on_prefix_1", prop("nova_pending_prefix"), "你好，");
  expect("on_input_cleared", input(), "");
  expect("on_no_commit_yet", commits, "");
  keys("nihk!");
  expect("on_prefix_2", prop("nova_pending_prefix"), "你好，你好！");
  key(' ');
  expect("on_space_commits_all", commits, "你好，你好！");
  expect("on_prefix_cleared", prop("nova_pending_prefix"), "");

  // 3a. 退格撤回上一次暂存。
  reset(dir.c_str(), "3");
  keys("nihk,");
  key(0xff08);
  expect("bs_prefix_popped", prop("nova_pending_prefix"), "");
  expect("bs_input_restored", input(), "nihk");
  expect("bs_no_commit", commits, "");
  // 3b. Esc 清空不上屏。
  reset(dir.c_str(), "4");
  keys("nihk,");
  key(0xff1b);
  expect("esc_prefix_cleared", prop("nova_pending_prefix"), "");
  expect("esc_no_commit", commits, "");
  // 3c. 全拼：退格删空当前分句只删这一句，不动暂存前文（nova-windows#37）；再退格才撤回暂存。
  //     上屏应和没打错（直接 nihao,ma 空格）时完全一样。
  reset(dir.c_str(), "6");
  api->set_option(sid, "zrm", False);
  api->set_option(sid, "quanpin", True);
  api->set_property(sid, "nova_layout", "quanpin");
  keys("nihao,ma");
  key(' ');
  const std::string qp_direct = commits;
  expect("qp_direct_has_prefix", qp_direct.substr(0, std::strlen("你好，")), "你好，");
  reset(dir.c_str(), "6b");
  api->set_option(sid, "zrm", False);
  api->set_option(sid, "quanpin", True);
  api->set_property(sid, "nova_layout", "quanpin");
  keys("nihao,w");
  key(0xff08);
  expect("qp_bs_keeps_prefix", prop("nova_pending_prefix"), "你好，");
  expect("qp_bs_input_empty", input(), "");
  keys("ma");
  key(' ');
  expect("qp_bs_commit_same_as_direct", commits, qp_direct);
  reset(dir.c_str(), "7");
  api->set_option(sid, "zrm", False);
  api->set_option(sid, "quanpin", True);
  api->set_property(sid, "nova_layout", "quanpin");
  keys("nihao,w");
  key(0xff08);
  key(0xff08);
  expect("qp_bs2_prefix_popped", prop("nova_pending_prefix"), "");
  expect("qp_bs2_raw_restored", prop("nova_qp_raw"), "nihao");
  expect("qp_bs2_no_commit", commits, "");
  // 3d. 别家双拼（小鹤；微软、搜狗同一条路径）：同样只删当前分句。
  reset(dir.c_str(), "9");
  api->set_option(sid, "zrm", False);
  api->set_property(sid, "nova_layout", "flypy");
  keys("nihc,w");
  key(0xff08);
  expect("flypy_bs_keeps_prefix", prop("nova_pending_prefix"), "你好，");
  expect("flypy_bs_input_empty", input(), "");

  // 4. 切英文：暂存照常上屏。
  reset(dir.c_str(), "5");
  keys("nihk,");
  api->set_option(sid, "ascii_mode", True);
  RIME_STRUCT(RimeCommit, cm);
  if (api->get_commit(sid, &cm)) { if (cm.text) commits += cm.text; api->free_commit(&cm); }
  expect("ascii_commits_prefix", commits, "你好，");
  expect("ascii_prefix_cleared", prop("nova_pending_prefix"), "");

  api->destroy_session(sid); api->finalize();
  if (failures) { std::printf("FAILED %d\n", failures); return 1; }
  std::printf("ALL pending punctuation checks PASSED\n");
  return 0;
}
EOF
clang++ -std=c++17 -O2 "$T/t.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/t"
(cd "$APP/Contents/MacOS" && "$T/t" "$T/shared" "$T/user" "$T/log" "$T/keymap")
