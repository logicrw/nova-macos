#!/usr/bin/env python3
"""Native-BPE Mode-B Reranker Knowledge Distillation for Qwen3 / Qwen2.5.

Trains a native-BPE causal LM (e.g. Qwen/Qwen3-0.6B-Base) directly against
production-exact Mode-B soft labels scored by a larger same-tokenizer teacher
(e.g. Qwen/Qwen3-8B-Base in `scored_60k_8b.jsonl`), matching `nova_lm.cc` and
`score_pool_metal.cc` bit-for-bit:

  prefix = [BOS, '\n'] + tok(clean_ctx(ctx, 180))
  score(c) = sum_t log P(c_t | prefix + c_<t) + eos_w * logsumexp_{p in punct} log P(p | prefix + c)

Loss per KD batch:
  L = w_kl * T^2 * KL(softmax(sT/T) || softmax(sS/T))
    + w_ce * CE(sS, gold_idx)
    + w_scale * SmoothL1((sS - mean(sS)) - (sT - mean(sT)))
Plus a periodic BPE CLM anchor on `clauses_1m.tsv` with dynamic ctx truncation
(25% ctx=0, 55% ctx=1..30, 20% ctx=31..180) to preserve general Chinese priors.
"""
from __future__ import annotations

import argparse
import csv
import json
import math
import os
import random
import sys
import time
from pathlib import Path

import torch
import torch.nn as nn
import torch.nn.functional as F

PUNCT_TOKENS = ["，", "。", "？", "！", "；", "：", "、", ",", ".", "\n", "”", "）"]
LORA_TARGETS = {"q_proj", "k_proj", "v_proj", "o_proj", "gate_proj", "up_proj", "down_proj"}


class LoRALinear(nn.Module):
    def __init__(self, base: nn.Linear, r: int = 32, alpha: float = 32.0, dropout: float = 0.05):
        super().__init__()
        self.base = base
        self.base.weight.requires_grad_(False)
        if self.base.bias is not None:
            self.base.bias.requires_grad_(False)
        self.r = r
        self.scale = alpha / float(r)
        self.drop = nn.Dropout(dropout) if dropout > 0 else nn.Identity()
        self.A = nn.Parameter(torch.empty(r, base.in_features, device=base.weight.device, dtype=torch.float32))
        self.B = nn.Parameter(torch.zeros(base.out_features, r, device=base.weight.device, dtype=torch.float32))
        nn.init.kaiming_uniform_(self.A, a=math.sqrt(5))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out = self.base(x)
        delta = (self.drop(x).float() @ self.A.t()) @ self.B.t()
        return out + (delta * self.scale).to(out.dtype)

    def merged_weight_bf16(self) -> torch.Tensor:
        w = self.base.weight.detach().float() + (self.B.detach() @ self.A.detach()) * self.scale
        return w.to(torch.bfloat16)


def inject_lora(model: nn.Module, r: int, alpha: float, dropout: float) -> list[nn.Parameter]:
    for p in model.parameters():
        p.requires_grad_(False)
    n_wrapped = 0
    for mod in model.modules():
        for name, child in list(mod.named_children()):
            if name in LORA_TARGETS and isinstance(child, nn.Linear):
                setattr(mod, name, LoRALinear(child, r=r, alpha=alpha, dropout=dropout))
                n_wrapped += 1
    trainable = [p for p in model.parameters() if p.requires_grad]
    print(f"LoRA injected into {n_wrapped} linears (r={r}, alpha={alpha}, drop={dropout}, trainable={sum(p.numel() for p in trainable)/1e6:.2f}M)", flush=True)
    return trainable


def clean_ctx(ctx: str, max_chars: int) -> str:
    s = "".join(ch for ch in ctx if ch not in "\r\ufffc\u200b\ufeff")
    return s[-max_chars:] if len(s) > max_chars else s


def get_special_ids(tok):
    bos_id = tok.bos_token_id
    if bos_id is None:
        bos_id = tok.convert_tokens_to_ids("<|endoftext|>")
    nl_ids = tok("\n", add_special_tokens=False).input_ids
    punct_ids = [bos_id]
    for p in PUNCT_TOKENS:
        ids = tok(p, add_special_tokens=False).input_ids
        if len(ids) == 1 and ids[0] not in punct_ids:
            punct_ids.append(ids[0])
    return int(bos_id), nl_ids, punct_ids


def load_kd_rows(path: Path, tok, bos_id: int, nl_ids: list[int], ctx_chars: int, limit: int = 0):
    """Pre-tokenize all KD rows once in RAM (~60k rows takes ~8s)."""
    t0 = time.time()
    items = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            if not line.strip():
                continue
            d = json.loads(line)
            cands = d.get("cands") or []
            sT = d.get("sT") or []
            if len(cands) < 2 or len(sT) != len(cands):
                continue
            gidx = int(d.get("gold_idx", 0))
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
                "sT": [float(v) for v in sT],
                "gold_idx": gidx,
                "max_len": max_len,
                "k": len(cids_list),
            })
            if limit > 0 and len(items) >= limit:
                break
    print(f"loaded {len(items)} KD rows in {time.time() - t0:.1f}s", flush=True)
    return items


def load_clm_clauses(path: Path, exclude_ids: set[str], max_rows: int = 250000, seed: int = 2026):
    """Load clean clauses from clauses_1m.tsv excluding KD validation IDs."""
    t0 = time.time()
    out = []
    with open(path, encoding="utf-8") as f:
        rdr = csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE)
        for r in rdr:
            rid = r.get("id", "")
            if rid in exclude_ids:
                continue
            g = r.get("gold", "")
            if len(g) < 2:
                continue
            out.append((r.get("context", ""), g))
    rng = random.Random(seed)
    if max_rows > 0 and len(out) > max_rows:
        out = rng.sample(out, max_rows)
    else:
        rng.shuffle(out)
    print(f"loaded {len(out)} CLM anchor clauses in {time.time() - t0:.1f}s", flush=True)
    return out


def score_kd_batch(
    model,
    batch_items: list[dict],
    bos_id: int,
    punct_t: torch.Tensor,
    eos_w: float,
    dev: torch.device,
) -> list[torch.Tensor]:
    """Differentiable Mode-B candidate scoring for a batch of rows (lm_head on cand+EOS positions only)."""
    seqs = []
    pre_lens = []
    cand_lens = []
    row_slices = []
    off = 0
    for it in batch_items:
        pre = it["pre"]
        k = len(it["cids"])
        for cids in it["cids"]:
            seqs.append(pre + cids)
            pre_lens.append(len(pre))
            cand_lens.append(len(cids))
        row_slices.append((off, off + k))
        off += k

    N = len(seqs)
    L = max(len(s) for s in seqs)
    x = torch.full((N, L), bos_id, dtype=torch.long)
    att = torch.zeros((N, L), dtype=torch.long)
    for q, s in enumerate(seqs):
        sl = len(s)
        x[q, :sl] = torch.tensor(s, dtype=torch.long)
        att[q, :sl] = 1

    h = model.model(input_ids=x.to(dev), attention_mask=att.to(dev), use_cache=False).last_hidden_state

    # Gather ONLY candidate token positions + EOS positions so lm_head skips all prefix tokens!
    rowsel, possel, tgt, owner = [], [], [], []
    eos_row, eos_pos = [], []
    for q in range(N):
        pl = pre_lens[q]
        cl = cand_lens[q]
        s = seqs[q]
        for j in range(cl):
            rowsel.append(q)
            possel.append(pl - 1 + j)
            tgt.append(s[pl + j])
            owner.append(q)
        eos_row.append(q)
        eos_pos.append(pl + cl - 1)

    hs = h[torch.tensor(rowsel, dtype=torch.long, device=dev), torch.tensor(possel, dtype=torch.long, device=dev)]
    logits = model.lm_head(hs).float()
    lp = F.log_softmax(logits, dim=-1)
    tok_lp = lp.gather(1, torch.tensor(tgt, dtype=torch.long, device=dev)[:, None])[:, 0]

    cand_scores = torch.zeros(N, dtype=torch.float32, device=dev)
    cand_scores.index_add_(0, torch.tensor(owner, dtype=torch.long, device=dev), tok_lp)

    if eos_w > 0.0:
        hs_e = h[torch.tensor(eos_row, dtype=torch.long, device=dev), torch.tensor(eos_pos, dtype=torch.long, device=dev)]
        lp_e = F.log_softmax(model.lm_head(hs_e).float(), dim=-1)
        eos_lp = torch.logsumexp(lp_e.index_select(1, punct_t), dim=-1)
        cand_scores = cand_scores + eos_w * eos_lp

    return [cand_scores[a:b] for a, b in row_slices]


def clm_anchor_loss(
    model,
    clauses: list[tuple[str, str]],
    tok,
    bos_id: int,
    nl_ids: list[int],
    punct_t: torch.Tensor,
    eos_w: float,
    ctx_chars: int,
    rng: random.Random,
    dev: torch.device,
) -> torch.Tensor:
    """Dynamic-ctx BPE CLM loss on general clauses (25% ctx=0, 55% ctx=1..30, 20% ctx=31..180)."""
    seqs, pre_lens, cand_lens = [], [], []
    for raw_ctx, gold in clauses:
        u = rng.random()
        if u < 0.25 or not raw_ctx:
            c = ""
        elif u < 0.80:
            keep = rng.randint(1, min(30, len(raw_ctx)))
            c = clean_ctx(raw_ctx[-keep:], 30)
        else:
            c = clean_ctx(raw_ctx, ctx_chars)
        pre = [bos_id] + nl_ids + (tok(c, add_special_tokens=False).input_ids if c else [])
        gids = tok(gold, add_special_tokens=False).input_ids
        if not gids:
            continue
        seqs.append(pre + gids)
        pre_lens.append(len(pre))
        cand_lens.append(len(gids))

    N = len(seqs)
    L = max(len(s) for s in seqs)
    x = torch.full((N, L), bos_id, dtype=torch.long)
    att = torch.zeros((N, L), dtype=torch.long)
    for q, s in enumerate(seqs):
        sl = len(s)
        x[q, :sl] = torch.tensor(s, dtype=torch.long)
        att[q, :sl] = 1

    h = model.model(input_ids=x.to(dev), attention_mask=att.to(dev), use_cache=False).last_hidden_state

    rowsel, possel, tgt = [], [], []
    eos_row, eos_pos = [], []
    for q in range(N):
        pl = pre_lens[q]
        cl = cand_lens[q]
        s = seqs[q]
        for j in range(cl):
            rowsel.append(q)
            possel.append(pl - 1 + j)
            tgt.append(s[pl + j])
        eos_row.append(q)
        eos_pos.append(pl + cl - 1)

    hs = h[torch.tensor(rowsel, dtype=torch.long, device=dev), torch.tensor(possel, dtype=torch.long, device=dev)]
    logits = model.lm_head(hs).float()
    nll = F.cross_entropy(logits, torch.tensor(tgt, dtype=torch.long, device=dev))

    if eos_w > 0.0:
        hs_e = h[torch.tensor(eos_row, dtype=torch.long, device=dev), torch.tensor(eos_pos, dtype=torch.long, device=dev)]
        lp_e = F.log_softmax(model.lm_head(hs_e).float(), dim=-1)
        eos_nll = -torch.logsumexp(lp_e.index_select(1, punct_t), dim=-1).mean()
        nll = nll + 0.10 * eos_nll
    return nll


def kd_loss_on_scores(
    s_list: list[torch.Tensor],
    batch_items: list[dict],
    temp: float,
    w_kl: float,
    w_ce: float,
    w_scale: float,
    dev: torch.device,
):
    kl_sum = torch.tensor(0.0, device=dev)
    ce_sum = torch.tensor(0.0, device=dev)
    sc_sum = torch.tensor(0.0, device=dev)
    for sS, it in zip(s_list, batch_items):
        sT = torch.tensor(it["sT"], dtype=torch.float32, device=dev)
        pT = F.softmax(sT / temp, dim=0)
        log_pS = F.log_softmax(sS / temp, dim=0)
        kl_sum = kl_sum + F.kl_div(log_pS, pT, reduction="sum") * (temp * temp)
        ce_sum = ce_sum - F.log_softmax(sS, dim=0)[it["gold_idx"]]
        if w_scale > 0.0:
            dS = sS - sS.mean()
            dT = sT - sT.mean()
            sc_sum = sc_sum + F.smooth_l1_loss(dS, dT, beta=1.0)
    n = max(1, len(batch_items))
    kl_m = kl_sum / n
    ce_m = ce_sum / n
    sc_m = sc_sum / n
    tot = w_kl * kl_m + w_ce * ce_m + w_scale * sc_m
    return tot, kl_m.item(), ce_m.item(), sc_m.item()


def make_length_bucket_batches(items: list[dict], max_rows: int, max_tokens: int, rng: random.Random) -> list[list[dict]]:
    """Sort by max_len with jitter, pack into memory-bounded batches, then shuffle batch order."""
    order = sorted(range(len(items)), key=lambda i: items[i]["max_len"] + rng.randint(-6, 6))
    batches = []
    cur = []
    cur_k = 0
    cur_ml = 0
    for idx in order:
        it = items[idx]
        nk = cur_k + it["k"]
        nml = max(cur_ml, it["max_len"])
        if cur and (len(cur) >= max_rows or nk * nml > max_tokens):
            batches.append(cur)
            cur = []
            cur_k = 0
            cur_ml = 0
        cur.append(it)
        cur_k += it["k"]
        cur_ml = max(cur_ml, it["max_len"])
    if cur:
        batches.append(cur)
    rng.shuffle(batches)
    return batches


@torch.no_grad()
def evaluate_val(
    model,
    val_items: list[dict],
    bos_id: int,
    punct_t: torch.Tensor,
    eos_w: float,
    temp: float,
    dev: torch.device,
) -> dict:
    model.eval()
    t0 = time.time()
    rng = random.Random(0)
    batches = make_length_bucket_batches(val_items, max_rows=24, max_tokens=16384, rng=rng)
    n = 0
    s_hit = 0
    t_hit = 0
    agree = 0
    kl_tot = 0.0
    ce_tot = 0.0
    mae_tot = 0.0
    for b in batches:
        with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(dev.type == "cuda")):
            s_list = score_kd_batch(model, b, bos_id, punct_t, eos_w, dev)
        for sS, it in zip(s_list, b):
            sT = torch.tensor(it["sT"], dtype=torch.float32, device=dev)
            g = it["gold_idx"]
            s_arg = int(torch.argmax(sS).item())
            t_arg = int(torch.argmax(sT).item())
            s_hit += int(s_arg == g)
            t_hit += int(t_arg == g)
            agree += int(s_arg == t_arg)
            pT = F.softmax(sT / temp, dim=0)
            kl_tot += float(F.kl_div(F.log_softmax(sS / temp, dim=0), pT, reduction="sum").item()) * (temp * temp)
            ce_tot += float((-F.log_softmax(sS, dim=0)[g]).item())
            mae_tot += float(((sS - sS.mean()) - (sT - sT.mean())).abs().mean().item())
            n += 1
    model.train()
    return {
        "n": n,
        "val_top1": round(100.0 * s_hit / max(1, n), 3),
        "teacher_top1": round(100.0 * t_hit / max(1, n), 3),
        "agree_8b": round(100.0 * agree / max(1, n), 3),
        "val_kl": round(kl_tot / max(1, n), 4),
        "val_ce": round(ce_tot / max(1, n), 4),
        "scale_mae": round(mae_tot / max(1, n), 4),
        "sec": round(time.time() - t0, 1),
    }


def build_merged_bf16_state_dict(model: nn.Module) -> dict[str, torch.Tensor]:
    """Export clean standard HF state_dict with all LoRA adapters losslessly merged into base weights."""
    tied = bool(getattr(model.config, "tie_word_embeddings", False))
    lora_prefixes = {}
    for mod_name, mod in model.named_modules():
        if isinstance(mod, LoRALinear):
            lora_prefixes[mod_name] = mod

    sd_out: dict[str, torch.Tensor] = {}
    for k, v in model.state_dict().items():
        if tied and k == "lm_head.weight":
            continue
        matched = False
        for pref, mod in lora_prefixes.items():
            if k == f"{pref}.base.weight":
                sd_out[f"{pref}.weight"] = mod.merged_weight_bf16()
                matched = True
                break
            if k == f"{pref}.base.bias":
                sd_out[f"{pref}.bias"] = v.detach().to(torch.bfloat16)
                matched = True
                break
            if k in (f"{pref}.A", f"{pref}.B"):
                matched = True
                break
        if not matched:
            sd_out[k] = v.detach().to(torch.bfloat16)
    return sd_out


def save_hf_checkpoint(model, tok, out_dir: Path, meta: dict):
    out_dir.mkdir(parents=True, exist_ok=True)
    sd_bf16 = build_merged_bf16_state_dict(model)
    model.save_pretrained(str(out_dir), state_dict=sd_bf16, safe_serialization=True)
    tok.save_pretrained(str(out_dir))
    (out_dir / "train_meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="Qwen/Qwen3-0.6B-Base")
    ap.add_argument("--kd-jsonl", required=True, type=Path)
    ap.add_argument("--clauses-tsv", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--epochs", type=float, default=2.0)
    ap.add_argument("--lr", type=float, default=4e-5)
    ap.add_argument("--min-lr", type=float, default=4e-6)
    ap.add_argument("--warmup-steps", type=int, default=150)
    ap.add_argument("--weight-decay", type=float, default=0.0)
    ap.add_argument("--lora-r", type=int, default=32, help="LoRA rank (0 = full-param fine-tuning)")
    ap.add_argument("--lora-alpha", type=float, default=32.0)
    ap.add_argument("--lora-dropout", type=float, default=0.05)
    ap.add_argument("--max-rows", type=int, default=16)
    ap.add_argument("--max-tokens", type=int, default=8192)
    ap.add_argument("--grad-accum", type=int, default=2)
    ap.add_argument("--temp", type=float, default=1.5)
    ap.add_argument("--w-kl", type=float, default=1.0)
    ap.add_argument("--w-ce", type=float, default=0.15)
    ap.add_argument("--w-scale", type=float, default=0.02)
    ap.add_argument("--w-clm", type=float, default=0.03)
    ap.add_argument("--clm-batch", type=int, default=16)
    ap.add_argument("--eos-w", type=float, default=0.55)
    ap.add_argument("--ctx-chars", type=int, default=180)
    ap.add_argument("--val-frac", type=float, default=0.04)
    ap.add_argument("--eval-every", type=int, default=600)
    ap.add_argument("--seed", type=int, default=2026)
    ap.add_argument("--limit", type=int, default=0, help="Debug limit on KD rows")
    args = ap.parse_args()

    from transformers import AutoModelForCausalLM, AutoTokenizer

    torch.manual_seed(args.seed)
    random.seed(args.seed)
    dev = torch.device("cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu")
    args.out.mkdir(parents=True, exist_ok=True)

    print(f"train_bpe_rerank_kd: model={args.model} dev={dev} lr={args.lr} epochs={args.epochs} lora_r={args.lora_r}", flush=True)
    tok = AutoTokenizer.from_pretrained(args.model)
    # With LoRA: frozen base weights stay compact BF16 on CUDA while LoRA A/B are FP32!
    base_dtype = torch.bfloat16 if (args.lora_r > 0 and dev.type == "cuda") else torch.float32
    model = AutoModelForCausalLM.from_pretrained(args.model, dtype=base_dtype, attn_implementation="sdpa").to(dev)
    model.config.use_cache = False
    if args.lora_r > 0:
        inject_lora(model, r=args.lora_r, alpha=args.lora_alpha, dropout=args.lora_dropout)

    bos_id, nl_ids, punct_ids = get_special_ids(tok)
    punct_t = torch.tensor(punct_ids, dtype=torch.long, device=dev)
    print(f"special_ids: bos={bos_id} nl={nl_ids} n_punct={len(punct_ids)}", flush=True)

    all_items = load_kd_rows(args.kd_jsonl, tok, bos_id, nl_ids, args.ctx_chars, limit=args.limit)
    rng_split = random.Random(args.seed)
    idx_all = list(range(len(all_items)))
    rng_split.shuffle(idx_all)
    n_val = max(1, int(len(all_items) * args.val_frac))
    val_items = [all_items[i] for i in idx_all[:n_val]]
    train_items = [all_items[i] for i in idx_all[n_val:]]
    val_ids = {it["id"] for it in val_items}
    print(f"split: train={len(train_items)} val={len(val_items)}", flush=True)

    clm_clauses = load_clm_clauses(args.clauses_tsv, val_ids, max_rows=250000, seed=args.seed) if args.w_clm > 0 else []

    # Step 0 baseline evaluation
    val0 = evaluate_val(model, val_items, bos_id, punct_t, args.eos_w, args.temp, dev)
    print(f"[step 0] {json.dumps(val0)}", flush=True)

    # Optimizer & schedule
    no_decay = ("bias", "norm", "layernorm")
    params_decay = [p for n, p in model.named_parameters() if p.requires_grad and not any(k in n.lower() for k in no_decay)]
    params_nodecay = [p for n, p in model.named_parameters() if p.requires_grad and any(k in n.lower() for k in no_decay)]
    trainable_params = params_decay + params_nodecay
    opt = torch.optim.AdamW(
        [{"params": params_decay, "weight_decay": args.weight_decay}, {"params": params_nodecay, "weight_decay": 0.0}],
        lr=args.lr,
        betas=(0.9, 0.95),
        fused=(dev.type == "cuda"),
    )

    # Pre-plan epoch batches to get exact total optimizer steps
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
    best_top1 = val0["val_top1"]
    best_kl = val0["val_kl"]
    t_start = time.time()
    acc_kl = acc_ce = acc_sc = acc_clm = 0.0
    acc_n = 0

    for ep_idx, batches in enumerate(epoch_batches):
        for b in batches:
            with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(dev.type == "cuda")):
                s_list = score_kd_batch(model, b, bos_id, punct_t, args.eos_w, dev)
                loss, kl_v, ce_v, sc_v = kd_loss_on_scores(
                    s_list, b, args.temp, args.w_kl, args.w_ce, args.w_scale, dev
                )
            (loss / args.grad_accum).backward()

            clm_v = 0.0
            if args.w_clm > 0.0 and clm_clauses and (micro_step % 2 == 0):
                cb = clm_clauses[clm_pos : clm_pos + args.clm_batch]
                clm_pos += args.clm_batch
                if clm_pos + args.clm_batch > len(clm_clauses):
                    rng.shuffle(clm_clauses)
                    clm_pos = 0
                with torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(dev.type == "cuda")):
                    c_loss = clm_anchor_loss(
                        model, cb, tok, bos_id, nl_ids, punct_t, args.eos_w, args.ctx_chars, rng, dev
                    )
                ((args.w_clm * 2.0 * c_loss) / args.grad_accum).backward()
                clm_v = float(c_loss.item())

            acc_kl += kl_v
            acc_ce += ce_v
            acc_sc += sc_v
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

                if opt_step % 100 == 0 or opt_step == 1:
                    el = time.time() - t_start
                    print(
                        f"step {opt_step}/{total_opt_steps} (ep {ep_idx+1}) | lr={cur_lr:.2e} gn={gn:.2f} | "
                        f"kl={acc_kl/acc_n:.4f} ce={acc_ce/acc_n:.4f} sc={acc_sc/acc_n:.4f} clm={acc_clm/max(1,acc_n//2):.4f} | "
                        f"{el:.0f}s ({opt_step/max(el,1e-6):.2f} step/s)",
                        flush=True,
                    )
                    acc_kl = acc_ce = acc_sc = acc_clm = 0.0
                    acc_n = 0

                if opt_step % args.eval_every == 0:
                    vr = evaluate_val(model, val_items, bos_id, punct_t, args.eos_w, args.temp, dev)
                    print(f"[step {opt_step}] {json.dumps(vr)}", flush=True)
                    improved = (vr["val_kl"] < best_kl)
                    if improved:
                        best_top1 = max(best_top1, vr["val_top1"])
                        best_kl = vr["val_kl"]
                        save_hf_checkpoint(model, tok, args.out / "best", {"step": opt_step, "epoch": ep_idx + 1, "val": vr, "val0": val0})
                        print(f"  -> saved NEW BEST at step {opt_step} (val_kl={best_kl:.4f} val_top1={vr['val_top1']:.3f}%)", flush=True)

        # Save ep1 checkpoint cleanly so we can compare ep1 vs best on 6,486!
        if ep_idx == 0:
            vr = evaluate_val(model, val_items, bos_id, punct_t, args.eos_w, args.temp, dev)
            print(f"[end ep1 step {opt_step}] {json.dumps(vr)}", flush=True)
            save_hf_checkpoint(model, tok, args.out / "ep1", {"step": opt_step, "epoch": 1, "val": vr, "val0": val0})
            if vr["val_kl"] < best_kl:
                best_top1 = max(best_top1, vr["val_top1"])
                best_kl = vr["val_kl"]
                save_hf_checkpoint(model, tok, args.out / "best", {"step": opt_step, "epoch": 1, "val": vr, "val0": val0})
                print(f"  -> saved NEW BEST at ep1 (val_kl={best_kl:.4f} val_top1={vr['val_top1']:.3f}%)", flush=True)

    # Final eval & save
    vr_fin = evaluate_val(model, val_items, bos_id, punct_t, args.eos_w, args.temp, dev)
    print(f"[final step {opt_step}] {json.dumps(vr_fin)}", flush=True)
    if vr_fin["val_kl"] < best_kl:
        best_top1 = max(best_top1, vr_fin["val_top1"])
        best_kl = vr_fin["val_kl"]
        save_hf_checkpoint(model, tok, args.out / "best", {"step": opt_step, "epoch": args.epochs, "val": vr_fin, "val0": val0})
        print(f"  -> saved NEW BEST at final (val_kl={best_kl:.4f} val_top1={vr_fin['val_top1']:.3f}%)", flush=True)
    else:
        save_hf_checkpoint(model, tok, args.out / "final", {"step": opt_step, "epoch": args.epochs, "val": vr_fin, "val0": val0})

    summary = {"val0": val0, "final": vr_fin, "best_top1": best_top1, "best_kl": best_kl, "wall_sec": round(time.time() - t_start, 1)}
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"DONE: {json.dumps(summary)}", flush=True)


if __name__ == "__main__":
    main()
