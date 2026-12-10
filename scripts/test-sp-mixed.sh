#!/bin/bash
# 双拼简拼混输（keymap 插件 sp_mixed: true + lua/nova_quanpin.lua 的滑动切分与纯简拼）实机回放：
#   1. 小鹤双拼下用户规则的例子：切分（引擎里的编码）与首选；
#   2. 插件不开时这些输入和没装插件一样（avwm、wm 照旧是打错键）；
#      插件开时用户打的分隔符 ' 旁边的单键当声母（h'd 是 h + d，hd 仍是一个音节）；
#   3. 末尾单独一个键当简拼：tadcl「他到了」、nimfhcm「你们好吗」、zzb「走吧」，插件不开时照旧是没打完的音节；
#      这个身份由切分层标（nova_qp_tail）：退格回到同一个输入结果一样；按数字键上屏的就是面板上那个候选；
#      和市场增强钩子（双拼简拼、最后一个词常显备选等）一起装也一样；
#   4. 完整双拼零打扰：scripts/bench/keylat-rows.tsv 前 N 句（自然码、小鹤）逐键对拍，凡是已打的键能两两对齐成完整双拼
#      （偶数个键）时，插件开 / 关的 preedit、候选、词块树（含标记、稳定计数）逐字节一样；
#   5. 奇数个键（末键当简拼猜字）：最后一个词之前的字和上一步一样，只有最后一个词和猜的字会变；
#   6. 混输 + 全部市场增强钩子：上面的例子和辅助码输入（gvAX、gvdhMD、gv`ax、wmJ）的输入串、首选整句与不装钩子时一样；
#      同样 N 句逐键回放，每一键的 preedit、首选、词块（起止和字）与不装钩子时一样，钩子不报错、不被停用。
# 不碰 ~/Library/NovaSquirrel，独立临时目录，退出即清理。用法：bash scripts/test-sp-mixed.sh [对拍句数，默认 80]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${NOVA_APP:-$ROOT/build-release/Build/Products/Release/Squirrel.app}"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
N="${1:-80}"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-spmixed); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/user" "$T/log" "$T/shared" "$T/keymap"
for item in "$SS"/*; do
  base="$(basename "$item")"
  if [ "$base" = lua ]; then ln -s "$ROOT/nova-schema/lua" "$T/shared/lua"; else ln -s "$item" "$T/shared/$base"; fi
done
printf 'sp_mixed: true\n' > "$T/keymap/keys.yaml"

cat > "$T/t.cc" <<'EOF'
#include <chrono>
#include <cstdio>
#include <string>
#include <thread>
#include <vector>
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static int failures = 0, gen = 10;
static std::string S, committed;
static void key(int k) {
  api->process_key(sid, k, 0);
  RIME_STRUCT(RimeCommit, cm);
  if (api->get_commit(sid, &cm)) { committed += cm.text ? cm.text : ""; api->free_commit(&cm); }
}
static void type(const char* s) { for (; *s; ++s) key((unsigned char)*s); }
static std::string input_now() { const char* in = api->get_input(sid); return in ? in : ""; }
static void report(bool ok, const char* name, const std::string& detail) {
  if (!ok) ++failures;
  std::printf("%s [%s] %s\n", ok ? "PASS" : "FAIL", name, detail.c_str());
}
static std::string prop(const char* n) { char b[8192] = {0}; api->get_property(sid, n, b, sizeof b); return b; }
// 首选整句：词块树各块的文字（模型改写后的整句在树上）。
static std::string sentence() {
  std::string t = prop("nova_tree"), o; size_t p = 0;
  while (p < t.size()) {
    size_t e = t.find('\n', p); if (e == std::string::npos) e = t.size();
    std::string l = t.substr(p, e - p); p = e + 1;
    std::string f[6]; int n = 0; size_t q = 0;
    while (n < 6) { size_t r = l.find('\t', q); f[n++] = l.substr(q, r == std::string::npos ? std::string::npos : r - q); if (r == std::string::npos) break; q = r + 1; }
    o += f[4].substr(0, f[4].find('\x1f'));
  }
  return o;
}
static void reset(const char* layout, const char* keymap) {
  api->clear_composition(sid);
  api->set_option(sid, "zrm", False); api->set_option(sid, "quanpin", False);
  api->set_property(sid, "nova_layout", layout);
  api->set_property(sid, "nova_layout_dir", (S + "/plugins/" + layout + "/").c_str());
  api->set_property(sid, "nova_keymap_dirs", keymap);
  api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
  api->set_property(sid, "nova_lm_reset", "1");
}
static void check(const char* name, const char* keymap, const char* typed, const char* want_input, const char* want_first) {
  reset("flypy", keymap);
  for (const char* s = typed; *s; ++s) key((unsigned char)*s);
  const char* in = api->get_input(sid);
  std::string input = in ? in : "", first = sentence();
  bool ok = input == want_input && (!*want_first || first == want_first);
  if (!ok) ++failures;
  std::printf("%s [%s] %s -> input=%s first=%s (want %s %s)\n", ok ? "PASS" : "FAIL", name, typed,
              input.c_str(), first.c_str(), want_input, want_first);
}
int main(int argc, char** argv) {
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, tr);
  tr.shared_data_dir = argv[1]; tr.user_data_dir = argv[2]; tr.log_dir = argv[3];
  tr.distribution_code_name = "Squirrel"; tr.distribution_name = "Nova"; tr.distribution_version = "1.0.6";
  tr.app_name = "rime.spmixed";
  api->setup(&tr); api->initialize(&tr); api->join_maintenance_thread();
  S = argv[1]; const char* km = argv[4]; const char* hooks = argc > 5 ? argv[5] : "";
  sid = api->create_session(); api->select_schema(sid, "nova");
  for (int i = 0; i < 60 && prop("nova_lm_ready") != "1"; ++i) {
    key('a'); std::this_thread::sleep_for(std::chrono::milliseconds(50)); key(0xff08);
  }
  // 小鹤：md=mai yz=you nl=niang ty=tun th=tang yb=yin qk=qing hc=hao；单键是声母 + V。
  check("wm", km, "wm", "wVmV", "我们");
  check("avwm_pure", km, "avwm", "aVvVwVmV", "按照我们");
  check("qkwm_syllable_kept", km, "qkwm", "qywVmV", "请我们");
  check("tjtcyx", km, "tjtcyx", "tjtkyVxV", "探讨一下");
  check("pyb", km, "pyb", "pVyn", "");
  check("pybma", km, "pybma", "pVynma", "拼音码");
  check("hc_whole", km, "hc", "hk", "好");
  check("wmhc_tail_initial", km, "wmhc", "wVmhcV", "");
  check("wthcma", km, "wthcma", "wVthcVma", "");
  check("wmdepyznli", km, "wmdepyznli", "wVmleVpVybndiV", "");
  // 末尾单独一个键当简拼，进整句（小鹤 dc=dao，hc=hao，zz=zou）；单打一个键仍是没打完的音节。
  check("tail_initial_le", km, "tadcl", "tadklV", "他到了");
  check("tail_initial_ma", km, "nimfhcm", "nimfhkmV", "你们好吗");
  check("tail_initial_ba", km, "zzb", "zbbV", "走吧");
  check("tail_single_key_partial", km, "l", "l", "");
  check("off_tail_partial", "", "tadcl", "tadkl", "");
  check("full_shuangpin", km, "wodepgyz", "wodepgyb", "我的朋友");
  // 末尾单键简拼的身份由切分层标（nova_qp_tail）：退格回到同一个输入，结果和直接打一样。
  {
    reset("flypy", km); type("tadcle"); key(0xff08);
    std::string input = input_now(), first = sentence();
    report(input == "tadklV" && first == "他到了" && prop("nova_qp_tail") == input, "tail_after_backspace",
           "tadcle + BackSpace -> input=" + input + " first=" + first + " nova_qp_tail=" + prop("nova_qp_tail"));
  }
  // 按数字键选字：没有焦点时数字键选面板上待定词块（o 标记）的备选，从左到右连续编号。
  // 末尾单键简拼时按 2，上屏的就是面板上的第 2 个备选（tadcl 只有一块「他到了」，2 是「他到来」：猜的字也能换）。
  auto digit_pick = [&](const char* name, const char* hook_dirs) {
    reset("flypy", km);
    if (*hook_dirs) {
      api->set_property(sid, "nova_hooks", hook_dirs);
      api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
    }
    type("tadcl");
    std::string tree = prop("nova_tree"), first = sentence(), input = input_now();
    std::vector<std::string> alts; int blocks = 0; bool whole = false;
    size_t p = 0;
    while (p < tree.size()) {
      size_t e = tree.find('\n', p); if (e == std::string::npos) e = tree.size();
      std::string l = tree.substr(p, e - p); p = e + 1;
      std::vector<std::string> f; size_t q = 0;
      while (true) { size_t r = l.find('\t', q); f.push_back(l.substr(q, r == std::string::npos ? std::string::npos : r - q)); if (r == std::string::npos) break; q = r + 1; }
      if (f.size() < 5) continue;
      ++blocks;
      if (f[0].find('o') == std::string::npos) continue;
      whole = f[1] == "0" && f[2] == std::to_string(input.size());
      for (size_t i = 5; i < f.size(); ++i) alts.push_back(f[i].substr(0, f[i].find('\x1f')));
    }
    std::string want = alts.size() >= 2 ? alts[1] : "";
    committed.clear(); key('2');
    report(first == "他到了" && blocks == 1 && whole && !want.empty() && committed == want && input_now().empty(), name,
           "tadcl first=" + first + " panel 2=" + want + " press 2 -> committed=" + committed);
    api->set_property(sid, "nova_hooks", "");
  };
  digit_pick("tail_digit_pick", "");
  // 和市场增强钩子一起装（双拼简拼、最后一个词常显备选等）：末尾单键简拼照样出字、能选。
  if (*hooks) digit_pick("tail_digit_pick_with_market_hooks", hooks);
  // 混输 + 市场增强钩子：输入串和首选整句（含辅助码筛字）与不装钩子时一样。
  if (*hooks) {
    for (const char* typed : {"gvAX", "gvdhMD", "gv`ax", "wmJ", "tadcl", "nimfhcm", "zzb", "avwm", "qkwm", "tjtcyx",
                              "pybma", "wodepgyz", "h'd", "qk'w'm"}) {
      reset("flypy", km); type(typed);
      std::string in0 = input_now(), s0 = sentence();
      reset("flypy", km);
      api->set_property(sid, "nova_hooks", hooks);
      api->set_property(sid, "nova_plugins_gen", std::to_string(++gen).c_str());
      type(typed);
      std::string in1 = input_now(), s1 = sentence();
      api->set_property(sid, "nova_hooks", "");
      report(in0 == in1 && s0 == s1, "market_hooks_parity",
             std::string(typed) + " -> " + in1 + " " + s1 + " (without hooks " + in0 + " " + s0 + ")");
    }
  }
  check("off_full_shuangpin", "", "wodepgyz", "wodepgyb", "我的朋友");
  check("aux_after_syllable", km, "wmJ", "wmJ", "");
  // 用户自己打的分隔符 '：紧挨着它的单独一个键当声母。小鹤 hd 是 hai（自然码 hl），h'd 是 h + d；分隔符只在打的地方切。
  check("apostrophe_split", km, "h'd", "hVdV", "");
  check("apostrophe_kept_pair", km, "hd", "hl", "");
  check("apostrophe_after_syllable", km, "qk'w'm", "qywVmV", "请我们");
  // 不开插件：和没装一样，不切简拼。
  check("off_wm", "", "wm", "wm", "");
  check("off_avwm", "", "avwm", "avzm", "");
  api->destroy_session(sid); api->finalize();
  if (failures) { std::printf("FAILED %d\n", failures); return 1; }
  std::printf("ALL sp-mixed example checks PASSED\n");
  return 0;
}
EOF
clang++ -std=c++17 -O2 "$T/t.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/t"
PLUGINS_REPO="${NOVA_PLUGINS_DIR:-$ROOT/../nova-plugins/plugins}"
HOOKS=""
for id in idle-reveal abbrev-memory sp-jianpin sp-typo-adjacent sp-typo-swap last-word-alts; do
  [ -f "$PLUGINS_REPO/$id/hook.lua" ] && HOOKS+="$PLUGINS_REPO/$id/"$'\n'
done
[ -n "$HOOKS" ] || echo "（没找到 nova-plugins 仓库，跳过和市场钩子一起装的检查）"
(cd "$APP/Contents/MacOS" && "$T/t" "$T/shared" "$T/user" "$T/log" "$T/keymap" "$HOOKS")

# 完整双拼零打扰：插件开 / 关逐键对拍（keylat 的 cand 输出：preedit、候选、词块树）。
# 只比已打偶数个键的状态（kidx 从 0 数，奇数 kidx 就是偶数个键）；奇数个键时末键按简拼，和不开时本来就不同，只查前面的字不动。
# 句子用 scripts/bench/keylat-rows.tsv；小鹤那份把自然码两键换成小鹤两键。
clang++ -std=c++17 -O2 "$ROOT/scripts/bench/keylat.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/keylat"
python3 - "$ROOT/scripts/bench/keylat-rows.tsv" "$SS/plugins" "$T/flypy.tsv" <<'PY2'
import sys, os
src, plugins, out = sys.argv[1:]
def table(name):
    d = {}
    for line in open(os.path.join(plugins, name, "keys.tsv"), encoding="utf-8"):
        k, syl = line.rstrip("\n").split("\t"); d.setdefault(k, syl)
    return d
zrm = table("zrm"); flypy = {}
for k, syl in table("flypy").items(): flypy.setdefault(syl, k)
rows = [l.rstrip("\n").split("\t") for l in open(src, encoding="utf-8")]
iz = rows[0].index("zrm")
with open(out, "w", encoding="utf-8") as f:
    f.write("\t".join(rows[0]) + "\n")
    for r in rows[1:]:
        code = r[iz]; keys = [flypy.get(zrm.get(code[i:i + 2], ""), "") for i in range(0, len(code), 2)]
        if all(keys) and len(code) % 2 == 0:
            r[iz] = "".join(keys); f.write("\t".join(r) + "\n")
PY2
fail=0
for layout in zrm flypy; do
  if [ "$layout" = zrm ]; then rows="$ROOT/scripts/bench/keylat-rows.tsv"; props="nova_layout=zrm"; opts="zrm"
  else rows="$T/flypy.tsv"; props="nova_layout=flypy;nova_layout_dir=$SS/plugins/flypy/"; opts=""; fi
  modes="off on"; [ -n "$HOOKS" ] && modes="off on hooks"
  for mode in $modes; do
    mkdir -p "$T/u-$layout-$mode"
    p="$props"; [ $mode != off ] && p="$p;nova_keymap_dirs=$T/keymap"
    [ $mode = hooks ] && p="$p;nova_hooks=$HOOKS;nova_plugins_gen=2"
    (cd "$APP/Contents/MacOS" && KEYLAT_OPTIONS="$opts" KEYLAT_PROPS="$p" "$T/keylat" "$T/shared" "$T/u-$layout-$mode" \
      "$rows" "$N" 0 clear "$T/o-$layout-$mode.tsv" "$T/c-$layout-$mode.tsv" 2>"$T/e-$layout-$mode.log") \
      || { cat "$T/e-$layout-$mode.log"; exit 1; }
  done
  python3 - "$T/c-$layout-off.tsv" "$T/c-$layout-on.tsv" "$layout" "$N" <<'PYCMP' || fail=1
import re, sys
off_path, on_path, layout, n = sys.argv[1:]
def load(path):
    d, cur = {}, None
    for line in open(path, encoding="utf-8"):
        line = line.rstrip("\n"); f = line.split("\t")
        if len(f) >= 2 and f[0].isdigit() and f[1].isdigit():
            cur = (f[0], int(f[1])); d[cur] = line
        elif cur:
            d[cur] += "\n" + line
    return d
def blocks(rec):
    out = []
    for line in rec.split("|", 1)[1].split("\n") if "|" in rec else []:
        f = line.split("\t")
        if len(f) >= 5 and f[1].isdigit():
            out.append(f[4].split("\x1f")[0])
    return out
off, on = load(off_path), load(on_path)
even = sorted(k for k in off if k[1] % 2 == 1)
# 逐字节比，块标记里的稳定计数、合并人名的标记也算：猜的字只给那一步看，下一键接着用猜字之前的树。
bad = [k for k in even if off[k] != on.get(k, "")]
# 奇数个键（混输猜字）：最后一个词之前的字和上一步一样，只有最后一个词和猜的字会变。
moved, odd = [], 0
for (rid, k), rec in on.items():
    if k % 2 == 1 or k == 0 or (rid, k - 1) not in on:
        continue
    prev = blocks(on[(rid, k - 1)])
    if not prev:
        continue
    odd += 1
    if not "".join(blocks(rec)).startswith("".join(prev[:-1])):
        moved.append((rid, k, "".join(prev), "".join(blocks(rec))))
ok = len(even) > 100 and not bad and not moved
print(("PASS" if not bad and len(even) > 100 else "FAIL") + f" [full_shuangpin_{layout}]: {n} rows, {len(even) - len(bad)}/{len(even)} "
      f"complete-shuangpin states byte-identical with the plugin on and off")
for k in bad[:3]:
    print("  off:", off[k][:240]); print("  on: ", on[k][:240])
print(("PASS" if not moved else "FAIL") + f" [tail_guess_keeps_earlier_words_{layout}]: {odd - len(moved)}/{odd} odd-key states keep the words before the last one")
for m in moved[:3]:
    print("  ", m)
sys.exit(0 if ok else 1)
PYCMP
  [ -n "$HOOKS" ] || continue
  python3 - "$T/c-$layout-on.tsv" "$T/c-$layout-hooks.tsv" "$T/e-$layout-hooks.log" "$layout" <<'PYHOOKS' || fail=1
import sys
on_path, hooks_path, err_path, layout = sys.argv[1:]
def load(path):
    d, cur = {}, None
    for line in open(path, encoding="utf-8"):
        line = line.rstrip("\n"); f = line.split("\t")
        if len(f) >= 2 and f[0].isdigit() and f[1].isdigit():
            cur = (f[0], int(f[1])); d[cur] = line
        elif cur:
            d[cur] += "\n" + line
    return d
# 每一键看到的：preedit、首选，和词块（起止、字）；钩子挂的备选不算。
def seen(rec):
    head, _, tree = rec.partition("|")
    f = head.split("\t")
    blocks = []
    for line in tree.split("\n"):
        g = line.split("\t")
        if len(g) >= 5 and g[1].isdigit():
            blocks.append((g[1], g[2], g[4].split("\x1f")[0]))
    return (f[2] if len(f) > 2 else "", f[3] if len(f) > 3 else "", tuple(blocks))
on, hooks = load(on_path), load(hooks_path)
bad = [k for k in on if seen(on[k]) != seen(hooks.get(k, ""))]
errors = [l.strip() for l in open(err_path, encoding="utf-8", errors="replace") if "nova_hooks" in l]
# 钩子确实装上了：总有一些键多挂了备选（不然这项比较什么都没测）。
loaded = sum(1 for k in on if on[k] != hooks.get(k, ""))
ok = not bad and not errors and len(on) > 100 and loaded > 0
print(("PASS" if ok else "FAIL")
      + f" [market_hooks_keys_{layout}]: {len(on) - len(bad)}/{len(on)} keystrokes show the same preedit, first sentence and blocks "
        f"with all market hooks loaded ({loaded} keystrokes got extra alternates); hook errors: {len(errors)}")
for k in bad[:3]:
    print("  on:   ", seen(on[k])); print("  hooks:", seen(hooks.get(k, "")))
for e in errors[:3]:
    print("  ", e[:200])
sys.exit(0 if ok else 1)
PYHOOKS
done
[ $fail = 0 ] && echo "ALL sp-mixed checks PASSED" || { echo "sp-mixed FAILED"; exit 1; }
