#!/bin/bash
# 红线 2 在通用 BPE 主模型（Nova-1 Large / Ultra）上的回放：bpe_v3 整句结果在句末不受「句末真词保护」限制，
# 但打到一半时仍须是「把」+gvdh -> 归档、+gvdhannqfhzlvemeyige -> 归档按钮放在这么一个，
# 右文到位 +gvdhrfkj -> 鬼当人看，真词对真词 「这个方案」+tlih -> 太长。
# 用法：bash scripts/test-bpe-tail.sh <model.gguf> [...]（模型文件不入库，没给就跳过）
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -gt 0 ] || { echo "跳过：没给模型文件"; exit 0; }
fail=0
for m in "$@"; do
  out=$(mktemp)
  NOVA_EVAL_DATA="$ROOT/scripts/bench/tail-cases.tsv" bash "$ROOT/scripts/eval-accuracy.sh" "$m" t "$out" >/dev/null 2>&1
  while IFS=$'\t' read -r id _ _ want _ _ _; do
    [ "$id" = id ] && continue
    got=$(awk -F'\t' -v i="$id" '$1==i{print $2}' "$out")
    if [ "$got" = "$want" ]; then echo "PASS [$(basename "$(dirname "$m")")/$id]: $got"; else echo "FAIL [$(basename "$(dirname "$m")")/$id]: 要 $want，得到 $got"; fail=1; fi
  done < "$ROOT/scripts/bench/tail-cases.tsv"
  rm -f "$out"
done
exit $fail
