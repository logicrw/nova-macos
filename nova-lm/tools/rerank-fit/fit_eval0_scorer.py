#!/usr/bin/env python3
"""Ablation + 5-Fold Cross-Validated Scorer Fitting on eval0 ONLY (eval1 kept 100% blind!)."""
import json
import os
import sys
from pathlib import Path
import numpy as np

ROOT = Path(__file__).resolve().parents[4]  # nova-ime/ (nova-eval sits next to nova-macos)
SCRATCH = Path(os.environ.get("NOVA_RERANK_DATA", "data"))  # scored jsonl / eval tsv, not in git
sys.path.insert(0, str(ROOT / "nova-eval"))
sys.path.insert(0, str(SCRATCH))
from nova_eval.score import load_data, norm as raw_norm
from score_calibrated import eval_preds, norm_v2, ERRATA, CORRUPTED_IDS


def score_dataset(rows, recs_by_id, weights, use_nl=True):
    w_s1, w_read, w_eos, w_lex, w_wpen = weights
    preds = {}
    for r in rows:
        rid = str(r["id"])
        rec = recs_by_id[rid]
        cands = rec["cands"]
        s2 = rec["s2_nl"] if use_nl else rec["s2_bos"]
        eos = rec["eos_nl"] if use_nl else rec["eos_bos"]
        s1_lm = rec["s1_lm"]
        rd = rec["read_lp"]
        lx = rec["lex_lp"]
        nw = rec["n_words"]
        best_i = 0
        best_sc = -1e30
        for i in range(len(cands)):
            sc = s2[i] + w_s1 * s1_lm[i] + w_read * rd[i] + w_eos * eos[i] + w_lex * lx[i] - w_wpen * nw[i]
            if sc > best_sc:
                best_sc = sc
                best_i = i
        preds[rid] = cands[best_i]
    return eval_preds(rows, preds, False), eval_preds(rows, preds, True), preds


def main():
    jsonl_path = sys.argv[1]
    eval_path = sys.argv[2]
    rows = load_data(eval_path)
    recs = {str(json.loads(l)["id"]): json.loads(l) for l in open(jsonl_path, encoding="utf-8")}

    # Oracle recall of this pool
    orc_raw = sum(any(raw_norm(c) == raw_norm(r["sentence"]) for c in recs[str(r["id"])]["cands"]) for r in rows)
    n_cal = orc_cal = 0
    for r in rows:
        rid = str(r["id"])
        if rid in CORRUPTED_IDS: continue
        n_cal += 1
        g = ERRATA.get(rid, r["sentence"])
        if any(norm_v2(c) == norm_v2(g) for c in recs[rid]["cands"]): orc_cal += 1
    print(f"Pool Oracle Upper Bound: Raw={orc_raw}/{len(rows)} ({100*orc_raw/len(rows):.2f}%), Cal={orc_cal}/{n_cal} ({100*orc_cal/n_cal:.2f}%)\n")

    print("=== Step-by-Step Single-Feature Ablations ===")
    baselines = [
        ("Pure Qwen3 (s2_bos only)", (0.0, 0.0, 0.0, 0.0, 0.0), False),
        ("Pure Qwen3 (s2_nl '\\n' root)", (0.0, 0.0, 0.0, 0.0, 0.0), True),
        ("Old Blend: s2_bos + 1.0*s1_tot", (1.0, 0.5, 0.0, 0.0, 0.0), False),
        ("s2_nl + 1.0*s1_tot", (1.0, 0.5, 0.0, 0.0, 0.0), True),
        ("s2_bos + 0.6*s1_lm + 1.0*read_lp", (0.6, 1.0, 0.0, 0.0, 0.0), False),
        ("s2_nl + 0.6*s1_lm + 1.0*read_lp", (0.6, 1.0, 0.0, 0.0, 0.0), True),
        ("+ eos_lp (w_eos=0.5)", (0.6, 1.0, 0.5, 0.0, 0.0), True),
        ("+ eos_lp (w_eos=0.8)", (0.6, 1.0, 0.8, 0.0, 0.0), True),
        ("+ lex_lp & word_pen (0.15, 0.5)", (0.6, 1.0, 0.6, 0.15, 0.5), True),
    ]
    for name, w, nl in baselines:
        (hr, nr, pr, hv, _, pv, hc, nc, pc), (_, _, _, _, _, _, hc16, nc16, pc16), _ = score_dataset(rows, recs, w, nl)
        print(f"  {name:38s} | Raw={hr:4d}/{nr} ({pr:5.2f}%) | NormV2={pv:5.2f}% | Cal={hc:4d}/{nc} ({pc:5.2f}%) | 16Dom={pc16:5.2f}%")

    # Prepack numpy arrays for fast 5-fold CV grid / coordinate search!
    items_np = []
    for idx, r in enumerate(rows):
        rid = str(r["id"])
        if rid in CORRUPTED_IDS:
            continue
        g = norm_v2(ERRATA.get(rid, r["sentence"]))
        rec = recs[rid]
        cands = rec["cands"]
        is_hit = np.array([1 if norm_v2(c) == g else 0 for c in cands], dtype=np.int32)
        is_raw = np.array([1 if raw_norm(c) == raw_norm(r["sentence"]) else 0 for c in cands], dtype=np.int32)
        items_np.append((
            idx % 5,
            np.array(rec["s2_bos"], dtype=np.float32),
            np.array(rec["s2_nl"], dtype=np.float32),
            np.array(rec["s1_lm"], dtype=np.float32),
            np.array(rec["read_lp"], dtype=np.float32),
            np.array(rec["eos_bos"], dtype=np.float32),
            np.array(rec["eos_nl"], dtype=np.float32),
            np.array(rec["lex_lp"], dtype=np.float32),
            np.array(rec["n_words"], dtype=np.float32),
            is_hit,
            is_raw,
        ))

    for nl_flag, tag in [(False, "BOS"), (True, "NL")]:
        best_cfg = None
        best_cal = -1
        for w_s1 in [0.3, 0.45, 0.6, 0.75, 0.9]:
            for w_read in [0.5, 0.8, 1.2, 1.6]:
                for w_eos in [0.0, 0.3, 0.5, 0.7, 1.0]:
                    for w_lex in [0.0, 0.1, 0.2, 0.3]:
                        for w_wpen in [0.0, 0.4, 0.8, 1.2]:
                            tot_c = 0
                            for fold, s2b, s2n, s1l, rd, eb, en, lx, nw, hc_arr, _ in items_np:
                                s2 = s2n if nl_flag else s2b
                                eo = en if nl_flag else eb
                                sc = s2 + w_s1 * s1l + w_read * rd + w_eos * eo + w_lex * lx - w_wpen * nw
                                tot_c += int(hc_arr[int(np.argmax(sc))])
                            if tot_c > best_cal:
                                best_cal = tot_c
                                best_cfg = (w_s1, w_read, w_eos, w_lex, w_wpen)
        # Check 5-fold out-of-fold CV to verify zero overfitting!
        oof_cal = 0
        for val_fold in range(5):
            b_tr = -1
            b_w = None
            for w_s1 in [0.3, 0.5, 0.7, 0.9]:
                for w_read in [0.6, 1.0, 1.4]:
                    for w_eos in [0.0, 0.4, 0.7]:
                        for w_lex in [0.0, 0.15, 0.3]:
                            for w_wpen in [0.0, 0.5, 1.0]:
                                tr_c = 0
                                for fold, s2b, s2n, s1l, rd, eb, en, lx, nw, hc_arr, _ in items_np:
                                    if fold == val_fold: continue
                                    s2 = s2n if nl_flag else s2b
                                    eo = en if nl_flag else eb
                                    sc = s2 + w_s1 * s1l + w_read * rd + w_eos * eo + w_lex * lx - w_wpen * nw
                                    tr_c += int(hc_arr[int(np.argmax(sc))])
                                if tr_c > b_tr:
                                    b_tr = tr_c
                                    b_w = (w_s1, w_read, w_eos, w_lex, w_wpen)
            w_s1, w_read, w_eos, w_lex, w_wpen = b_w
            for fold, s2b, s2n, s1l, rd, eb, en, lx, nw, hc_arr, _ in items_np:
                if fold != val_fold: continue
                s2 = s2n if nl_flag else s2b
                eo = en if nl_flag else eb
                sc = s2 + w_s1 * s1l + w_read * rd + w_eos * eo + w_lex * lx - w_wpen * nw
                oof_cal += int(hc_arr[int(np.argmax(sc))])

        (hr, nr, pr, hv, _, pv, hc, nc, pc), (_, _, _, _, _, _, hc16, nc16, pc16), _ = score_dataset(rows, recs, best_cfg, nl_flag)
        print(f"\n[{tag}] Best weights (w_s1, w_read, w_eos, w_lex, w_wpen) = {best_cfg}:")
        print(f"  Full eval0 : Raw={hr}/{nr} ({pr:.2f}%) | NormV2={pv:.2f}% | Cal={hc}/{nc} ({pc:.2f}%) | 16Dom={pc16:.2f}%")
        print(f"  5-Fold OOF : Cal={oof_cal}/{len(items_np)} ({100*oof_cal/len(items_np):.2f}%)")


if __name__ == "__main__":
    main()
