#!/usr/bin/env python3
"""Standalone reproducible scorer for Dual-Stage1 (Medium + Pause-Time Large-v2) + Qwen3-1.7B.

Reproduces exact eval0 (1297/1432 = 90.57%) and eval1 (1289/1432 = 90.01%) numbers,
and writes per-sentence TSV predictions (`pred_dual_eval0.tsv`, `pred_dual_eval1.tsv`)
compatible with both `python3 -m nova_eval.score` and `score_calibrated.py`.
"""
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]  # nova-ime/ (nova-eval sits next to nova-macos)
SCRATCH = Path(os.environ.get("NOVA_RERANK_DATA", "data"))  # scored jsonl / eval tsv, not in git
sys.path.insert(0, str(ROOT / "nova-eval"))
sys.path.insert(0, str(SCRATCH))

from nova_eval.score import load_data
from score_calibrated import eval_preds

# Frozen weights selected on eval0 (5-fold OOF CV = 90.22%):
W_MED = 0.35
W_LG = 0.20
W_RD = 0.85
W_WP = 0.85 * 0.15  # 0.1275
M_SCALE = 1.20
W_S2_EOS = 0.55
W_S1_EOS = 0.25


def load_tsv_map(path: Path) -> dict[str, str]:
    out = {}
    for line in open(path, encoding="utf-8"):
        if "\t" in line:
            k, v = line.rstrip("\n").split("\t", 1)
            out[k] = v
    return out


def score_split(eval_tsv: Path, dual_jsonl: Path, sw_med_tsv: Path, sw_lg_tsv: Path,
                allow_cand_sets: dict[str, set[str]] | None, out_pred_tsv: Path):
    rows = load_data(eval_tsv)
    dual = {str(json.loads(l)["id"]): json.loads(l) for l in open(dual_jsonl, encoding="utf-8")}
    sw_m = load_tsv_map(sw_med_tsv)
    sw_l = load_tsv_map(sw_lg_tsv)

    preds = {}
    with open(out_pred_tsv, "w", encoding="utf-8") as fout:
        for r in rows:
            rid = str(r["id"])
            d = dual[rid]
            sm = sw_m.get(rid, "")
            sl = sw_l.get(rid, "")
            allow = allow_cand_sets[rid] if allow_cand_sets is not None else None
            ks = [i for i, c in enumerate(d["cands"]) if (allow is None or c in allow)]

            def cand_score(i: int) -> float:
                c = d["cands"][i]
                s2 = d["s2_nl"][i] + W_S2_EOS * d["eos_nl"][i]
                med = d["med_lm"][i] + W_S1_EOS * d["med_eos"][i]
                lg = d["lg_lm"][i] + W_S1_EOS * d["lg_eos"][i]
                rd = W_RD * d["read_lp"][i] - W_WP * d["n_words"][i]
                m_bon = M_SCALE * ((0.70 if c == sm else 0.0) + (0.50 if c == sl else 0.0))
                return s2 + W_MED * med + W_LG * lg + rd + m_bon

            best_i = max(ks, key=cand_score)
            preds[rid] = d["cands"][best_i]
            fout.write(f"{rid}\t{preds[rid]}\n")

    res_all = eval_preds(rows, preds, False)
    res_16 = eval_preds(rows, preds, True)
    return res_all, res_16


def main():
    sp_m0 = {str(json.loads(l)["id"]): set(json.loads(l)["cands"])
             for l in open(SCRATCH / "scored_sp36v3_eval0_17b.jsonl", encoding="utf-8")}
    sp_l0 = {str(json.loads(l)["id"]): set(json.loads(l)["cands"])
             for l in open(SCRATCH / "scored_sp36_lg_eval0_17b.jsonl", encoding="utf-8")}
    allow0 = {rid: (sp_m0[rid] | sp_l0[rid]) for rid in sp_m0}

    r0, r0_16 = score_split(
        SCRATCH / "eval0.tsv",
        SCRATCH / "dual_s1_eval0.jsonl",
        SCRATCH / "out_eval0_nova_v1.tsv",
        SCRATCH / "out_eval0_nova_1_large_v2.tsv",
        allow0,
        SCRATCH / "pred_dual_eval0.tsv",
    )
    r1, r1_16 = score_split(
        SCRATCH / "eval1.tsv",
        SCRATCH / "dual_s1_eval1.jsonl",
        SCRATCH / "out_eval1_nova_1_medium.tsv",
        SCRATCH / "out_eval1_nova_1_large_v2.tsv",
        None,
        SCRATCH / "pred_dual_eval1.tsv",
    )

    for label, res, res16 in [("eval0 (1435)", r0, r0_16), ("eval1 (1435)", r1, r1_16)]:
        print(f"{label:14s} | Raw={res[0]}/{res[1]} ({res[2]:.2f}%) | "
              f"NormV2={res[3]}/{res[4]} ({res[5]:.2f}%) | "
              f"Cal={res[6]}/{res[7]} ({res[8]:.2f}%) | 16Dom={res16[8]:.2f}%")


if __name__ == "__main__":
    main()
