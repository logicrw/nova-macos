#!/bin/bash
# 符号插件（日期时间 datetime、符号大全 symbols、表情 emoji，type: punct）与前导键实机回放：
#   1. 不装插件：/ 照旧按下即上屏「、」，orq、ofh、obq 不再出内置符号；
#   2. 装上、默认 o 引导：orq 先日期后 ㏠，ofh、obq、oxq 和 1.0.5 内置的一样；全拼下 orq 也整段交给插件；
#   3. 改成 / 引导（plugin_settings/<id>.tsv）：/ 等下一个键；/fh 出符号；/nihk 得「、你好」；
#      / 接空格、数字、/、标点；英文标点、输入中按 /、全拼、五笔（table）、标点暂存下都不乱。
# 插件取自 ../nova-plugins/plugins（或 NOVA_PLUGINS_DIR）。不碰 ~/Library/NovaSquirrel，独立临时目录，退出即清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NOVA_APP:-$ROOT/build-release/Build/Products/Release/Squirrel.app}"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
PLUGINS="${NOVA_PLUGINS_DIR:-$ROOT/../nova-plugins/plugins}"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
for id in datetime symbols emoji wubi86 pending-punctuation; do
  [ -f "$PLUGINS/$id/manifest.yaml" ] || { echo "缺少插件 $PLUGINS/$id"; exit 1; }
done
T=$(mktemp -d -t nova-symplug); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/user/plugin_settings" "$T/log" "$T/shared"
for item in "$SS"/*; do
  base="$(basename "$item")"
  if [ "$base" = lua ]; then ln -s "$ROOT/nova-schema/lua" "$T/shared/lua"; else ln -s "$item" "$T/shared/$base"; fi
done

cat > "$T/t.cc" <<'EOF'
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <string>
#include <thread>
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static int failures = 0;
static std::string commits, P, U, S, HOOKS;
static bool handled = false;  // 最后一个键引擎吃没吃；没吃的键由应用自己插入
static void key(int k) {
  handled = api->process_key(sid, k, 0);
  RIME_STRUCT(RimeCommit, cm);
  if (api->get_commit(sid, &cm)) { if (cm.text) commits += cm.text; api->free_commit(&cm); }
}
static void keys(const char* s) { for (; *s; ++s) key((unsigned char)*s); }
static std::string prop(const char* n) { char b[4096] = {0}; api->get_property(sid, n, b, sizeof b); return b; }
static std::string input() { const char* s = api->get_input(sid); return s ? s : ""; }
static std::string first() {
  RimeCandidateListIterator it = {0}; std::string out;
  if (api->candidate_list_begin(sid, &it)) {
    if (api->candidate_list_next(&it)) out = it.candidate.text;
    api->candidate_list_end(&it);
  }
  return out;
}
static std::string nth(int n) {
  RimeCandidateListIterator it = {0}; std::string out;
  if (api->candidate_list_begin(sid, &it)) {
    for (int i = 0; i <= n && api->candidate_list_next(&it); ++i) if (i == n) out = it.candidate.text;
    api->candidate_list_end(&it);
  }
  return out;
}
static void expect(const char* name, const std::string& got, const std::string& want) {
  if (got == want) std::printf("PASS [%s]: %s\n", name, got.c_str());
  else { std::printf("FAIL [%s]: got '%s' want '%s'\n", name, got.c_str(), want.c_str()); ++failures; }
}
static void expect_match(const char* name, const std::string& got, bool ok) {
  if (ok) std::printf("PASS [%s]: %s\n", name, got.c_str());
  else { std::printf("FAIL [%s]: got '%s'\n", name, got.c_str()); ++failures; }
}
static bool is_iso_date(const std::string& s) {
  return s.size() == 10 && s[4] == '-' && s[7] == '-';
}
static void lead(const char* id, const char* v) {
  std::ofstream(U + "/plugin_settings/" + id + ".tsv") << (v ? std::string("lead\t") + v + "\n" : std::string());
}
static int gen = 1;
static void reset(const std::string& punct, const char* layout = "zrm", bool quanpin = false) {
  api->clear_composition(sid);
  api->set_option(sid, "ascii_mode", False);
  api->set_option(sid, "ascii_punct", False);
  api->set_option(sid, "english", False);
  api->set_option(sid, "zrm", std::string(layout) == "zrm" ? True : False);
  api->set_option(sid, "quanpin", quanpin ? True : False);
  api->set_property(sid, "nova_layout", layout);
  api->set_property(sid, "nova_layout_type", "");
  api->set_property(sid, "nova_layout_dir", (std::string(layout) == "mspy" ? S + "/plugins/mspy/" : std::string()).c_str());
  api->set_property(sid, "nova_hooks", "");
  api->set_property(sid, "nova_keymap_dirs", "");
  api->set_property(sid, "nova_punct_dirs", punct.c_str());
  api->set_property(sid, "nova_user_lua_dir", U.c_str());
  api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
  api->set_property(sid, "nova_lm_reset", "1");
  commits.clear();
}
int main(int argc, char** argv) {
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = argv[1]; tr.user_data_dir = argv[2]; tr.log_dir = argv[3];
  tr.distribution_code_name = "Squirrel"; tr.distribution_name = "Nova"; tr.distribution_version = "1.0.6";
  tr.app_name = "rime.symplug";
  api->setup(&tr); api->initialize(&tr); api->join_maintenance_thread();
  sid = api->create_session(); api->select_schema(sid, "nova");
  P = argv[4]; U = argv[2]; S = argv[5]; HOOKS = argv[6];
  for (int i = 0; i < 60 && prop("nova_lm_ready") != "1"; ++i) {
    key('a'); std::this_thread::sleep_for(std::chrono::milliseconds(50)); key(0xff08);
  }
  const std::string all = P + "/symbols/\n" + P + "/datetime/\n" + P + "/emoji/\n";

  // 1. 不装插件。
  lead("symbols", nullptr); lead("datetime", nullptr); lead("emoji", nullptr);
  reset("");
  keys("/");
  expect("none_slash_commits_at_once", commits, "、");
  expect("none_slash_no_input", input(), "");
  reset(""); keys("orq");
  expect_match("none_orq_no_date", first(), !is_iso_date(first()));
  reset(""); keys("obq");
  expect_match("none_obq_no_emoji", first(), first() != "😂");

  // 2. 默认 o 引导。
  reset(all); keys("orq");
  expect_match("o_orq_date_first", first(), is_iso_date(first()));
  expect("o_orq_static_after_dates", nth(6), "㏠");
  reset(all); keys("oxq");
  expect("o_oxq_weekday_first", first().substr(0, 6), "星期");
  expect("o_oxq_chess_after", nth(3), "🩧");
  reset(all); keys("ofh");
  expect("o_ofh", first(), "©");
  reset(all); keys("obq");
  expect("o_obq", first(), "😂");
  reset(all); keys("oshrug");
  expect("o_shrug_backslash_once", first(), "¯\\_(ツ)_/¯");
  reset(all); keys("/");
  expect("o_slash_still_commits_at_once", commits, "、");
  reset(all, "quanpin", true); keys("orq");
  expect_match("o_quanpin_orq_date", first(), is_iso_date(first()));
  reset(all); keys("nihk"); key(' ');
  expect("o_plain_typing_unchanged", commits, "你好");

  // 3. / 引导（三个插件都改）。
  lead("symbols", "slash"); lead("datetime", "slash"); lead("emoji", "slash");
  reset(all); keys("/");
  expect("s_slash_waits", input(), "/");
  expect("s_slash_no_commit", commits, "");
  expect("s_slash_first_is_dunhao", first(), "、");
  key(' ');
  expect("s_slash_space", commits, "、");
  reset(all); keys("/fh");
  expect("s_fh_first", first(), "©");
  key(' ');
  expect("s_fh_commit", commits, "©");
  reset(all); keys("/rq");
  expect_match("s_rq_date", first(), is_iso_date(first()));
  reset(all); keys("/bq");
  expect("s_bq", first(), "😂");
  reset(all); keys("/nihk"); key(' ');
  expect("s_nihao", commits, "、你好");
  reset(all); keys("//");
  expect("s_double_slash_commit", commits, "、");
  expect("s_double_slash_input", input(), "/");
  reset(all); keys("/1");
  expect("s_slash_digit_commit", commits, "、");
  expect("s_slash_digit_passed_to_app", handled ? "eaten" : "passed", "passed");
  reset(all); keys("/,");
  expect("s_slash_comma", commits, "、，");
  reset(all); keys("/fh,");
  expect("s_fh_comma", commits, "©，");
  reset(all); keys("/f"); key(0xff08);
  expect("s_backspace_input", input(), "/");
  key(0xff1b);
  expect("s_escape_clears", input() + commits, "");
  reset(all); keys("orq");
  expect_match("s_orq_no_longer_date", first(), !is_iso_date(first()));
  reset(all); api->set_option(sid, "ascii_punct", True); keys("/");
  expect("s_ascii_punct_slash_to_app", std::string(handled ? "eaten" : "passed") + commits + input(), "passed");
  reset(all); keys("nihk/");
  std::string mid = commits + "|" + input();
  lead("symbols", nullptr); lead("datetime", nullptr); lead("emoji", nullptr);
  reset(all); keys("nihk/");
  expect("s_mid_composition_unchanged", mid, commits + "|" + input());
  lead("symbols", "slash"); lead("datetime", "slash"); lead("emoji", "slash");
  reset(all, "quanpin", true); keys("/nihao"); key(' ');
  expect("s_quanpin_nihao", commits, "、你好");
  reset(all, "quanpin", true); keys("/fh");
  expect("s_quanpin_fh", first(), "©");

  // 只有 datetime 选 /：/ 后面只认 rq、sj、xq，/fh 接不上就出顿号再打 fh。
  lead("symbols", nullptr); lead("emoji", nullptr);
  reset(all); keys("/f");
  expect("s_only_datetime_f_breaks", commits, "、");
  reset(all); keys("ofh");
  expect("s_only_datetime_ofh_still_o", first(), "©");

  // 五笔（table）：/ 后面的字母先归符号。
  lead("symbols", "slash");
  reset(all, "wubi86");
  api->set_property(sid, "nova_layout_type", "table");
  api->set_property(sid, "nova_layout_dir", (P + "/wubi86/").c_str());
  api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
  keys("/fh");
  expect("s_table_fh", first(), "©");

  // 打了一半、没有候选（/sh 是 shrug 的开头）：空格原样上屏，数字不起作用，和拼音没有候选时一样。
  reset(all); keys("/sh");
  expect("s_partial_input", input(), "/sh");
  key(' ');
  expect("s_partial_space_raw", commits + "|" + input(), "/sh|");
  reset(all); keys("/sh1");
  expect("s_partial_digit_ignored", commits + "|" + input(), "|/sh");

  // 别家双拼（微软双拼，o 是零声母键）：/ 引导照常；datetime 改回 o 时 orq 整段交给插件。
  reset(all, "mspy"); keys("/nihk"); key(' ');
  expect("s_mspy_nihao", commits, "、你好");
  reset(all, "mspy"); keys("/fh");
  expect("s_mspy_fh", first(), "©");
  lead("datetime", nullptr);
  reset(all, "mspy"); keys("orq");
  expect_match("o_mspy_orq_date", first(), is_iso_date(first()));
  lead("datetime", "slash");

  // 全开市场钩子插件：/ 引导的输入不能让任何钩子报错被停用。
  reset(all);
  api->set_property(sid, "nova_hooks", HOOKS.c_str());
  api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
  keys("/fh"); key(' ');
  expect("s_hooks_fh", commits, "©");
  commits.clear(); keys("/nihk"); key(' ');
  expect("s_hooks_nihao", commits, "、你好");
  commits.clear(); keys("//"); key(0xff1b);
  expect("s_hooks_double_slash", commits, "、");
  api->set_property(sid, "nova_hooks", "");

  // 标点暂存：暂存的子句和 / 引导的符号一起上屏。
  reset(all);
  api->set_property(sid, "nova_keymap_dirs", (P + "/pending-punctuation/").c_str());
  api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
  keys("nihk,");
  expect("s_pending_staged", prop("nova_pending_prefix"), "你好，");
  keys("/fh"); key(' ');
  expect("s_pending_then_symbol", commits, "你好，©");
  commits.clear(); keys("nihk,/nihk"); key(' ');
  expect("s_pending_then_break", commits, "你好，、你好");

  api->clear_composition(sid);
  api->destroy_session(sid); api->finalize();
  std::printf(failures ? "FAILED %d\n" : "ALL PASS\n", failures);
  return failures ? 1 : 0;
}
EOF
clang++ -std=c++17 -O2 "$T/t.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/t"
HOOKS=""
for id in idle-reveal abbrev-memory sp-jianpin sp-typo-adjacent sp-typo-swap sp-tail-initial last-word-alts game-banter rmb-uppercase; do
  [ -f "$PLUGINS/$id/hook.lua" ] && HOOKS+="$PLUGINS/$id/"$'\n'
done
rc=0
"$T/t" "$T/shared" "$T/user" "$T/log" "$PLUGINS" "$SS" "$HOOKS" 2>/dev/null || rc=$?
if grep -rh "nova_hooks: disabled" "$T/log" 2>/dev/null | head -5 | grep -q .; then
  echo "FAIL [hooks_not_disabled]:"; grep -rh "nova_hooks: disabled" "$T/log" | head -5; rc=1
else
  echo "PASS [hooks_not_disabled]"
fi
exit $rc
