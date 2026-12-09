#!/usr/bin/env python3
"""Convert raw `bench_bpe_beam_v3` mined pool TSV (`BPE_MINE_GOLD=1`) into compact KD/Disc JSONL.

Matches `bench_bpe_beam_v3.cc` exact runtime auxiliary weights:
  aux = 0.85 * (rd_single + wr_pen) + 0.06 * lex_lp - 0.20 * nw
  tot = s2 + 0.55 * eos_lp + aux

For `is_train=True`:
  - Drops rows where gold has unattested polyphone violation (`wr_pen < -5.0` or `rd_single < -3.5`).
  - On `masked=1` UGC domains, removes negative candidates differing from gold ONLY in `的/地/得` or `他/她/它`.
  - Keeps rows where `gold != top1` (real error), OR `0 < margin < 5.0` (hard/medium boundary), OR `15%` random easy anchors.
  - Keeps `gold` + top `15` highest-scoring distractors (`<= 16` cands/pool).
For `is_train=False` (dev):
  - Keeps ALL valid pools (`<= 24` cands/pool) for unbiased natural-distribution evaluation.
"""
from __future__ import annotations

import argparse
import json
import random
from collections import Counter, defaultdict
from pathlib import Path

EOS_W = 0.55
RD_W = 0.85
LEX_W = 0.06
NW_W = 0.20


def norm_de_ta(s: str) -> str:
    return s.replace("地", "的").replace("得", "的").replace("她", "他").replace("它", "他")


def filter_pools(
    clause_tsv: Path,
    pool_tsv: Path,
    out_jsonl: Path,
    is_train: bool,
    margin_thresh: float = 5.0,
    max_negs: int = 15,
    anchor_prob: float = 0.15,
    seed: int = 20261208,
) -> dict:
    meta = {}
    with open(clause_tsv, encoding="utf-8") as f:
        hdr = f.readline().rstrip("\r\n").split("\t")
        ci, cd, cs, cz, cc = (
            hdr.index("id"),
            hdr.index("domain"),
            hdr.index("sentence"),
            hdr.index("zrm"),
            hdr.index("context"),
        )
        cm = hdr.index("masked") if "masked" in hdr else -1
        for line in f:
            p = line.rstrip("\r\n").split("\t")
            if len(p) <= max(ci, cd, cs, cz, cc, cm):
                continue
            m = int(p[cm]) if cm >= 0 else 0
            meta[p[ci]] = (p[cd], m, p[cs], p[cz], p[cc])

    pools = defaultdict(list)
    with open(pool_tsv, encoding="utf-8") as f:
        for line in f:
            p = line.rstrip("\r\n").split("\t")
            if len(p) < 9:
                continue
            rid = p[0]
            if rid not in meta:
                continue
            cand = p[1]
            s2, eos, rd, wr, lex, nw = (
                float(p[2]), float(p[3]), float(p[4]), float(p[5]), float(p[6]), float(p[7])
            )
            g_in = int(p[9]) if len(p) >= 10 else 1
            aux = RD_W * (rd + wr) + LEX_W * lex - NW_W * nw
            tot = s2 + EOS_W * eos + aux
            pools[rid].append((cand, s2, eos, aux, rd, wr, g_in, tot))

    rng = random.Random(seed)
    kept = []
    st = Counter()

    for rid, items in pools.items():
        dom, masked, gold, zrm, ctx = meta[rid]
        g_item = next((x for x in items if x[0] == gold), None)
        if g_item is None:
            st["no_gold"] += 1
            continue
        if g_item[5] < -5.0 or g_item[4] < -3.5:
            st["bad_gold_reading"] += 1
            continue

        g_norm = norm_de_ta(gold)
        negs = []
        for x in items:
            if x[0] == gold:
                continue
            if masked and norm_de_ta(x[0]) == g_norm:
                st["dropped_masked_deta_neg"] += 1
                continue
            negs.append(x)

        if not negs:
            st["no_negs"] += 1
            continue

        negs.sort(key=lambda x: x[7], reverse=True)
        margin = g_item[7] - negs[0][7]
        is_ok = margin > 0.0
        st["valid"] += 1
        if is_ok:
            st["top1_ok"] += 1
        if g_item[6] == 1:
            st["gold_in_beam"] += 1

        if is_train:
            if not is_ok:
                st["kept_err"] += 1
            elif margin < margin_thresh:
                st["kept_tight"] += 1
            elif rng.random() < anchor_prob:
                st["kept_anchor"] += 1
            else:
                continue

        cap = max_negs if is_train else max(max_negs, 23)
        sel = [g_item] + negs[:cap]
        kept.append({
            "id": rid,
            "domain": dom,
            "masked": masked,
            "ctx": ctx,
            "gold": gold,
            "gold_idx": 0,
            "s1_hit": int(is_ok),
            "gold_in_beam": g_item[6],
            "cands": [x[0] for x in sel],
            "s1_base": [round(x[3], 4) for x in sel],
            "base_s2": [round(x[1], 4) for x in sel],
            "base_eos": [round(x[2], 4) for x in sel],
        })

    if is_train:
        rng.shuffle(kept)
    out_jsonl.parent.mkdir(parents=True, exist_ok=True)
    with open(out_jsonl, "w", encoding="utf-8") as f:
        for r in kept:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    nv = max(1, st["valid"])
    res = {
        "valid": st["valid"],
        "kept": len(kept),
        "base_top1_pct": round(100.0 * st["top1_ok"] / nv, 2),
        "beam_oracle_pct": round(100.0 * st["gold_in_beam"] / nv, 2),
        "kept_err": st["kept_err"],
        "kept_tight": st["kept_tight"],
        "kept_anchor": st["kept_anchor"],
    }
    print(f"filter_v3_pools({out_jsonl.name}, train={is_train}): {json.dumps(res)}", flush=True)
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--clauses", required=True, type=Path)
    ap.add_argument("--pool", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--dev", action="store_true")
    ap.add_argument("--margin", type=float, default=5.0)
    ap.add_argument("--max-negs", type=int, default=15)
    args = ap.parse_args()
    filter_pools(args.clauses, args.pool, args.out, is_train=not args.dev, margin_thresh=args.margin, max_negs=args.max_negs)


if __name__ == "__main__":
    main()
