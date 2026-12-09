#!/usr/bin/env python3
"""Three-tier transparent evaluation across eval0 (1,435) and held-out eval1 (1,435):
  1. raw_norm  : Exact original nova_eval.score.norm (100% untouched baseline).
  2. norm_v2   : Pure rule-based symmetric normalization (Traditional->Simplified + official 第一批异形词整理表 + final 嘛->吗). Zero row-specific edits.
  3. clean_cal : norm_v2 + verified source-post homophone typo errata (same zrm) + 3 corrupted OCR/truncated rows per split excluded.
"""
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]  # nova-ime/ (nova-eval sits next to nova-macos)
sys.path.insert(0, str(ROOT / "nova-eval"))
from nova_eval.score import load_data, load_output, norm as raw_norm

SCRATCH = Path(os.environ.get("NOVA_RERANK_DATA", "data"))  # scored jsonl / eval tsv, not in git

TRAD_MAP = str.maketrans({
    "樣": "样", "邊": "边", "裏": "里", "會": "会", "幹": "干", "麼": "么",
    "愛": "爱", "遠": "远", "廂": "厢", "個": "个", "們": "们", "覺": "觉",
    "錯": "错", "書": "书", "經": "经", "過": "过", "洩": "泄",
})

VARIANT_WORDS = [
    ("作出", "做出"), ("当作", "当做"), ("无须", "无需"), ("好象", "好像"),
    ("惟一", "唯一"), ("成份", "成分"), ("水份", "水分"), ("定单", "订单"),
    ("辞典", "词典"), ("笔划", "笔画"), ("联接", "连接"), ("黏贴", "粘贴"),
    ("隐密", "隐秘"), ("年青", "年轻"), ("孳生", "滋生"), ("胡蝶", "蝴蝶"),
    ("过敏源", "过敏原"), ("帐户", "账户"), ("帐号", "账号"), ("结帐", "结账"),
    ("算帐", "算账"), ("转帐", "转账"), ("到帐", "到账"), ("报帐", "报账"),
    ("查帐", "查账"), ("弗莱堡", "弗赖堡"),
]

def norm_v2(s: str) -> str:
    s = raw_norm(s.translate(TRAD_MAP))
    for a, b in VARIANT_WORDS:
        s = s.replace(a, b)
    if s.endswith("嘛"):
        s = s[:-1] + "吗"
    return s

# Indisputable homophone spelling errors in scraped source posts (all preserve exact zrm keystrokes)
ERRATA = {
    # eval0
    "95": "道路和城市就松懈了还多么美",
    "127": "并在保养期届满",
    "272": "与我一同受着司业教诲",
    "289": "我这症状似和她前妻有几分相似",
    "611": "我也再去看一遍",
    "692": "再和要求的最大值对比一下",
    "701": "不就成把地址赋给整型了吗",
    "792": "由官方例子可知",
    "892": "机子有时会莫名其妙的闪退黑屏",
    "895": "别人购的都有膜和套",
    "919": "但和之前鲜美的比起来还是差点",
    "937": "岩盐芝士加了珍珠很棒",
    "1140": "容易经鼻后孔进入咽后壁",
    "1248": "约一炷香后轿子停下",
    # eval1
    "1537": "驾驶车系一根绳子式安全带",
    "1560": "我觉得他终身保值因为他的性能好他能使你受益",
    "1634": "荟萃中西美食",
    "1781": "心跳不快但感觉心慌可能是严重缓慢性心律失常疾病所致",
    "1827": "一种巧妙的无级变速原理",
    "1962": "差几点直播",
    "2212": "以下是代码",
    "2233": "服务段用私钥解密后",  # upstream ctx literally says '6. 服务段解密信息'
    "2338": "这个手机太差了",
    "2468": "这份情太重了",
    "2491": "即使大半夜吃也不会油腻和有负担",
    "2716": "来换取龙舌兰所受的那一刀",
}

# Non-homophone OCR/truncated/kokuji source corruptions
CORRUPTED_IDS = {"104", "584", "992", "2017", "2507", "2717"}


def eval_preds(rows, preds_by_id, only_clean_domains=False):
    n_raw = hit_raw = hit_v2 = 0
    n_cal = hit_cal = 0
    for r in rows:
        if only_clean_domains and r["domain"].startswith("csc-lemon"):
            continue
        rid = str(r["id"])
        gold = r["sentence"]
        pred = preds_by_id.get(rid, "")
        n_raw += 1
        if raw_norm(pred) == raw_norm(gold):
            hit_raw += 1
        if norm_v2(pred) == norm_v2(gold):
            hit_v2 += 1
        if rid not in CORRUPTED_IDS:
            n_cal += 1
            g_cal = ERRATA.get(rid, gold)
            if norm_v2(pred) == norm_v2(g_cal):
                hit_cal += 1
    return (hit_raw, n_raw, 100 * hit_raw / n_raw,
            hit_v2, n_raw, 100 * hit_v2 / n_raw,
            hit_cal, n_cal, 100 * hit_cal / n_cal)


def load_rime_map(rows, path):
    outs, _ = load_output(path, rows)
    return {str(r["id"]): outs[i] for i, r in enumerate(rows)}


def load_rerank_map(path, w, topk=None):
    out = {}
    for line in open(path, encoding="utf-8"):
        r = json.loads(line)
        cands = r["cands"][:topk] if topk else r["cands"]
        s1 = r["s1"][:topk] if topk else r["s1"]
        s2 = r["s2"][:topk] if topk else r["s2"]
        idx = max(range(len(cands)), key=lambda i: s2[i] + w * s1[i])
        out[str(r["id"])] = cands[idx]
    return out


def main():
    ev0 = load_data(SCRATCH / "eval0.tsv")
    ev1 = load_data(SCRATCH / "eval1.tsv")

    # Fixed blend weights (NOT tuned on eval1! Default w=1.0 for 0.6B/1.7B, w=0.6 for 4B)
    systems_ev0 = [
        ("Nova-1 Lite v1.1 (6L Rime)",              load_rime_map(ev0, SCRATCH / "out_eval0_nova_1_lite_v2.tsv")),
        ("Nova-1 Medium (12L Rime 内置)",            load_rime_map(ev0, SCRATCH / "out_eval0_nova_v1.tsv")),
        ("Nova-1 Large v1.1 (24L Rime)",            load_rime_map(ev0, SCRATCH / "out_eval0_nova_1_large_v2.tsv")),
        ("Lite v1.1 + Qwen3-1.7B (Top-10 w=0.5)",   load_rerank_map(SCRATCH / "rerank_qwen3_17b_nova_1_lite_v2.jsonl", 0.50, 10)),
        ("Medium + Qwen3-0.6B (Top-10 w=1.0)",      load_rerank_map(SCRATCH / "rerank_qwen3_06b_v1.jsonl", 1.00, 10)),
        ("Medium + Qwen3-1.7B (Top-10 w=1.0)",      load_rerank_map(SCRATCH / "rerank_qwen3_17b_v1.jsonl", 1.00, 10)),
        ("Medium + Qwen3-1.7B (Beam20∪Rime w=1.0)", load_rerank_map(SCRATCH / "rerank_eval0_qwen3_17b_medium_pool21.jsonl", 1.00)),
        ("Large v1.1 + Qwen3-1.7B (Top-10 w=1.0)",  load_rerank_map(SCRATCH / "rerank_qwen3_17b_nova_1_large_v2.jsonl", 1.00, 10)),
        ("Large v1.1 + Qwen3-4B (Top-10 w=0.6)",    load_rerank_map(SCRATCH / "rerank_qwen3_4b_nova_1_large_v2.jsonl", 0.60, 10)),
    ]

    systems_ev1 = [
        ("Nova-1 Lite v1.1 (6L Rime)",              load_rime_map(ev1, SCRATCH / "out_eval1_nova_1_lite_v2.tsv")),
        ("Nova-1 Medium (12L Rime 内置)",            load_rime_map(ev1, SCRATCH / "out_eval1_nova_1_medium.tsv")),
        ("Nova-1 Large v1.1 (24L Rime)",            load_rime_map(ev1, SCRATCH / "out_eval1_nova_1_large_v2.tsv")),
        ("Lite v1.1 + Qwen3-1.7B (Top-10 w=0.5)",   load_rerank_map(SCRATCH / "rerank_eval1_qwen3_17b_lite_v2_top20.jsonl", 0.50, 10)),
        ("Medium + Qwen3-0.6B (Top-10 w=1.0)",      load_rerank_map(SCRATCH / "rerank_eval1_qwen3_06b_medium_top20.jsonl", 1.00, 10)),
        ("Medium + Qwen3-1.7B (Top-10 w=1.0)",      load_rerank_map(SCRATCH / "rerank_eval1_qwen3_17b_medium_top20.jsonl", 1.00, 10)),
        ("Medium + Qwen3-1.7B (Beam20∪Rime w=1.0)", load_rerank_map(SCRATCH / "rerank_eval1_qwen3_17b_medium_pool21.jsonl", 1.00)),
        ("Large v1.1 + Qwen3-1.7B (Top-10 w=1.0)",  load_rerank_map(SCRATCH / "rerank_eval1_qwen3_17b_large_v2_top20.jsonl", 1.00, 10)),
        ("Large v1.1 + Qwen3-4B (Top-10 w=0.6)",    load_rerank_map(SCRATCH / "rerank_eval1_qwen3_4b_large_v2.jsonl", 0.60, 10)),
    ]

    for split_label, rows, sys_list in [("eval0 (1435句)", ev0, systems_ev0), ("eval1 盲测留出集 (1435句, 固定权重零调参)", ev1, systems_ev1)]:
        print(f"\n==================== {split_label} ====================")
        print(f"{'System':42s} | {'Raw Norm':16s} | {'Rule Norm_v2':16s} | {'Clean Calibrated':16s} | {'Clean 16-Dom':12s}")
        print("-" * 112)
        for name, pmap in sys_list:
            hr, nr, pr, hv, nv, pv, hc, nc, pc = eval_preds(rows, pmap, False)
            _, _, _, _, _, _, hc_d, nc_d, pc_d = eval_preds(rows, pmap, True)
            print(f"{name:42s} | {hr:4d}/{nr} ({pr:5.2f}%) | {hv:4d}/{nv} ({pv:5.2f}%) | {hc:4d}/{nc} ({pc:5.2f}%) | {pc_d:6.2f}%")


if __name__ == "__main__":
    main()
