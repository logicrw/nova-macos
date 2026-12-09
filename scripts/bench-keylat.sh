#!/bin/bash
# 逐键延迟基准：对真实 librime + nova-lm 逐键 process_key，计时宿主每键要等的时间
# （process_key + get_commit + get_status + get_context，同 SquirrelInputController.rimeUpdate）。
# KEYLAT_SPIN=1：键间忙等而非 sleep（排除 CPU 降频），两种都报更能说明问题。
# 用法：bash scripts/bench-keylat.sh [model.gguf|default] [行数=60] [键间隔ms=50]
# 使用 build-release 的 SharedSupport 与独立临时用户目录，不碰 ~/Library/NovaSquirrel，退出即清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build-release/Build/Products/Release/Squirrel.app"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
MODEL="${1:-default}"; ROWS="${2:-60}"; INTER="${3:-50}"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-keylat); trap 'rm -rf "$T"' EXIT
clang++ -std=c++17 -O2 "$ROOT/scripts/bench/keylat.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/keylat"
mkdir -p "$T/user"
{ echo "patch:"; echo "  nova_lm/debug: true"
  [ "$MODEL" != "default" ] && echo "  nova_lm/model: \"$(cd "$(dirname "$MODEL")" && pwd)/$(basename "$MODEL")\""
  IFS=';' read -ra extra <<< "${NOVA_BENCH_PATCH:-}"; for kv in "${extra[@]}"; do [ -n "$kv" ] && echo "  $kv"; done; true; } > "$T/user/nova.custom.yaml"
"$T/keylat" "$SS" "$T/user" "$ROOT/scripts/bench/keylat-rows.tsv" "$ROWS" "$INTER" commit "$T/out.tsv" 2> "$T/err.log" \
  || { cat "$T/err.log"; exit 1; }
python3 - "$T/out.tsv" "$MODEL" <<'PY'
import sys, statistics as st
rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1])][1:]
tot = sorted(float(r[3]) + float(r[4]) + float(r[5]) + float(r[6]) for r in rows)
lm = sorted(float(r[7]) for r in rows if r[7] not in ("", "-"))
def q(p): return tot[min(len(tot) - 1, int(p * len(tot)))]
over = sum(1 for x in tot if x > 5.0)
print(f"model={sys.argv[2]} keys={len(tot)} p50={q(.5):.2f}ms p95={q(.95):.2f}ms p99={q(.99):.2f}ms "
      f"max={tot[-1]:.2f}ms mean={st.mean(tot):.2f}ms >5ms={over} ({over / len(tot):.1%})"
      + (f" lm_p50={lm[len(lm)//2]:.2f}ms lm_p95={lm[int(.95*len(lm))]:.2f}ms" if lm else ""))
PY
