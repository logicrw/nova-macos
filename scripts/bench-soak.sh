#!/bin/bash
# 长时间使用（「开机久了变慢」）的浸泡测试：同一个 librime 进程里连续打 N 句（默认 3000），空格上屏，不重置模型、
# 不注入上文，上文和个人记忆随上屏增长。每 W 句（默认 250）报一次每键延迟（整键 / 模型）和进程内存。
# 用法：bash scripts/bench-soak.sh [行数=3000] [窗口=250] [键间隔ms=0]
# 使用 build-release 的 SharedSupport 与独立临时用户目录，不碰 ~/Library/NovaSquirrel，退出即清理。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build-release/Build/Products/Release/Squirrel.app"
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
ROWS="${1:-3000}"; WIN="${2:-250}"; INTER="${3:-0}"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-soak); trap 'rm -rf "$T"' EXIT
clang++ -std=c++17 -O2 "$ROOT/scripts/bench/keylat.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/keylat"
mkdir -p "$T/user"
{ echo "patch:"; echo "  nova_lm/debug: true"; } > "$T/user/nova.custom.yaml"
KEYLAT_SOAK=1 "$T/keylat" "$SS" "$T/user" "$ROOT/scripts/bench/keylat-rows.tsv" "$ROWS" "$INTER" space "$T/out.tsv" 2> "$T/err.log" \
  || { cat "$T/err.log"; exit 1; }
ls -la "$T/user" "$T/user/nova_lm" 2>/dev/null | grep -v "^total" | awk '{print "file", $5, $9}' | grep -v " \.$\| \.\.$" || true
python3 - "$T/out.tsv" "$WIN" <<'PY'
import sys
rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1])][1:]
end = [l.rstrip("\n").split("\t") for l in open(sys.argv[1] + ".end")][1:]
win = int(sys.argv[2])
mem = {int(r[0]): float(r[4]) for r in end}
endms = {int(r[0]): float(r[2]) for r in end}
by = {}
for r in rows:
    w = (int(r[0]) - 1) // win
    tot = sum(float(x) for x in r[3:7]); lm = float(r[7])
    by.setdefault(w, ([], [], []))[0].append(tot)
    if lm >= 0: by[w][1].append(lm)
for row, e in endms.items(): by.setdefault((row - 1) // win, ([], [], []))[2].append(e)
def q(a, p):
    a = sorted(a); return a[min(len(a) - 1, int(p * len(a)))] if a else float("nan")
print("rows        keys  key_p50  key_p95  lm_p50  lm_p95  space_p50  mem_MB")
for w in sorted(by):
    t, l, e = by[w]; last = min((w + 1) * win, max(mem))
    print(f"{w*win+1:5d}-{last:<5d} {len(t):5d} {q(t,.5):8.2f} {q(t,.95):8.2f} {q(l,.5):7.2f} {q(l,.95):7.2f} {q(e,.5):10.2f} {mem.get(last, 0):7.1f}")
PY
