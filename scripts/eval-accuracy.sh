#!/bin/bash
# 整句准确率：用当前构建（build-release）逐键回放 nova-eval 的一个分集，取最后一键的首选整句，
# 用 nova-eval 的打分脚本计分。不碰 ~/Library/NovaSquirrel，独立临时用户目录，退出即清理。
# 每句打完清空不上屏（上屏会更新个人实体记忆，影响后面的句子），各句相互独立。
# 用法：bash scripts/eval-accuracy.sh <model.gguf|default> [分集=eval1] [结果输出 tsv]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EVAL="${NOVA_EVAL_DIR:-$ROOT/../nova-eval}"
APP="${NOVA_APP:-$ROOT/build-release/Build/Products/Release/Squirrel.app}"  # NOVA_APP：换一份构建对比
FW="$APP/Contents/Frameworks"; SS="$APP/Contents/SharedSupport"
MODEL="${1:-default}"; SPLIT="${2:-eval1}"; OUT="${3:-}"
[ -d "$SS/build" ] || { echo "缺少构建产物，请先运行 scripts/build-nova.sh"; exit 1; }
T=$(mktemp -d -t nova-evalacc); trap 'rm -rf "$T"' EXIT
clang++ -std=c++17 -O2 "$ROOT/scripts/bench/keylat.cc" -I"$ROOT" -L"$FW" -lrime.1 -Wl,-rpath,"$FW" -o "$T/keylat"
DATA="${NOVA_EVAL_DATA:-$EVAL/data/nova-eval.tsv}"  # NOVA_EVAL_DATA：换一份评测数据
python3 - "$DATA" "$SPLIT" "$T/rows.tsv" <<'PY'
import csv, sys
src, split, dst = sys.argv[1:]
with open(src, encoding="utf-8", newline="") as f, open(dst, "w", encoding="utf-8", newline="") as g:
    r = csv.reader(f, delimiter="\t", quoting=csv.QUOTE_NONE); w = csv.writer(g, delimiter="\t", lineterminator="\n", quoting=csv.QUOTE_NONE, escapechar="\\")
    h = next(r); w.writerow(h); n = 0
    for row in r:
        if row[h.index("split")] == split: w.writerow(row); n += 1
print(f"{split}: {n} 句", file=sys.stderr)
PY
mkdir -p "$T/user"
{ echo "patch:"; echo "  nova_lm/debug: true"
  [ "$MODEL" != "default" ] && echo "  nova_lm/model: \"$(cd "$(dirname "$MODEL")" && pwd)/$(basename "$MODEL")\""
  # NOVA_EVAL_PATCH：额外的 nova.custom.yaml 补丁行，用分号分隔，例如 "nova_lm/context: 180"
  IFS=';' read -ra extra <<< "${NOVA_EVAL_PATCH:-}"; for kv in "${extra[@]}"; do [ -n "$kv" ] && echo "  $kv"; done; true; } > "$T/user/nova.custom.yaml"
"$T/keylat" "$SS" "$T/user" "$T/rows.tsv" "${NOVA_EVAL_MAX:-100000}" "${NOVA_EVAL_INTER_MS:-0}" clear "$T/lat.tsv" "$T/cand.tsv" 2> "$T/err.log" \
  || { cat "$T/err.log"; exit 1; }
# 每句取最后一键的首选整句
python3 - "$T/cand.tsv" "$T/pred.tsv" <<'PY'
import sys
last = {}
for line in open(sys.argv[1], encoding="utf-8"):
    f = line.rstrip("\n").split("\t")
    # the tree dump after the candidates spans several lines; only "id<TAB>key<TAB>..." lines are key records
    if len(f) < 4 or not f[0].isdigit() or not f[1].isdigit(): continue
    sid, k = f[0], int(f[1])
    if sid not in last or k >= last[sid][0]: last[sid] = (k, f[3])
with open(sys.argv[2], "w", encoding="utf-8") as g:
    for sid, (_, text) in last.items(): g.write(f"{sid}\t{text}\n")
PY
[ -n "$OUT" ] && cp "$T/pred.tsv" "$OUT"
echo "model=$MODEL split=$SPLIT"
(cd "$EVAL" && python3 -m nova_eval.score "$T/pred.tsv" --data "$T/rows.tsv")
