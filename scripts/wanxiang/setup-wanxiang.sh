#!/bin/bash
# 下载万象词库，转换成 Nova 的格式，放在缓存目录里，供 scripts/build-nova.sh 打进 app。
#
# - 词库：rime-wanxiang 的 zrm-fuzhu 版（自然码辅助码），用 wx2nova.py 转成 nova_wx.dict.yaml
#   和简拼表 nova_wx_jp.dict.yaml（全拼的简拼用，主词典引入它）
# - 换辅助码用的数据（aux/）：不带辅助码的词条表 nova_wx.base.txt，和每种辅助码一张「字 → 辅助码」表
#   （nova_aux_<方案>.txt，scripts/build-nova.sh 放进内置的辅助码插件 plugins/aux-<方案>/codes.tsv）。
#   用户在设置里换辅助码时，app 用它们在本机重新生成词库（见 aux_tables.py、sources/NovaAuxGen.swift）。
#   自然码、小鹤、墨奇用 v18.1.8；汉心、虎码、五笔、首右、首右+、万象是后来加的，用 v18.2.1。
#   v18.2.1 各版的词条表彼此一样，但和 v18.1.8 不同；辅助码表只跟字有关，自然码的两版逐字相同，
#   所以词条表仍按 v18.1.8 自然码版生成，新加的辅助码表直接取 v18.2.1。
# 来源：https://github.com/amzxyz/rime-wanxiang（CC-BY-4.0）
# 万象语法模型（.gram）不用：它只让整句多对约 0.6%，却要 420MB。
#
# 下载的文件缓存在 .scratch/wanxiang，已经存在就不再下载。要更新，删掉缓存再跑一次。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CACHE="${NOVA_WANXIANG_CACHE:-$ROOT/.scratch/wanxiang}"
DICT_TAG="v18.1.8"
AUX_TAG="v18.2.1"
NEW_AUX="hanxin tiger wubi shouyou shyplus wx"
ZIP="rime-wanxiang-zrm-fuzhu.zip"
TABLES="zi.pro jichu.pro cuoyin.pro duoyin.pro diming.pro mingren.pro yiren.pro"

mkdir -p "$CACHE"
if [ ! -f "$CACHE/$ZIP" ]; then
  gh release download "$DICT_TAG" -R amzxyz/rime-wanxiang -p "$ZIP" -D "$CACHE"
fi

rm -rf "$CACHE/zrm"
unzip -q "$CACHE/$ZIP" -d "$CACHE/zrm"
# shellcheck disable=SC2086
python3 -I "$ROOT/scripts/wanxiang/wx2nova.py" "$CACHE/zrm/dicts" "$CACHE/nova_wx.dict.yaml" nova_wx $TABLES

# 换辅助码用的数据。词条表只按自然码版（DICT_TAG）生成；新加的辅助码用 AUX_TAG，原因见开头。
for aux in flypy moqi $NEW_AUX; do
  tag=$DICT_TAG
  case " $NEW_AUX " in *" $aux "*) tag=$AUX_TAG ;; esac
  if [ ! -f "$CACHE/$aux-dl/rime-wanxiang-$aux-fuzhu.zip" ]; then
    gh release download "$tag" -R amzxyz/rime-wanxiang -p "rime-wanxiang-$aux-fuzhu.zip" -D "$CACHE/$aux-dl"
  fi
  rm -rf "${CACHE:?}/$aux"
  unzip -q "$CACHE/$aux-dl/rime-wanxiang-$aux-fuzhu.zip" -d "$CACHE/$aux"
done
mkdir -p "$CACHE/aux"
# shellcheck disable=SC2086
python3 -I -B "$ROOT/scripts/wanxiang/aux_tables.py" base "$CACHE/zrm/dicts" "$CACHE/aux/nova_wx.base.txt" $TABLES
for aux in zrm flypy moqi $NEW_AUX; do
  # shellcheck disable=SC2086
  python3 -I -B "$ROOT/scripts/wanxiang/aux_tables.py" aux "$CACHE/$aux/dicts" "$CACHE/aux/nova_aux_$aux.txt" $TABLES
done

echo "已生成 ${CACHE}/nova_wx.dict.yaml、nova_wx_jp.dict.yaml。接着运行 scripts/build-nova.sh。"
