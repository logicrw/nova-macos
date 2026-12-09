#!/usr/bin/env python3
"""把 eval 行的自然码编码换成各方案的按键：自然码两键 → 音节（plugins/zrm/keys.tsv）→ 该方案的两键（第一个出现的写法）。
全拼直接把音节连起来。用法：rows.py <keylat-rows.tsv> <行数> <SharedSupport/plugins> <market plugins dir> <out dir>"""
import sys, os
src, n, builtin, market, out = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
def table(path):
    pair2syl, syl2pair = {}, {}
    for line in open(path, encoding="utf-8"):
        k, s = line.rstrip("\n").split("\t")
        pair2syl[k] = s
        syl2pair.setdefault(s, k)
    return pair2syl, syl2pair
zrm, _ = table(os.path.join(builtin, "zrm", "keys.tsv"))
rows = [l.rstrip("\n").split("\t") for l in open(src, encoding="utf-8")]
hdr = rows[0]; iz = hdr.index("zrm"); ii = hdr.index("id")
rows = rows[1:n + 1]
layouts = {"zrm": None, "flypy": builtin, "mspy": builtin, "sogou": builtin, "pyjj": market, "quanpin": None}
os.makedirs(out, exist_ok=True)
for lid, base in layouts.items():
    _, s2p = table(os.path.join(base, lid, "keys.tsv")) if base else (None, None)
    with open(os.path.join(out, lid + ".txt"), "w", encoding="utf-8") as f:
        for r in rows:
            sy = [zrm.get(r[iz][i:i + 2]) for i in range(0, len(r[iz]), 2)]
            if None in sy: continue
            if lid == "zrm": keys = r[iz]
            elif lid == "quanpin": keys = "".join(sy)
            else:
                ks = [s2p.get(s) for s in sy]
                if None in ks: continue
                keys = "".join(ks)
            f.write(r[ii] + "\t" + keys + "\n")
