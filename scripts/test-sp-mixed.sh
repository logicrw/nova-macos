#!/bin/bash
# 双拼简拼混输（keymap 插件 sp_mixed: true + lua/nova_quanpin.lua 的滑动切分与纯简拼）实机回放：
#   1. 小鹤双拼下用户规则的例子：切分（引擎里的编码）与首选；
#   2. 插件不开时这些输入和没装插件一样（avwm、wm 照旧是打错键）；
#      插件开时用户打的分隔符 ' 旁边的单键当声母（h'd 是 h + d，hd 仍是一个音节）；
#   3. 完整双拼零打扰：scripts/bench/keylat-rows.tsv 前 N 句（自然码、小鹤）逐键对拍，插件开 / 关的 preedit、候选、词块树完全一样。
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
#include "librime/src/rime_api.h"
static RimeApi* api; static RimeSessionId sid; static int failures = 0, gen = 10;
static std::string S;
static void key(int k) {
  api->process_key(sid, k, 0);
  RIME_STRUCT(RimeCommit, cm);
  if (api->get_commit(sid, &cm)) api->free_commit(&cm);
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
  S = argv[1]; const char* km = argv[4];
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
  check("wmhc_full_first", km, "wmhc", "wVmhc", "");
  check("wthcma", km, "wthcma", "wVthcVma", "");
  check("wmdepyznli", km, "wmdepyznli", "wVmleVpVybndi", "");
  check("full_shuangpin", km, "wodepgyz", "wodepgyb", "我的朋友");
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
(cd "$APP/Contents/MacOS" && "$T/t" "$T/shared" "$T/user" "$T/log" "$T/keymap")

# 完整双拼零打扰：插件开 / 关逐键对拍（keylat 的 cand 输出：preedit、候选、词块树）。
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
  for mode in off on; do
    mkdir -p "$T/u-$layout-$mode"
    p="$props"; [ $mode = on ] && p="$p;nova_keymap_dirs=$T/keymap"
    (cd "$APP/Contents/MacOS" && KEYLAT_OPTIONS="$opts" KEYLAT_PROPS="$p" "$T/keylat" "$T/shared" "$T/u-$layout-$mode" \
      "$rows" "$N" 0 clear "$T/o-$layout-$mode.tsv" "$T/c-$layout-$mode.tsv" 2>"$T/e-$layout-$mode.log") \
      || { cat "$T/e-$layout-$mode.log"; exit 1; }
  done
  lines=$(wc -l < "$T/c-$layout-off.tsv" | tr -d ' ')
  if cmp -s "$T/c-$layout-off.tsv" "$T/c-$layout-on.tsv" && [ "$lines" -gt 100 ]; then
    echo "PASS [full_shuangpin_$layout]: $N rows, $lines lines identical with the plugin on and off"
  else
    echo "FAIL [full_shuangpin_$layout]: $(diff "$T/c-$layout-off.tsv" "$T/c-$layout-on.tsv" | grep -c '^<' || true) lines differ (of $lines)"
    diff "$T/c-$layout-off.tsv" "$T/c-$layout-on.tsv" | head -6 | cut -c1-300
    fail=1
  fi
done
[ $fail = 0 ] && echo "ALL sp-mixed checks PASSED" || { echo "sp-mixed FAILED"; exit 1; }
