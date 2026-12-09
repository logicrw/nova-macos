#!/bin/bash
# 双拼方案（自然码、小鹤、微软、搜狗、拼音加加、全拼，以及什么都不设）的逐键金标准：
#   bash scripts/test-layout-golden.sh capture <目录>   在当前代码上录下来
#   bash scripts/test-layout-golden.sh compare <目录>   和录下的逐行比较（重构不得改变任何一行）
# 每键记 input、preedit、候选、词块树和 nova_qp_* 属性，每句末尾 ←←← 退格 空格并记上屏。
# GOLDEN_ROWS=行数（默认 60）。Lua 用工作区的 nova-schema/lua。不碰 ~/Library/NovaSquirrel，独立临时目录，退出即清理。
set -euo pipefail
MODE="$1"; DIR="$2"; N="${GOLDEN_ROWS:-60}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build-release/Build/Products/Release/Squirrel.app"; FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
MARKET="${NOVA_PLUGINS_DIR:-$ROOT/../nova-plugins/plugins}"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-golden); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/shared" "$DIR"
for item in "$SS"/*; do b=$(basename "$item"); if [ "$b" = lua ]; then ln -s "$ROOT/nova-schema/lua" "$T/shared/lua"; else ln -s "$item" "$T/shared/$b"; fi; done
python3 "$ROOT/scripts/layout-golden/rows.py" "$ROOT/scripts/bench/keylat-rows.tsv" "$N" "$SS/plugins" "$MARKET" "$T/rows"
clang++ -std=c++17 -O2 "$ROOT/scripts/layout-golden/probe.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/probe"
rc=0
for spec in none:zrm: zrm:zrm: flypy:flypy:"$SS/plugins/flypy/" mspy:mspy:"$SS/plugins/mspy/" sogou:sogou:"$SS/plugins/sogou/" pyjj:pyjj:"$MARKET/pyjj/" quanpin:quanpin:; do
  IFS=: read -r layout rowsname dir <<< "$spec"
  mkdir -p "$T/u-$layout" "$T/l-$layout"
  (cd "$APP/Contents/MacOS" && "$T/probe" "$T/shared" "$T/u-$layout" "$T/l-$layout" "$layout" "$dir" "$T/rows/$rowsname.txt" 2>/dev/null) > "$T/$layout.out"
  lines=$(wc -l < "$T/$layout.out" | tr -d ' ')
  raw=$(grep -c $'\traw=[a-z;]' "$T/$layout.out" || true)
  if [ "$MODE" = capture ]; then
    cp "$T/$layout.out" "$DIR/$layout.out"
    echo "captured $layout: $lines lines (nova_qp_raw set on $raw)"
  else
    if cmp -s "$T/$layout.out" "$DIR/$layout.out"; then echo "PASS [$layout]: $lines lines identical"
    else
      echo "FAIL [$layout]: $(diff "$DIR/$layout.out" "$T/$layout.out" | grep -c '^>') lines differ"
      diff "$DIR/$layout.out" "$T/$layout.out" | head -6 | cut -c1-300; rc=1
    fi
  fi
done
exit $rc
