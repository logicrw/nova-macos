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
mkdir -p "$TMP/user/nova_lm" "$TMP/log" "$TMP/shared"
touch "$TMP/user/nova_lm/debug.on"
for item in "$SS"/*; do
  base="$(basename "$item")"
  if [ "$base" = "lua" ]; then
    ln -s "$ROOT/nova-schema/lua" "$TMP/shared/lua"
  else
    ln -s "$item" "$TMP/shared/$base"
  fi
done

cat > "$TMP/test.cc" << 'EOF'
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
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

  struct CandInfo {
    std::string text;
    std::string comment;
    std::string preedit;
    int sel_start = 0;
    int sel_end = 0;
    int length = 0;
  };

  CandInfo type_and_get_cand0_info(const std::string& seq) {
    for (char c : seq) api->process_key(sid, (int)(unsigned char)c, 0);
    RimeContext ctx = {0};
    RIME_STRUCT_INIT(RimeContext, ctx);
    api->get_context(sid, &ctx);
    CandInfo info;
    if (ctx.menu.num_candidates > 0) {
      info.text = ctx.menu.candidates[0].text ? ctx.menu.candidates[0].text : "";
      info.comment = ctx.menu.candidates[0].comment ? ctx.menu.candidates[0].comment : "";
    }
    info.preedit = ctx.composition.preedit ? ctx.composition.preedit : "";
    info.sel_start = ctx.composition.sel_start;
    info.sel_end = ctx.composition.sel_end;
    info.length = ctx.composition.length;
    api->free_context(&ctx);
    return info;
  }

  std::string type_and_get_cand0(const std::string& seq) {
    return type_and_get_cand0_info(seq).text;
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

  // 3b. Production nova_lm_surrounding: strict contrast against 0-context cold start,
  //     left-truncated 200-UTF-16 ASCII fragment guard, and "-" explicit empty-line clear.
  r.setup("zrm", "");
  std::string cold_mlfh = r.type_and_get_cand0("mlfh");
  expect_eq("cold_mlfh_baseline", cold_mlfh, "买房");

  r.setup("zrm", "");
  api->set_property(sid, "nova_lm_surrounding", "房东急着把手里那套旧房低价");
  expect_eq("surrounding_cold_start_maifang", r.type_and_get_cand0("mlfh"), "卖房");

  r.setup("zrm", "");
  api->set_property(sid, "nova_lm_surrounding", "\x1e" "onstexpr 房东急着把手里那套旧房低价");
  expect_eq("surrounding_truncated_prefix_maifang", r.type_and_get_cand0("mlfh"), "卖房");

  r.setup("zrm", "");
  api->set_property(sid, "nova_lm_surrounding", "房东急着把手里那套旧房低价");
  r.commit_keys("a ");
  api->set_property(sid, "nova_lm_surrounding", "-");
  expect_eq("surrounding_dash_clears_stale_history", r.type_and_get_cand0("mlfh"), "买房");

  r.setup("zrm", "");
  api->set_property(sid, "nova_lm_surrounding", "房东急着把手里那套旧房低价\n");
  expect_eq("surrounding_newline_respects_repick_min_syllables", r.type_and_get_cand0("mlfh"), "买房");

  // 3c. Quanpin canonical ü->u aliases: nue -> 虐, lue -> 略 (never split into nu+e / lu+e).
  api->clear_composition(sid);
  api->set_option(sid, "zrm", False);
  api->set_option(sid, "quanpin", True);
  api->set_property(sid, "nova_layout", "quanpin");
  api->set_property(sid, "nova_hooks", "");
  api->set_property(sid, "nova_lm_reset", "1");
  expect_eq("quanpin_nue_alias", r.type_and_get_cand0("nue"), "虐");
  api->clear_composition(sid);
  api->set_property(sid, "nova_lm_reset", "1");
  expect_eq("quanpin_lue_alias", r.type_and_get_cand0("lue"), "略");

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

    // 6. sp-tail-initial real librime functional check: single letter 'l' -> '了' (nova_tree == "\n").
    std::string sp_tail_only;
    size_t pos = hooks_prop.find("sp-tail-initial/");
    if (pos != std::string::npos) {
      size_t ls = hooks_prop.rfind('\n', pos);
      size_t start = (ls == std::string::npos) ? 0 : ls + 1;
      size_t end = hooks_prop.find('\n', pos);
      sp_tail_only = hooks_prop.substr(start, end == std::string::npos ? std::string::npos : end - start) + "\n";
      r.setup("zrm", sp_tail_only);
      expect_eq("sp_tail_initial_single_l", r.type_and_get_cand0("l"), "了");
    }
  }

  // 7. Real SimpleCandidate in-place mutation + same-text replacement spoofing blocked + nova.now_ms() steady_clock.
  if (argc > 5 && argv[5][0] != '\0') {
    r.setup("zrm", "");
    Runner::CandInfo base_gvdh = r.type_and_get_cand0_info("gvdh");
    std::string probe_hook = std::string(argv[5]) + "\n";
    r.setup("zrm", probe_hook);
    Runner::CandInfo spoof_gvdh = r.type_and_get_cand0_info("gvdh");
    expect_eq("sandbox_inplace_cand_blocked", spoof_gvdh.text, "归档");
    if (spoof_gvdh.comment == "spoofed") {
      std::fprintf(stderr, "FAIL [sandbox_same_text_spoof_comment_blocked]: got comment='spoofed'\n");
      failures++;
    } else {
      std::printf("PASS [sandbox_same_text_spoof_comment_blocked]: comment='%s'\n", spoof_gvdh.comment.c_str());
    }
    expect_eq("sandbox_same_text_spoof_preedit_preserved", spoof_gvdh.preedit, base_gvdh.preedit);
    expect_eq("sandbox_same_text_spoof_span_preserved",
              std::to_string(spoof_gvdh.sel_start) + ":" + std::to_string(spoof_gvdh.sel_end) + ":" + std::to_string(spoof_gvdh.length),
              std::to_string(base_gvdh.sel_start) + ":" + std::to_string(base_gvdh.sel_end) + ":" + std::to_string(base_gvdh.length));
    // Confirming with space must commit full "归档" and clear composition (fails if span was corrupted to 0..0).
    api->process_key(sid, ' ', 0);
    RimeCommit cm = {0};
    RIME_STRUCT_INIT(RimeCommit, cm);
    std::string committed;
    if (api->get_commit(sid, &cm)) {
      committed = cm.text ? cm.text : "";
      api->free_commit(&cm);
    }
    expect_eq("sandbox_same_text_spoof_commit_span", committed, "归档");
    std::string t1_str = r.type_and_get_cand0("z");
    // Read two timestamps 200ms apart from probe hook translator
    r.setup("zrm", probe_hook);
    std::string ms1 = r.type_and_get_cand0("nowms");
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    r.setup("zrm", probe_hook);
    std::string ms2 = r.type_and_get_cand0("nowms");
    long long v1 = 0, v2 = 0;
    try { v1 = std::stoll(ms1); v2 = std::stoll(ms2); } catch (...) {}
    long long dt = v2 - v1;
    if (dt >= 150 && dt < 2000) {
      std::printf("PASS [now_ms_steady_clock]: dt=%lldms\n", dt);
    } else {
      std::fprintf(stderr, "FAIL [now_ms_steady_clock]: ms1='%s' ms2='%s' dt=%lldms\n", ms1.c_str(), ms2.c_str(), dt);
      failures++;
    }
  }

  // 8. Real librime Stage-2 reranker tail real-word protection (nova_lm.cc:3563 tail_real_word_guard under has_rr_map).
  {
    std::string rr_path = std::string(shared_dir) + "/nova_lm/gpt2.gguf";
    r.setup("zrm", "");
    api->set_property(sid, "nova_lm_reranker", rr_path.c_str());
    api->set_property(sid, "nova_lm_reranker_weight", "1.0");
    api->process_key(sid, 'a', 0);
    bool rr_ready = false;
    for (int i = 0; i < 400; ++i) {
      char r2[8] = {0};
      api->get_property(sid, "nova_lm_reranker_ready", r2, sizeof(r2));
      if (std::strcmp(r2, "1") == 0) { rr_ready = true; break; }
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
      api->process_key(sid, 0xff08, 0);
      api->process_key(sid, 'a', 0);
    }
    expect_eq("reranker_loaded_ready", rr_ready ? "1" : "0", "1");

    auto trigger_idle_rerank = [&]() {
      api->set_property(sid, "nova_idle_fired", "1");
      api->process_key(sid, 0xffd1, 0);
      std::this_thread::sleep_for(std::chrono::milliseconds(150));
      api->set_property(sid, "nova_idle_fired", "1");
      api->process_key(sid, 0xffd1, 0);
      RimeContext ctx = {0};
      RIME_STRUCT_INIT(RimeContext, ctx);
      api->get_context(sid, &ctx);
      std::string out = ctx.menu.num_candidates > 0 ? ctx.menu.candidates[0].text : "";
      api->free_context(&ctx);
      return out;
    };

    // 8a. 「把」+ gvdh with reranker enabled stays 「归档」.
    r.setup("zrm", "");
    r.commit_keys("ba ");
    r.type_and_get_cand0("gvdh");
    expect_eq("reranker_tail_ba_gvdh", trigger_idle_rerank(), "归档");

    // 8b. 3-syllable bagvdh meets reranker_min_syllables (3) so Stage-2 MAP (has_rr_map=true) actively scores
    //     and prefers 把鬼当, yet tail_real_word_guard preserves tail real word 归档 -> 「把归档」.
    r.setup("zrm", "");
    r.type_and_get_cand0("bagvdh");
    expect_eq("reranker_tail_bagvdh_rr_map", trigger_idle_rerank(), "把归档");

    // 8c. Once right context arrives (「把」+ gvdhrfkj), Stage-2 MAP repicks normally -> 「鬼当人看」.
    r.setup("zrm", "");
    r.commit_keys("ba ");
    r.type_and_get_cand0("gvdhrfkj");
    expect_eq("reranker_right_context_guidangrenkan", trigger_idle_rerank(), "鬼当人看");

    // Verify debug.log proves Stage-2 reranker (rr=) actually executed on bagvdh and gvdhrfkj (non-vacuous).
    std::ifstream dbg(std::string(user_dir) + "/nova_lm/debug.log");
    std::string line;
    bool saw_bagvdh_rr = false, saw_gvdhrfkj_rr = false;
    while (std::getline(dbg, line)) {
      if (line.find("\tkey\tbagvdh\t") != std::string::npos && line.find(" rr=") != std::string::npos)
        saw_bagvdh_rr = true;
      if (line.find("\tkey\tgvdhrfkj\t") != std::string::npos && line.find(" rr=") != std::string::npos)
        saw_gvdhrfkj_rr = true;
    }
    expect_eq("reranker_bagvdh_stage2_executed", saw_bagvdh_rr ? "1" : "0", "1");
    expect_eq("reranker_gvdhrfkj_stage2_executed", saw_gvdhrfkj_rr ? "1" : "0", "1");
  }

  // 9. Real-librime Lua allocator OOM isolation: string doubling, gsub doubling, and pcall-wrapped OOM.
  if (argc >= 9) {
    struct OomCase {
      const char* name;
      const char* dir;
      const char* gen;
    } cases[] = {
        {"oom_concat_hook", argv[6], "oom_gen_1"},
        {"oom_gsub_hook", argv[7], "oom_gen_2"},
        {"oom_pcall_hook", argv[8], "oom_gen_3"},
    };
    for (const auto& tc : cases) {
      r.setup("zrm", tc.dir);
      api->set_property(sid, "nova_plugins_gen", tc.gen);
      expect_eq((std::string(tc.name) + "_first").c_str(), r.type_and_get_cand0("nihk"), "你好");
      r.setup("zrm", tc.dir);
      api->set_property(sid, "nova_plugins_gen", tc.gen);
      expect_eq((std::string(tc.name) + "_after_disable").c_str(), r.type_and_get_cand0("nihk"), "你好");
    }
  }

  // 10. Real-librime Quanpin fuzzy regression cases (fuzzy-mandarin).
  if (argc >= 10 && argv[9][0] != '\0') {
    std::string fdir = std::string(argv[9]) + "\n";
    auto setup_qp_fuzzy = [&]() {
      api->clear_composition(sid);
      api->set_option(sid, "zrm", False);
      api->set_option(sid, "quanpin", True);
      api->set_property(sid, "nova_layout", "quanpin");
      api->set_property(sid, "nova_algebra_dirs", fdir.c_str());
      api->set_property(sid, "nova_plugins_gen", "fuzzy_test");
      api->set_property(sid, "nova_hooks", "");
      api->set_property(sid, "nova_lm_reset", "1");
    };
    struct FuzzyTop1 {
      const char* keys;
      const char* want;
    } fuzzy_top1[] = {
        {"zhengde", "真的"},
        {"shikao", "思考"},
        {"qinkuang", "情况"},
        {"zongguo", "中国"},
        {"senme", "什么"},
        {"cifan", "吃饭"},
        {"lanfang", "南方"},
        {"penyou", "朋友"},
        {"jinchan", "经常"},
        {"rengzheng", "认真"},
        {"zeshi", "则是"},
        {"jinxing", "进行"},
        {"zhende", "真的"},
        {"sikao", "思考"},
    };
    for (const auto& tc : fuzzy_top1) {
      setup_qp_fuzzy();
      expect_eq((std::string("fuzzy_") + tc.keys).c_str(), r.type_and_get_cand0(tc.keys), tc.want);
    }

    // Exact-vs-fuzzy balance: yishi -> 意识 with 意思 in tree; jingxin -> 精心 with 进行 in tree.
    setup_qp_fuzzy();
    expect_eq("fuzzy_yishi_exact_top1", r.type_and_get_cand0("yishi"), "意识");
    expect_eq("fuzzy_yishi_tree_has_yisi", r.get_tree().find("意思") != std::string::npos ? "1" : "0", "1");

    setup_qp_fuzzy();
    r.commit_keys("shenme ");
    expect_eq("fuzzy_shenme_yishi_ctx", r.type_and_get_cand0("yishi"), "意思");

    setup_qp_fuzzy();
    expect_eq("fuzzy_jingxin_exact_top1", r.type_and_get_cand0("jingxin"), "精心");
    expect_eq("fuzzy_jingxin_tree_has_jinxing", r.get_tree().find("进行") != std::string::npos ? "1" : "0", "1");

    // 4-syllable fuzzy: zheshiduide surfaces 则是对的 in both nova_tree and candidate list.
    setup_qp_fuzzy();
    for (char c : std::string("zheshiduide")) api->process_key(sid, (int)(unsigned char)c, 0);
    RimeContext zctx = {0};
    RIME_STRUCT_INIT(RimeContext, zctx);
    api->get_context(sid, &zctx);
    std::string zc0 = zctx.menu.num_candidates > 0 ? zctx.menu.candidates[0].text : "";
    bool zcands_has = false;
    for (int i = 0; i < zctx.menu.num_candidates; ++i) {
      if (zctx.menu.candidates[i].text && std::string(zctx.menu.candidates[i].text) == "则是对的")
        zcands_has = true;
    }
    api->free_context(&zctx);
    expect_eq("fuzzy_zheshiduide_top1", zc0, "这是对的");
    expect_eq("fuzzy_zheshiduide_tree_has_zeshi", r.get_tree().find("则是对的") != std::string::npos ? "1" : "0", "1");
    expect_eq("fuzzy_zheshiduide_cands_has_zeshi", zcands_has ? "1" : "0", "1");

    // Tab focus on promoted merged 2-syllable block (qinkuang).
    setup_qp_fuzzy();
    for (char c : std::string("qinkuang")) api->process_key(sid, (int)(unsigned char)c, 0);
    api->process_key(sid, 0xff09, 0);
    std::string tab_tree = r.get_tree();
    expect_eq("fuzzy_qinkuang_tab_ok",
              (tab_tree.find("情况") != std::string::npos && tab_tree.find("p1/") != std::string::npos) ? "1" : "0",
              "1");

    api->set_property(sid, "nova_algebra_dirs", "");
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

mkdir -p "$TMP/probe_hook"
cat > "$TMP/probe_hook/manifest.yaml" <<'EOF'
id: probe_hook
type: hook
name: Probe
version: 1.0.0
author: Test
license: MIT
files:
  hook.lua: 0000000000000000000000000000000000000000000000000000000000000000
EOF
cat > "$TMP/probe_hook/hook.lua" <<'EOF'
return {
  on_translate = function(input)
    if input == "nowms" then
      return { { text = tostring(nova.now_ms()), quality = 9999 } }
    end
  end,
  on_filter = function(cands)
    if cands[1] then
      pcall(function() cands[1].text = "HIJACKED_INPLACE" end)
      local fake = { { text = cands[1].text, comment = "spoofed", type = "evil" } }
      for i = 2, #cands do fake[i] = cands[i] end
      return fake
    end
    return nil
  end,
}
EOF

make_oom_hook() {
  local dir="$1"
  local id="$2"
  local body="$3"
  mkdir -p "$dir"
  cat > "$dir/manifest.yaml" <<EOF
id: $id
type: hook
name: $id
version: 1.0.0
author: Test
license: MIT
files:
  hook.lua: 0000000000000000000000000000000000000000000000000000000000000000
EOF
  cat > "$dir/hook.lua" <<EOF
return {
  on_translate = function(input)
$body
  end,
}
EOF
}

make_oom_hook "$TMP/oom_concat" "oom_concat" '    local s = "aaaaaaaa"
    for i = 1, 27 do s = s .. s end
    return { { text = "SURVIVED_" .. #s, quality = 9999 } }'

make_oom_hook "$TMP/oom_gsub" "oom_gsub" '    local s = "aaaaaaaa"
    for i = 1, 27 do s = s:gsub(".", "%0%0") end
    return { { text = "SURVIVED_" .. #s, quality = 9999 } }'

make_oom_hook "$TMP/oom_pcall" "oom_pcall" '    pcall(function()
      local s = "aaaaaaaa"
      for i = 1, 27 do s = s .. s end
    end)
    return { { text = "SURVIVED", quality = 9999 } }'

FUZZY_MANDARIN=""
if [ -d "$PLUGINS_REPO/fuzzy-mandarin" ]; then
  FUZZY_MANDARIN="$PLUGINS_REPO/fuzzy-mandarin/"
fi

(cd "$APP/Contents/MacOS" && "$TMP/test_invariants" "$TMP/shared" "$TMP/user" "$TMP/log" "$HOOKS" "$TMP/probe_hook/" "$TMP/oom_concat/" "$TMP/oom_gsub/" "$TMP/oom_pcall/" "$FUZZY_MANDARIN")
