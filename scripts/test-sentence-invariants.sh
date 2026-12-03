#!/bin/bash
# 整句不变量与插件零副作用回归门禁（实机 librime + GPT-2 + 真实市场钩子插件）。
# 验证内容：
#   1. 句末真词保护：「把」+ gvdh 保持「归档」，不误改成散字「鬼当」；
#   2. 整句连打稳定：「把」+ gvdhannqfhzlvemeyige -> 「归档按钮放在这么一个」；
#   3. 右文到位正常纠偏：「把」+ gvdhrkkj -> 「鬼当人看」；
#   4. 句末真词对真词正常重选：「这个方案」+ tlvh -> 「太长」（不被误拦）；
#   5. 全开 nova-plugins 市场增强钩子（sp-jianpin/sp-tail-initial/sp-typo-*/abbrev-memory/last-word-alts/idle-reveal）
#      vs 全关对拍：完整双拼整句首选与辅助码筛字（gvAX、gvdhMD、gv`ax）必须 100% 逐字节一致。
# 不碰 ~/Library/NovaSquirrel 或系统输入法，使用独立临时目录并在退出时清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build-release/Build/Products/Release/Squirrel.app"
FW="$APP/Contents/Frameworks"
SS="$APP/Contents/SharedSupport"
PLUGINS_REPO="${NOVA_PLUGINS_DIR:-$ROOT/../nova-plugins/plugins}"

[ -d "$SS/build" ] || { echo "缺少构建产物：$SS/build，请先运行 scripts/build-nova.sh"; exit 1; }
[ -f "$FW/librime.1.dylib" ] || { echo "缺少 $FW/librime.1.dylib"; exit 1; }

TMP=$(mktemp -d -t nova-invariants)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/user" "$TMP/log"

cat > "$TMP/test.cc" << 'EOF'
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>
#include "librime/src/rime_api.h"

struct Runner {
  RimeApi* api;
  RimeSessionId sid;

  void setup(const std::string& layout, const std::string& hooks_prop) {
    api->clear_composition(sid);
    api->set_option(sid, "zrm", layout == "zrm" ? True : False);
    api->set_option(sid, "quanpin", False);
    api->set_option(sid, "sp_abbrev", False);
    api->set_option(sid, "last_alts", False);
    api->set_property(sid, "nova_layout", layout.c_str());
    api->set_property(sid, "nova_hooks", hooks_prop.c_str());
    api->set_property(sid, "nova_plugins_gen", hooks_prop.empty() ? "1" : "2");
    api->set_property(sid, "nova_lm_reset", "1");
  }

  void commit_keys(const std::string& seq) {
    for (char c : seq) api->process_key(sid, (int)(unsigned char)c, 0);
    RimeCommit cm = {0};
    RIME_STRUCT_INIT(RimeCommit, cm);
    if (api->get_commit(sid, &cm)) api->free_commit(&cm);
  }

  std::string type_and_get_cand0(const std::string& seq) {
    for (char c : seq) api->process_key(sid, (int)(unsigned char)c, 0);
    RimeContext ctx = {0};
    RIME_STRUCT_INIT(RimeContext, ctx);
    api->get_context(sid, &ctx);
    std::string out = ctx.menu.num_candidates > 0 ? ctx.menu.candidates[0].text : "";
    api->free_context(&ctx);
    return out;
  }

  std::string get_tree() {
    char buf[8192] = {0};
    api->get_property(sid, "nova_tree", buf, sizeof(buf));
    return buf;
  }
};

static int failures = 0;
static void expect_eq(const char* name, const std::string& got, const std::string& want) {
  if (got != want) {
    std::fprintf(stderr, "FAIL [%s]: got='%s', want='%s'\n", name, got.c_str(), want.c_str());
    failures++;
  } else {
    std::printf("PASS [%s]: %s\n", name, got.c_str());
  }
}

int main(int argc, char** argv) {
  if (argc < 4) return 2;
  const char* shared_dir = argv[1];
  const char* user_dir = argv[2];
  const char* log_dir = argv[3];
  const std::string hooks_prop = argc >= 5 ? argv[4] : "";

  RimeApi* api = rime_get_api();
  RimeTraits traits = {0};
  RIME_STRUCT_INIT(RimeTraits, traits);
  traits.shared_data_dir = shared_dir;
  traits.user_data_dir = user_dir;
  traits.log_dir = log_dir;
  traits.distribution_code_name = "Squirrel";
  traits.distribution_name = "Nova";
  traits.distribution_version = "1.0.6";
  traits.app_name = "rime.invariants";
  api->setup(&traits);
  api->initialize(&traits);
  api->join_maintenance_thread();

  RimeSessionId sid = api->create_session();
  api->select_schema(sid, "nova");
  // Wait for async GPT-2 model load in nova_lm_filter.
  api->process_key(sid, 'a', 0);
  for (int i = 0; i < 40; ++i) {
    char ready[8] = {0};
    api->get_property(sid, "nova_lm_ready", ready, sizeof(ready));
    if (std::strcmp(ready, "1") == 0) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    api->process_key(sid, 0xff08, 0);
    api->process_key(sid, 'a', 0);
  }
  api->clear_composition(sid);

  Runner r{api, sid};

  // 1. Tail real-word protection: 「把」+ gvdh must stay 「归档」 (not 「鬼当」).
  r.setup("zrm", "");
  r.commit_keys("ba ");
  expect_eq("tail_real_word_gvdh", r.type_and_get_cand0("gvdh"), "归档");
  // Continuing the sentence: 「把」+ gvdhannqfhzlvemeyige -> 「归档按钮放在这么一个」.
  std::string full_base = r.type_and_get_cand0("annqfhzlvemeyige");
  expect_eq("full_sentence_guidang", full_base, "归档按钮放在这么一个");

  // 2. Right context arrives -> 「把」+ gvdhrfkj repicks to 「鬼当人看」.
  r.setup("zrm", "");
  r.commit_keys("ba ");
  expect_eq("right_context_guidangrenkan", r.type_and_get_cand0("gvdhrfkj"), "鬼当人看");

  // 3. Real-word-to-real-word tail repick still works: 「这个方案」+ tlih -> 「太长」.
  r.setup("zrm", "");
  r.commit_keys("vegefhan ");
  expect_eq("real_word_to_real_word_taichang", r.type_and_get_cand0("tlih"), "太长");

  // 4. Auxiliary code baselines (no hooks).
  r.setup("zrm", "");
  std::string aux_gvAX_base = r.type_and_get_cand0("gvAX");
  expect_eq("aux_gvAX_base", aux_gvAX_base, "归");
  r.setup("zrm", "");
  std::string aux_gvdhMD_base = r.type_and_get_cand0("gvdhMD");
  expect_eq("aux_gvdhMD_base", aux_gvdhMD_base, "归档");
  r.setup("zrm", "");
  std::string aux_grave_base = r.type_and_get_cand0("gv`ax");
  expect_eq("aux_gv_grave_ax_base", aux_grave_base, "归");

  // 5. Zero-side-effect parity with ALL marketplace enhancer hooks enabled.
  if (!hooks_prop.empty()) {
    r.setup("zrm", hooks_prop);
    r.commit_keys("ba ");
    std::string gvdh_hooks = r.type_and_get_cand0("gvdh");
    std::string gvdh_tree = r.get_tree();
    expect_eq("hooks_gvdh_cand0", gvdh_hooks, "归档");
    std::string full_hooks = r.type_and_get_cand0("annqfhzlvemeyige");
    expect_eq("hooks_full_sentence_parity", full_hooks, full_base);

    r.setup("zrm", hooks_prop);
    expect_eq("hooks_aux_gvAX_parity", r.type_and_get_cand0("gvAX"), aux_gvAX_base);
    r.setup("zrm", hooks_prop);
    expect_eq("hooks_aux_gvdhMD_parity", r.type_and_get_cand0("gvdhMD"), aux_gvdhMD_base);
    r.setup("zrm", hooks_prop);
    expect_eq("hooks_aux_grave_parity", r.type_and_get_cand0("gv`ax"), aux_grave_base);
  }

  api->destroy_session(sid);
  api->finalize();
  if (failures > 0) {
    std::fprintf(stderr, "FAILED %d invariant checks\n", failures);
    return 1;
  }
  std::printf("ALL sentence & zero-side-effect invariant checks PASSED\n");
  return 0;
}
EOF

clang++ -std=c++17 -O2 "$TMP/test.cc" \
  -I"$ROOT" \
  -L"$FW" -lrime.1 -Wl,-rpath,"$FW" \
  -o "$TMP/test_invariants"

HOOKS=""
if [ -d "$PLUGINS_REPO" ]; then
  for id in idle-reveal abbrev-memory sp-jianpin sp-typo-adjacent sp-typo-swap sp-tail-initial last-word-alts; do
    if [ -f "$PLUGINS_REPO/$id/hook.lua" ]; then
      HOOKS+="$PLUGINS_REPO/$id/"$'\n'
    fi
  done
fi

(cd "$APP/Contents/MacOS" && "$TMP/test_invariants" "$SS" "$TMP/user" "$TMP/log" "$HOOKS")
