#!/usr/bin/env python3
"""Pure-stdlib Ablation + 5-Fold Out-of-Fold CV on eval0 ONLY (eval1 kept 100% blind!)."""
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]  # nova-ime/ (nova-eval sits next to nova-macos)
SCRATCH = Path(os.environ.get("NOVA_RERANK_DATA", "data"))  # scored jsonl / eval tsv, not in git
sys.path.insert(0, str(ROOT / "nova-eval"))
sys.path.insert(0, str(SCRATCH))
from nova_eval.score import load_data, norm as raw_norm
from score_calibrated import eval_preds, norm_v2, ERRATA, CORRUPTED_IDS


def score_with_weights(rows, recs, s1_win, weights):
    w_s1, w_rd, w_eos, w_wp, m_s1 = weights
    preds = {}
    for r in rows:
        rid = str(r["id"])
        rec = recs[rid]
        cands = rec["cands"]
        sw = s1_win.get(rid, "")
        s2 = rec["s2_nl"]
        eo = rec["eos_nl"]
        s1 = rec["s1_lm"]
        rd = rec["read_lp"]
        nw = rec["n_words"]
        best_i = 0
        best_sc = -1e30
        for i, c in enumerate(cands):
            sc = s2[i] + w_s1 * s1[i] + w_rd * rd[i] + w_eos * eo[i] - w_wp * nw[i] + (m_s1 if c == sw else 0.0)
            if sc > best_sc:
                best_sc = sc
                best_i = i
        preds[rid] = cands[best_i]
    return eval_preds(rows, preds, False), eval_preds(rows, preds, True), preds


def main():
    if len(sys.argv) < 4:
        print("usage: eval0_ablate_cv.py <scored.jsonl> <eval.tsv> <s1_out.tsv> [frozen_w_csv]")
        sys.exit(2)
    jsonl_path, eval_path, s1_path = sys.argv[1], sys.argv[2], sys.argv[3]
    rows = load_data(eval_path)
    recs = {str(json.loads(l)["id"]): json.loads(l) for l in open(jsonl_path, encoding="utf-8")}
    s1_win = {l.split("\t")[0]: l.rstrip("\n").split("\t")[1] for l in open(s1_path, encoding="utf-8") if "\t" in l}

    orc_raw = sum(any(raw_norm(c) == raw_norm(r["sentence"]) for c in recs[str(r["id"])]["cands"]) for r in rows)
    n_cal = orc_cal = 0
    for r in rows:
        rid = str(r["id"])
        if rid in CORRUPTED_IDS:
            continue
        n_cal += 1
        g = ERRATA.get(rid, r["sentence"])
        if any(norm_v2(c) == norm_v2(g) for c in recs[rid]["cands"]):
            orc_cal += 1
    print(f"Pool Oracle Upper Bound: Raw={orc_raw}/{len(rows)} ({100*orc_raw/len(rows):.2f}%), Cal={orc_cal}/{n_cal} ({100*orc_cal/n_cal:.2f}%)")

    if len(sys.argv) >= 5:
        w = tuple(float(x) for x in sys.argv[4].split(","))
        (hr, nr, pr, hv, _, pv, hc, nc, pc), (_, _, _, _, _, _, hc16, nc16, pc16), _ = score_with_weights(rows, recs, s1_win, w)
        print(f"FROZEN w={w} -> Raw={hr}/{nr} ({pr:.2f}%) | NormV2={pv:.2f}% | Cal={hc}/{nc} ({pc:.2f}%) | 16Dom={pc16:.2f}%")
        return

    ablations = [
        ("1. Pure Qwen3 (s2_nl only)", (0.0, 0.0, 0.0, 0.0, 0.0)),
        ("2. Naive Blend (s2_nl + 0.8*s1_tot)", (0.8, 0.4, 0.0, 0.0, 0.0)),
        ("3. + Decoupled read_lp (0.6, 1.0)", (0.6, 1.0, 0.0, 0.0, 0.0)),
        ("4. + Clause-end eos_lp (0.6, 1.0, 0.55)", (0.6, 1.0, 0.55, 0.25, 0.0)),
        ("5. + Stage-1 Conservatism Margin (+1.4)", (0.55, 1.0, 0.55, 0.25, 1.4)),
    ]
    for name, w in ablations:
        (hr, nr, pr, hv, _, pv, hc, nc, pc), (_, _, _, _, _, _, hc16, nc16, pc16), _ = score_with_weights(rows, recs, s1_win, w)
        print(f"  {name:42s} | Raw={hr:4d}/{nr} ({pr:5.2f}%) | NormV2={pv:5.2f}% | Cal={hc:4d}/{nc} ({pc:5.2f}%) | 16Dom={pc16:5.2f}%")

    # Prepare compact tuples for 5-fold OOF CV
    items = []
    for idx, r in enumerate(rows):
        rid = str(r["id"])
        if rid in CORRUPTED_IDS:
            continue
        g = norm_v2(ERRATA.get(rid, r["sentence"]))
        rec = recs[rid]
        cands = rec["cands"]
        sw = s1_win.get(rid, "")
        items.append((
            idx % 5,
            rec["s2_nl"],
            rec["s1_lm"],
            rec["read_lp"],
            rec["eos_nl"],
            rec["n_words"],
            [1.0 if c == sw else 0.0 for c in cands],
            [1 if norm_v2(c) == g else 0 for c in cands],
            [1 if raw_norm(c) == raw_norm(r["sentence"]) else 0 for c in cands],
        ))

    grid = [
        (w_s1, w_rd, w_eo, w_wp, m_s1)
        for w_s1 in (0.4, 0.55, 0.7)
        for w_rd in (0.7, 1.0, 1.3)
        for w_eo in (0.4, 0.55, 0.7)
        for w_wp in (0.0, 0.25)
        for m_s1 in (0.0, 1.0, 1.4, 1.8)
    ]

    best_full = (-1, -1, None)
    for w in grid:
        w_s1, w_rd, w_eo, w_wp, m_s1 = w
        hc = hr = 0
        for _, s2, s1, rd, eo, nw, sw, hit_c, hit_r in items:
            bi = max(range(len(s2)), key=lambda i: s2[i] + w_s1 * s1[i] + w_rd * rd[i] + w_eo * eo[i] - w_wp * nw[i] + m_s1 * sw[i])
            hc += hit_c[bi]
            hr += hit_r[bi]
        if (hc, hr) > (best_full[0], best_full[1]):
            best_full = (hc, hr, w)

    oof_c = oof_r = 0
    fold_ws = []
    for vf in range(5):
        b_tr = (-1, -1, None)
        for w in grid:
            w_s1, w_rd, w_eo, w_wp, m_s1 = w
            tc = tr = 0
            for fold, s2, s1, rd, eo, nw, sw, hit_c, hit_r in items:
                if fold == vf:
                    continue
                bi = max(range(len(s2)), key=lambda i: s2[i] + w_s1 * s1[i] + w_rd * rd[i] + w_eo * eo[i] - w_wp * nw[i] + m_s1 * sw[i])
                tc += hit_c[bi]
                tr += hit_r[bi]
            if (tc, tr) > (b_tr[0], b_tr[1]):
                b_tr = (tc, tr, w)
        w_s1, w_rd, w_eo, w_wp, m_s1 = b_tr[2]
        fold_ws.append(b_tr[2])
        for fold, s2, s1, rd, eo, nw, sw, hit_c, hit_r in items:
            if fold != vf:
                continue
            bi = max(range(len(s2)), key=lambda i: s2[i] + w_s1 * s1[i] + w_rd * rd[i] + w_eo * eo[i] - w_wp * nw[i] + m_s1 * sw[i])
            oof_c += hit_c[bi]
            oof_r += hit_r[bi]

    bw = best_full[2]
    (hr, nr, pr, hv, _, pv, hc, nc, pc), (_, _, _, _, _, _, hc16, nc16, pc16), _ = score_with_weights(rows, recs, s1_win, bw)
    print(f"\nBest eval0 weights (w_s1, w_read, w_eos, w_wpen, m_s1) = {bw}")
    print(f"  Full eval0 : Raw={hr}/{nr} ({pr:.2f}%) | NormV2={pv:.2f}% | Cal={hc}/{nc} ({pc:.2f}%) | 16Dom={pc16:.2f}%")
    print(f"  5-Fold OOF : Cal={oof_c}/{len(items)} ({100*oof_c/len(items):.2f}%), fold_ws={fold_ws}")


if __name__ == "__main__":
    main()
