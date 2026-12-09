#!/usr/bin/env python3
"""Calibrated HuggingFace Qwen3 Teacher Soft-Label Scorer (CUDA / MPS / CPU).

Matches production nova_lm.cc & score_teacher_gguf.cc scoring recipe:
  prefix = [BOS, '\n'] + clean_ctx(ctx, max_chars=180)
  score(c) = sum_tok log P_T(tok | prefix + prev_toks) + eos_w * logsumexp_{p in punct} log P_T(p | prefix + c)

Reads JSONL rows containing {"ctx": ..., "cands": [...]} (e.g. produced by score_teacher_gguf
or cands.py) and writes JSONL with refreshed "sT" scores (useful when upgrading teacher from
local Qwen3-1.7B to cloud Qwen/Qwen3-4B-Base or Qwen/Qwen3-8B-Base).

Usage:
  python3 score_teacher_hf.py --model Qwen/Qwen3-4B-Base --in cands.jsonl --out scored.jsonl
"""
import argparse
import glob
import json
import os
import sys
import time

import torch

PUNCT_TOKENS = ["，", "。", "？", "！", "；", "：", "、", ",", ".", "\n", "”", "）"]


def resolve_model_path(path: str) -> str:
    snaps = sorted(glob.glob(os.path.join(path, "snapshots", "*")))
    return snaps[-1] if snaps else path


def clean_ctx(ctx: str, max_chars: int) -> str:
    s = "".join(ch for ch in ctx if ch not in "\r\ufffc\u200b\ufeff")
    return s[-max_chars:] if len(s) > max_chars else s


@torch.no_grad()
def _score_rows_uncached(rows: list[dict], tok, model, dev: torch.device, max_tokens: int, ctx_chars: int, eos_w: float):
    bos_id = tok.bos_token_id if tok.bos_token_id is not None else tok.convert_tokens_to_ids("<|endoftext|>")
    nl_ids = tok("\n", add_special_tokens=False).input_ids
    punct_ids = [bos_id]
    for p in PUNCT_TOKENS:
        ids = tok(p, add_special_tokens=False).input_ids
        if len(ids) == 1 and ids[0] not in punct_ids:
            punct_ids.append(ids[0])
    punct_t = torch.tensor(punct_ids, dtype=torch.long, device=dev)

    ctx_cache: dict[str, list[int]] = {}
    seqs: list[tuple[int, int, list[int], list[int]]] = []
    for r_idx, r in enumerate(rows):
        c = clean_ctx(r.get("ctx", ""), ctx_chars)
        if c not in ctx_cache:
            ctx_cache[c] = [bos_id] + nl_ids + (tok(c, add_special_tokens=False).input_ids if c else [])
        pre = ctx_cache[c]
        for k, cand in enumerate(r["cands"]):
            cids = tok(cand, add_special_tokens=False).input_ids
            seqs.append((r_idx, k, pre, cids))

    out = [[0.0] * len(r["cands"]) for r in rows]
    order = sorted(range(len(seqs)), key=lambda i: len(seqs[i][2]) + len(seqs[i][3]))
    t0 = time.time()
    a = 0
    nb = 0
    while a < len(order):
        L0 = len(seqs[order[a]][2]) + len(seqs[order[a]][3])
        b = a
        while b < len(order):
            Lcand = max(L0, len(seqs[order[b]][2]) + len(seqs[order[b]][3]))
            if (b - a + 1) * Lcand > max_tokens and b > a:
                break
            b += 1
        idx = order[a:b]
        L = max(len(seqs[i][2]) + len(seqs[i][3]) for i in idx)
        x = torch.full((len(idx), L), bos_id, dtype=torch.long)
        att = torch.zeros((len(idx), L), dtype=torch.long)
        for q, i in enumerate(idx):
            full = seqs[i][2] + seqs[i][3]
            x[q, : len(full)] = torch.tensor(full, dtype=torch.long)
            att[q, : len(full)] = 1
        h = model.model(input_ids=x.to(dev), attention_mask=att.to(dev)).last_hidden_state

        rowsel, possel, tgt, owner = [], [], [], []
        eos_row, eos_pos, eos_owner = [], [], []
        for q, i in enumerate(idx):
            _, _, pre, cd = seqs[i]
            for p_off, tid in enumerate(cd):
                rowsel.append(q)
                possel.append(len(pre) - 1 + p_off)
                tgt.append(tid)
                owner.append(i)
            if eos_w > 0.0 and cd:
                eos_row.append(q)
                eos_pos.append(len(pre) + len(cd) - 1)
                eos_owner.append(i)

        if rowsel:
            hs = h[torch.tensor(rowsel, device=dev), torch.tensor(possel, device=dev)]
            lp = torch.log_softmax(model.lm_head(hs).float(), dim=-1)
            vals = lp.gather(1, torch.tensor(tgt, device=dev)[:, None])[:, 0].cpu().tolist()
            for i, val in zip(owner, vals):
                r_idx, k, _, _ = seqs[i]
                out[r_idx][k] += val

        if eos_row:
            hs_e = h[torch.tensor(eos_row, device=dev), torch.tensor(eos_pos, device=dev)]
            lp_e = torch.log_softmax(model.lm_head(hs_e).float(), dim=-1)
            eos_lp = torch.logsumexp(lp_e.index_select(1, punct_t), dim=-1).cpu().tolist()
            for i, val in zip(eos_owner, eos_lp):
                r_idx, k, _, _ = seqs[i]
                out[r_idx][k] += eos_w * val

        a = b
        nb += 1
        if nb % 50 == 0:
            print(f"score_teacher_hf: {a}/{len(order)} cands ({time.time() - t0:.1f}s)", file=sys.stderr, flush=True)

    if dev.type == "cuda":
        torch.cuda.synchronize()
    dt = time.time() - t0
    print(f"score_teacher_hf: scored {len(seqs)} cands ({len(rows)} rows) in {dt:.1f}s ({len(seqs)/max(dt,1e-6):.1f} cand/s)", file=sys.stderr)
    return out


@torch.no_grad()
def score_rows_cached(
    rows: list[dict],
    tok,
    model,
    dev: torch.device,
    ctx_chars: int,
    eos_w: float,
    progress_every: int = 1000,
    row_batch: int = 24,
):
    """Batched prefix KV-cache sharing: prefill B left-padded prefixes once, expand KV across all candidates."""
    bos_id = tok.bos_token_id if tok.bos_token_id is not None else tok.convert_tokens_to_ids("<|endoftext|>")
    nl_ids = tok("\n", add_special_tokens=False).input_ids
    punct_ids = [bos_id]
    for p in PUNCT_TOKENS:
        ids = tok(p, add_special_tokens=False).input_ids
        if len(ids) == 1 and ids[0] not in punct_ids:
            punct_ids.append(ids[0])
    punct_t = torch.tensor(punct_ids, dtype=torch.long, device=dev)

    # Pre-tokenize and sort by prefix length so left-padding waste is near zero.
    prep = []
    for r_idx, r in enumerate(rows):
        cands = r["cands"]
        c = clean_ctx(r.get("ctx", ""), ctx_chars)
        pre = [bos_id] + nl_ids + (tok(c, add_special_tokens=False).input_ids if c else [])
        cids_list = [tok(cand, add_special_tokens=False).input_ids for cand in cands]
        prep.append((r_idx, pre, cids_list))

    order = sorted(range(len(prep)), key=lambda i: len(prep[i][1]))
    out: list[list[float]] = [[0.0] * len(r["cands"]) for r in rows]
    t0 = time.time()
    done_rows = 0
    total_cands = 0
    next_log = progress_every

    a = 0
    while a < len(order):
        # Pack up to row_batch rows (and <= 192 total candidates) with similar prefix lengths.
        grp = []
        tot_k = 0
        while a < len(order) and len(grp) < row_batch:
            _, pre, cids_list = prep[order[a]]
            k = len(cids_list)
            if grp and tot_k + k > 192:
                break
            grp.append(order[a])
            tot_k += k
            a += 1

        # Filter out empty-candidate rows cleanly
        active = [i for i in grp if len(prep[i][2]) > 0 and max((len(x) for x in prep[i][2]), default=0) > 0]
        if not active:
            done_rows += len(grp)
            continue

        B = len(active)
        cache_lens = [len(prep[i][1]) - 1 for i in active]
        max_cache = max(cache_lens)
        max_clen = max(len(cids) for i in active for cids in prep[i][2])
        suf_len = 1 + max_clen

        # 1. Batched left-padded prefix prefill (exact 0..L-1 positions on real tokens)
        past = None
        att_pre = None
        if max_cache > 0:
            pre_x = torch.full((B, max_cache), bos_id, dtype=torch.long)
            att_pre = torch.zeros((B, max_cache), dtype=torch.long)
            pos_pre = torch.zeros((B, max_cache), dtype=torch.long)
            for b_i, idx in enumerate(active):
                cl = cache_lens[b_i]
                if cl > 0:
                    pad = max_cache - cl
                    pre_x[b_i, pad:] = torch.tensor(prep[idx][1][:cl], dtype=torch.long)
                    att_pre[b_i, pad:] = 1
                    pos_pre[b_i, pad:] = torch.arange(cl, dtype=torch.long)
            past = model.model(
                input_ids=pre_x.to(dev),
                attention_mask=att_pre.to(dev),
                position_ids=pos_pre.to(dev),
                use_cache=True,
            ).past_key_values

        # 2. Expand prefix KV cache by each row's candidate count K_b
        counts = [len(prep[i][2]) for i in active]
        K_tot = sum(counts)
        rep_idx = torch.tensor([b_i for b_i, c_n in enumerate(counts) for _ in range(c_n)], dtype=torch.long, device=dev)
        if past is not None:
            past.batch_select_indices(rep_idx)

        suf_x = torch.full((K_tot, suf_len), bos_id, dtype=torch.long)
        att_suf = torch.zeros((K_tot, suf_len), dtype=torch.long)
        pos_suf = torch.zeros((K_tot, suf_len), dtype=torch.long)

        rowsel, possel, tgt, owner_r, owner_k = [], [], [], [], []
        eos_row, eos_pos, eos_r, eos_k = [], [], [], []
        q = 0
        for b_i, idx in enumerate(active):
            r_idx, pre, cids_list = prep[idx]
            cl = cache_lens[b_i]
            last_pre = pre[-1]
            for k, cids in enumerate(cids_list):
                suf_x[q, 0] = last_pre
                if cids:
                    suf_x[q, 1 : 1 + len(cids)] = torch.tensor(cids, dtype=torch.long)
                att_suf[q, : 1 + len(cids)] = 1
                pos_suf[q, :] = torch.arange(cl, cl + suf_len, dtype=torch.long)
                for p_off, tid in enumerate(cids):
                    rowsel.append(q)
                    possel.append(p_off)
                    tgt.append(tid)
                    owner_r.append(r_idx)
                    owner_k.append(k)
                if eos_w > 0.0 and cids:
                    eos_row.append(q)
                    eos_pos.append(len(cids))
                    eos_r.append(r_idx)
                    eos_k.append(k)
                q += 1

        if att_pre is not None:
            att_full = torch.cat([att_pre.to(dev).index_select(0, rep_idx), att_suf.to(dev)], dim=1)
        else:
            att_full = att_suf.to(dev)
        cache_pos = torch.arange(max_cache, max_cache + suf_len, dtype=torch.long, device=dev)

        h = model.model(
            input_ids=suf_x.to(dev),
            attention_mask=att_full,
            position_ids=pos_suf.to(dev),
            past_key_values=past,
            cache_position=cache_pos,
            use_cache=True,
        ).last_hidden_state

        if rowsel:
            hs = h[torch.tensor(rowsel, device=dev), torch.tensor(possel, device=dev)]
            lp = torch.log_softmax(model.lm_head(hs).float(), dim=-1)
            vals = lp.gather(1, torch.tensor(tgt, device=dev)[:, None])[:, 0].cpu().tolist()
            for r_idx, k, val in zip(owner_r, owner_k, vals):
                out[r_idx][k] += val
        if eos_row:
            hs_e = h[torch.tensor(eos_row, device=dev), torch.tensor(eos_pos, device=dev)]
            lp_e = torch.log_softmax(model.lm_head(hs_e).float(), dim=-1)
            eos_lp = torch.logsumexp(lp_e.index_select(1, punct_t), dim=-1).cpu().tolist()
            for r_idx, k, val in zip(eos_r, eos_k, eos_lp):
                out[r_idx][k] += eos_w * val

        done_rows += len(grp)
        total_cands += K_tot
        if done_rows >= next_log or done_rows == len(rows):
            dt = time.time() - t0
            print(
                f"score_teacher_hf[kv]: {done_rows}/{len(rows)} rows ({total_cands} cands) in {dt:.1f}s "
                f"({done_rows/max(dt,1e-6):.1f} rows/s, {total_cands/max(dt,1e-6):.1f} cand/s)",
                file=sys.stderr,
                flush=True,
            )
            next_log = done_rows + progress_every

    if dev.type == "cuda":
        torch.cuda.synchronize()
    return out


def score_rows(rows: list[dict], tok, model, dev: torch.device, max_tokens: int, ctx_chars: int, eos_w: float, prefix_cache: bool = True, row_batch: int = 24):
    if prefix_cache:
        return score_rows_cached(rows, tok, model, dev, ctx_chars, eos_w, row_batch=row_batch)
    return _score_rows_uncached(rows, tok, model, dev, max_tokens, ctx_chars, eos_w)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help="HF model id or local path (e.g. Qwen/Qwen3-8B-Base)")
    ap.add_argument("--in", dest="src", required=True, help="Input JSONL with ctx & cands")
    ap.add_argument("--out", dest="dst", required=True, help="Output JSONL with refreshed sT")
    ap.add_argument("--tokens", type=int, default=4096)
    ap.add_argument("--ctx-chars", type=int, default=180)
    ap.add_argument("--eos-w", type=float, default=0.55)
    ap.add_argument("--dtype", choices=["bf16", "fp16", "fp32"], default="bf16")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--no-prefix-cache", action="store_true", help="Disable prefix KV-cache sharing")
    ap.add_argument("--verify-kv", action="store_true", help="Verify KV-cache parity vs uncached on first 5 rows")
    ap.add_argument("--resume", action="store_true", help="Resume from existing --out JSONL (skip already scored rows)")
    ap.add_argument("--flush-every", type=int, default=2000, help="Stream-flush JSONL every N rows")
    ap.add_argument("--row-batch", type=int, default=24, help="Rows per prefix-KV-cached batch")
    args = ap.parse_args()

    from transformers import AutoModelForCausalLM, AutoTokenizer

    dev = torch.device("cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu")
    dtype_map = {"bf16": torch.bfloat16, "fp16": torch.float16, "fp32": torch.float32}
    dtype = torch.float32 if (dev.type == "cpu" and args.dtype == "fp16") else dtype_map[args.dtype]

    rows = [json.loads(l) for l in open(args.src, encoding="utf-8") if l.strip()]
    if args.limit:
        rows = rows[: args.limit]
    done = 0
    if args.resume and os.path.exists(args.dst):
        with open(args.dst, encoding="utf-8") as f:
            done = sum(1 for l in f if l.strip())
        if done >= len(rows):
            print(f"score_teacher_hf: already done ({done}/{len(rows)})", file=sys.stderr)
            return
        print(f"score_teacher_hf: resuming from row {done}/{len(rows)}", file=sys.stderr, flush=True)

    mpath = resolve_model_path(args.model)
    tok = AutoTokenizer.from_pretrained(mpath)
    model = AutoModelForCausalLM.from_pretrained(mpath, dtype=dtype, attn_implementation="sdpa").eval().to(dev)

    if args.verify_kv and rows:
        sub = rows[: min(5, len(rows))]
        s_ref = _score_rows_uncached(sub, tok, model, dev, args.tokens, args.ctx_chars, args.eos_w)
        s_kv = score_rows_cached(sub, tok, model, dev, args.ctx_chars, args.eos_w, progress_every=999)
        max_err = max(abs(a - b) for ra, rb in zip(s_ref, s_kv) for a, b in zip(ra, rb))
        max_rel = max(abs(a - b) / max(1.0, abs(a)) for ra, rb in zip(s_ref, s_kv) for a, b in zip(ra, rb))
        ag_ok = sum(int(max(range(len(ra)), key=lambda i: ra[i]) == max(range(len(rb)), key=lambda i: rb[i])) for ra, rb in zip(s_ref, s_kv))
        print(
            f"score_teacher_hf: verify_kv max_abs_err={max_err:.4f} max_rel={max_rel:.4f} argmax={ag_ok}/{len(sub)} "
            f"sample0_ref={[round(x,2) for x in s_ref[0][:4]]} sample0_kv={[round(x,2) for x in s_kv[0][:4]]}",
            file=sys.stderr,
            flush=True,
        )
        if max_rel > 0.08 and max_err > 2.5:
            raise RuntimeError(f"Prefix KV-cache mismatch: max_abs_err={max_err:.4f} max_rel={max_rel:.4f}")

    mode = "a" if (args.resume and done > 0) else "w"
    os.makedirs(os.path.dirname(os.path.abspath(args.dst)), exist_ok=True)
    with open(args.dst, mode, encoding="utf-8") as f:
        chunk = max(1, args.flush_every)
        for off in range(done, len(rows), chunk):
            batch_rows = rows[off : off + chunk]
            scores = score_rows(
                batch_rows, tok, model, dev, args.tokens, args.ctx_chars, args.eos_w,
                prefix_cache=not args.no_prefix_cache, row_batch=args.row_batch,
            )
            for r, sc in zip(batch_rows, scores):
                r["sT"] = [round(v, 5) for v in sc]
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
            f.flush()


if __name__ == "__main__":
    main()
