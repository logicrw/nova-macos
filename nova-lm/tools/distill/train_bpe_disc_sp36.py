#!/usr/bin/env python3
"""Teacher-Free Joint-Fused Discriminative Listwise LoRA Fine-Tuning for Mode-B Qwen3-0.6B.

Directly optimizes the EXACT production Mode-B fused decision over real Med-SP36 candidate pools:
  s2(c_i) = sum_t log P_theta(c_{i,t} | [BOS, '\n'] + ctx + c_{i,<t})
          + eos_w * logsumexp_{p in 13 punct_ids} log P_theta(p | [BOS, '\n'] + ctx + c_i)
  F(c_i)  = s2(c_i) + s1_base_i
  Loss    = CE(F / temp, gold_idx) + w_pure * CE(s2, gold_idx) + w_clm * CLM_anchor

Evaluates strictly on an independent UNFILTERED Med-SP36 dev set (dev_fused_top1, dev_pure_top1,
dev_fused_ce) with automatic early stopping and lossless merged BF16 safetensors saving.
"""
from __future__ import annotations

import argparse
import json
import math
import random
import sys
import time
from pathlib import Path

import torch
import torch.nn.functional as F

sys.path.insert(0, str(Path(__file__).resolve().parent))
from train_bpe_rerank_kd import (
    clean_ctx,
    clm_anchor_loss,
    get_special_ids,
    inject_lora,
    load_clm_clauses,
    make_length_bucket_batches,
    save_hf_checkpoint,
    score_kd_batch,
)


def load_disc_rows(path: Path, tok, bos_id: int, nl_ids: list[int], ctx_chars: int, limit: int = 0):
    t0 = time.time()
    items = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            if not line.strip():
                continue
            d = json.loads(line)
            cands = d.get("cands") or []
            s1_base = d.get("s1_base") or []
            if len(cands) < 2 or len(s1_base) != len(cands):
                continue
            gidx = int(d.get("gold_idx", -1))
            if not (0 <= gidx < len(cands)):
                continue
            c = clean_ctx(d.get("ctx", ""), ctx_chars)
            pre = [bos_id] + nl_ids + (tok(c, add_special_tokens=False).input_ids if c else [])
            cids_list = [tok(cand, add_special_tokens=False).input_ids for cand in cands]
            if any(len(x) == 0 for x in cids_list):
                continue
            max_len = len(pre) + max(len(x) for x in cids_list)
            items.append({
                "id": str(d.get("id", "")),
                "pre": pre,
                "cids": cids_list,
                "s1_base": [float(v) for v in s1_base],
                "gold_idx": gidx,
                "s1_hit": int(d.get("s1_hit", 0)),
                "max_len": max_len,
                "k": len(cids_list),
            })
            if limit > 0 and len(items) >= limit:
                break
    print(f"loaded {len(items)} rows from {path.name} in {time.time() - t0:.1f}s", flush=True)
    return items


def disc_loss_on_scores(
    s_list: list[torch.Tensor],
    batch_items: list[dict],
    temp: float,
    w_pure: float,
    dev: torch.device,
    label_smooth: float = 0.0,
):
    fused_ce_sum = torch.tensor(0.0, device=dev)
    pure_ce_sum = torch.tensor(0.0, device=dev)
    for s2, it in zip(s_list, batch_items):
        s1_b = torch.tensor(it["s1_base"], dtype=torch.float32, device=dev)
        fused = s2 + s1_b
        g = it["gold_idx"]
        lf = F.log_softmax(fused / temp, dim=0)
        if label_smooth > 0.0:
            fused_ce_sum = fused_ce_sum - ((1.0 - label_smooth) * lf[g] + label_smooth * lf.mean())
        else:
            fused_ce_sum = fused_ce_sum - lf[g]
        if w_pure > 0.0:
            lp = F.log_softmax(s2, dim=0)
            if label_smooth > 0.0:
                pure_ce_sum = pure_ce_sum - ((1.0 - label_smooth) * lp[g] + label_smooth * lp.mean())
            else:
                pure_ce_sum = pure_ce_sum - lp[g]
    n = max(1, len(batch_items))
    fce = fused_ce_sum / n
    pce = pure_ce_sum / n
    return fce + w_pure * pce, float(fce.item()), float(pce.item())


@torch.no_grad()
def evaluate_dev(
    model,
    dev_items: list[dict],
    bos_id: int,
    punct_t: torch.Tensor,
    eos_w: float,
    dev: torch.device,
) -> dict:
    model.eval()
    t0 = time.time()
    rng = random.Random(0)
    batches = make_length_bucket_batches(dev_items, max_rows=16, max_tokens=16384, rng=rng)
    n = 0
    fused_hit = 0
    pure_hit = 0
    s1_hit = 0
    cold_n = 0
    cold_hit = 0
    fce_tot = 0.0
    pce_tot = 0.0
    for b in batches:
        with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(dev.type == "cuda")):
            s_list = score_kd_batch(model, b, bos_id, punct_t, eos_w, dev)
        for s2, it in zip(s_list, b):
            s1_b = torch.tensor(it["s1_base"], dtype=torch.float32, device=dev)
            fused = s2 + s1_b
            g = it["gold_idx"]
            hit_f = int(int(torch.argmax(fused).item()) == g)
            fused_hit += hit_f
            pure_hit += int(int(torch.argmax(s2).item()) == g)
            s1_hit += it["s1_hit"]
            if len(it["pre"]) <= 2:
                cold_n += 1
                cold_hit += hit_f
            fce_tot += float((-F.log_softmax(fused, dim=0)[g]).item())
            pce_tot += float((-F.log_softmax(s2, dim=0)[g]).item())
            n += 1
    model.train()
    return {
        "n": n,
        "dev_s1_top1": round(100.0 * s1_hit / max(1, n), 3),
        "dev_pure_top1": round(100.0 * pure_hit / max(1, n), 3),
        "dev_fused_top1": round(100.0 * fused_hit / max(1, n), 3),
        "dev_cold_top1": round(100.0 * cold_hit / max(1, cold_n), 3) if cold_n > 0 else 0.0,
        "dev_fused_ce": round(fce_tot / max(1, n), 4),
        "dev_pure_ce": round(pce_tot / max(1, n), 4),
        "sec": round(time.time() - t0, 1),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="Qwen/Qwen3-0.6B-Base")
    ap.add_argument("--train-jsonl", required=True, type=Path)
    ap.add_argument("--dev-jsonl", required=True, type=Path)
    ap.add_argument("--clauses-tsv", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--epochs", type=float, default=2.0)
    ap.add_argument("--lr", type=float, default=3e-5)
    ap.add_argument("--min-lr", type=float, default=3e-6)
    ap.add_argument("--warmup-steps", type=int, default=120)
    ap.add_argument("--lora-r", type=int, default=32)
    ap.add_argument("--lora-alpha", type=float, default=32.0)
    ap.add_argument("--lora-dropout", type=float, default=0.05)
    ap.add_argument("--max-rows", type=int, default=8)
    ap.add_argument("--max-tokens", type=int, default=8192)
    ap.add_argument("--grad-accum", type=int, default=4)
    ap.add_argument("--temp", type=float, default=1.0)
    ap.add_argument("--w-pure", type=float, default=0.25)
    ap.add_argument("--w-clm", type=float, default=0.02)
    ap.add_argument("--clm-batch", type=int, default=16)
    ap.add_argument("--eos-w", type=float, default=0.55)
    ap.add_argument("--ctx-chars", type=int, default=180)
    ap.add_argument("--eval-every", type=int, default=350)
    ap.add_argument("--patience", type=int, default=3)
    ap.add_argument("--ctx-drop", type=float, default=0.0, help="Randomly drop left context to empty during training")
    ap.add_argument("--label-smooth", type=float, default=0.0, help="Listwise label smoothing epsilon")
    ap.add_argument("--select-by", choices=["top1", "ce"], default="top1", help="Criterion to save best checkpoint")
    ap.add_argument("--seed", type=int, default=2026)
    args = ap.parse_args()

    from transformers import AutoModelForCausalLM, AutoTokenizer

    torch.manual_seed(args.seed)
    random.seed(args.seed)
    dev = torch.device("cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu")
    args.out.mkdir(parents=True, exist_ok=True)

    print(f"train_bpe_disc_sp36: model={args.model} dev={dev} lr={args.lr} epochs={args.epochs} lora_r={args.lora_r}", flush=True)
    tok = AutoTokenizer.from_pretrained(args.model)
    base_dtype = torch.bfloat16 if (args.lora_r > 0 and dev.type == "cuda") else torch.float32
    model = AutoModelForCausalLM.from_pretrained(args.model, dtype=base_dtype, attn_implementation="sdpa").to(dev)
    model.config.use_cache = False
    trainable_params = inject_lora(model, r=args.lora_r, alpha=args.lora_alpha, dropout=args.lora_dropout)

    bos_id, nl_ids, punct_ids = get_special_ids(tok)
    punct_t = torch.tensor(punct_ids, dtype=torch.long, device=dev)

    train_items = load_disc_rows(args.train_jsonl, tok, bos_id, nl_ids, args.ctx_chars)
    dev_items = load_disc_rows(args.dev_jsonl, tok, bos_id, nl_ids, args.ctx_chars)
    dev_ids = {it["id"] for it in dev_items}
    clm_clauses = load_clm_clauses(args.clauses_tsv, dev_ids, max_rows=200000, seed=args.seed) if args.w_clm > 0 else []

    # Step 0 baseline on UNFILTERED indep_dev
    val0 = evaluate_dev(model, dev_items, bos_id, punct_t, args.eos_w, dev)
    print(f"[step 0] {json.dumps(val0)}", flush=True)

    opt = torch.optim.AdamW(trainable_params, lr=args.lr, betas=(0.9, 0.95), weight_decay=0.0, fused=(dev.type == "cuda"))

    rng = random.Random(args.seed + 1)
    n_full_epochs = int(math.ceil(args.epochs))
    epoch_batches = []
    for ep in range(n_full_epochs):
        bs = make_length_bucket_batches(train_items, args.max_rows, args.max_tokens, rng)
        if ep == n_full_epochs - 1 and args.epochs < n_full_epochs:
            frac = args.epochs - math.floor(args.epochs)
            if frac > 1e-6:
                bs = bs[: max(1, int(len(bs) * frac))]
        epoch_batches.append(bs)

    total_micro = sum(len(bs) for bs in epoch_batches)
    total_opt_steps = max(1, total_micro // args.grad_accum)
    print(f"plan: epochs={args.epochs} total_micro={total_micro} total_opt_steps={total_opt_steps}", flush=True)

    def lr_at(step: int) -> float:
        if step < args.warmup_steps:
            return args.lr * (step + 1) / max(1, args.warmup_steps)
        prog = min(1.0, (step - args.warmup_steps) / max(1, total_opt_steps - args.warmup_steps))
        return args.min_lr + 0.5 * (args.lr - args.min_lr) * (1.0 + math.cos(math.pi * prog))

    model.train()
    opt.zero_grad(set_to_none=True)
    opt_step = 0
    micro_step = 0
    clm_pos = 0
    best_top1 = val0["dev_fused_top1"]
    best_ce = val0["dev_fused_ce"]
    no_improve = 0
    stopped_early = False
    t_start = time.time()
    acc_fce = acc_pce = acc_clm = 0.0
    acc_n = 0

    base_pre = [bos_id] + nl_ids
    for ep_idx, batches in enumerate(epoch_batches):
        if stopped_early:
            break
        for b in batches:
            if args.ctx_drop > 0.0:
                b_run = []
                for it in b:
                    if len(it["pre"]) > len(base_pre) and rng.random() < args.ctx_drop:
                        it2 = dict(it)
                        it2["pre"] = base_pre
                        b_run.append(it2)
                    else:
                        b_run.append(it)
            else:
                b_run = b
            with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(dev.type == "cuda")):
                s_list = score_kd_batch(model, b_run, bos_id, punct_t, args.eos_w, dev)
                loss, fce_v, pce_v = disc_loss_on_scores(s_list, b_run, args.temp, args.w_pure, dev, args.label_smooth)
            (loss / args.grad_accum).backward()

            clm_v = 0.0
            if args.w_clm > 0.0 and clm_clauses and (micro_step % 4 == 0):
                cb = clm_clauses[clm_pos : clm_pos + args.clm_batch]
                clm_pos += args.clm_batch
                if clm_pos + args.clm_batch > len(clm_clauses):
                    rng.shuffle(clm_clauses)
                    clm_pos = 0
                with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(dev.type == "cuda")):
                    c_loss = clm_anchor_loss(
                        model, cb, tok, bos_id, nl_ids, punct_t, args.eos_w, args.ctx_chars, rng, dev
                    )
                ((args.w_clm * 4.0 * c_loss) / args.grad_accum).backward()
                clm_v = float(c_loss.item())

            acc_fce += fce_v
            acc_pce += pce_v
            acc_clm += clm_v
            acc_n += 1
            micro_step += 1

            if micro_step % args.grad_accum == 0:
                cur_lr = lr_at(opt_step)
                for pg in opt.param_groups:
                    pg["lr"] = cur_lr
                gn = float(torch.nn.utils.clip_grad_norm_(trainable_params, 1.0))
                opt.step()
                opt.zero_grad(set_to_none=True)
                opt_step += 1

                if opt_step % 50 == 0 or opt_step == 1:
                    el = time.time() - t_start
                    print(
                        f"step {opt_step}/{total_opt_steps} (ep {ep_idx+1}) | lr={cur_lr:.2e} gn={gn:.2f} | "
                        f"fce={acc_fce/acc_n:.4f} pce={acc_pce/acc_n:.4f} clm={acc_clm/max(1,acc_n//4):.4f} | "
                        f"{el:.0f}s ({opt_step/max(el,1e-6):.2f} step/s)",
                        flush=True,
                    )
                    acc_fce = acc_pce = acc_clm = 0.0
                    acc_n = 0

                if opt_step % args.eval_every == 0:
                    vr = evaluate_dev(model, dev_items, bos_id, punct_t, args.eos_w, dev)
                    delta = vr["dev_fused_top1"] - val0["dev_fused_top1"]
                    print(f"[step {opt_step}] {json.dumps(vr)} (Δfused={delta:+.3f}%)", flush=True)
                    improved_top1 = (vr["dev_fused_top1"] > best_top1) or (
                        abs(vr["dev_fused_top1"] - best_top1) < 1e-6 and vr["dev_fused_ce"] < best_ce
                    )
                    improved_ce = vr["dev_fused_ce"] < best_ce - 5e-4
                    is_best = improved_ce if args.select_by == "ce" else improved_top1
                    if improved_top1:
                        best_top1 = vr["dev_fused_top1"]
                        if args.select_by == "ce":
                            save_hf_checkpoint(model, tok, args.out / "best_top1", {"step": opt_step, "epoch": ep_idx + 1, "val": vr, "val0": val0})
                    if is_best:
                        best_ce = min(best_ce, vr["dev_fused_ce"])
                        no_improve = 0
                        save_hf_checkpoint(model, tok, args.out / "best", {"step": opt_step, "epoch": ep_idx + 1, "val": vr, "val0": val0})
                        print(f"  -> saved NEW BEST ({args.select_by}) at step {opt_step} (dev_fused={vr['dev_fused_top1']:.3f}%, Δ={delta:+.3f}%, ce={vr['dev_fused_ce']:.4f})", flush=True)
                    elif improved_ce or improved_top1:
                        best_ce = min(best_ce, vr["dev_fused_ce"])
                        no_improve = 0
                    else:
                        no_improve += 1
                        print(f"  -> no improvement ({no_improve}/{args.patience})", flush=True)
                        if no_improve >= args.patience:
                            print(f"EARLY STOP at step {opt_step}!", flush=True)
                            stopped_early = True
                            break

        if ep_idx == 0 and not stopped_early:
            vr = evaluate_dev(model, dev_items, bos_id, punct_t, args.eos_w, dev)
            delta = vr["dev_fused_top1"] - val0["dev_fused_top1"]
            print(f"[end ep1 step {opt_step}] {json.dumps(vr)} (Δfused={delta:+.3f}%)", flush=True)
            save_hf_checkpoint(model, tok, args.out / "ep1", {"step": opt_step, "epoch": 1, "val": vr, "val0": val0})
            if vr["dev_fused_top1"] > best_top1 or (abs(vr["dev_fused_top1"] - best_top1) < 1e-6 and vr["dev_fused_ce"] < best_ce):
                best_top1 = vr["dev_fused_top1"]
                best_ce = min(best_ce, vr["dev_fused_ce"])
                save_hf_checkpoint(model, tok, args.out / "best", {"step": opt_step, "epoch": 1, "val": vr, "val0": val0})

    vr_fin = evaluate_dev(model, dev_items, bos_id, punct_t, args.eos_w, dev)
    delta_fin = vr_fin["dev_fused_top1"] - val0["dev_fused_top1"]
    print(f"[final step {opt_step}] {json.dumps(vr_fin)} (Δfused={delta_fin:+.3f}%)", flush=True)
    if vr_fin["dev_fused_top1"] > best_top1:
        best_top1 = vr_fin["dev_fused_top1"]
        save_hf_checkpoint(model, tok, args.out / "best", {"step": opt_step, "epoch": args.epochs, "val": vr_fin, "val0": val0})
    summary = {"val0": val0, "final": vr_fin, "best_top1": best_top1, "delta_best": round(best_top1 - val0["dev_fused_top1"], 3), "wall_sec": round(time.time() - t_start, 1)}
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"DONE: {json.dumps(summary)}", flush=True)


if __name__ == "__main__":
    main()
