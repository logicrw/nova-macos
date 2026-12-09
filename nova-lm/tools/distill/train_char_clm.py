#!/usr/bin/env python3
"""Char-level CLM + Homophone-CE recovery & long-context trainer for Char-Qwen3 / GPT-2.

Streams directly from Nova `data_mix2_full` mmap format (`ids.u16`, `code.u16`, `flags.u8`,
`samples.i8`, `docs.i8`) and remaps BERT token IDs on the fly to the target model's compact
character vocabulary (`vocab.txt`), preserving 100% of `charmap.tsv` homophone sets and
`的/地/得` marginal targets while optionally extending in-document context up to `--ctx-max`
(e.g. 120 chars) via `docs.i8` document boundaries.

Usage:
  uv run --offline --no-project --with torch --with transformers --with numpy --with safetensors \
    python -I train_char_clm.py \
      --init /path/to/hf_8l_init \
      --data /path/to/data_mix2_full \
      --valid nova-macos/.scratch/bench/retrain/runs/data/mix2_valid \
      --out /tmp/char_qwen3_8l_clm \
      --ctx-max 120 --lam 0.25 --bs 32 --grad-accum 2 --steps 4000 --lr 1.5e-4
"""
from __future__ import annotations

import argparse
import json
import math
import os
import queue
import shutil
import threading
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F

SAMPLE_DT = np.dtype([("start", "<i8"), ("ctx", "u1"), ("body", "u1")])


def load_vocab_list(path: str) -> list[str]:
    toks = Path(path).read_text(encoding="utf-8").split("\n")
    if toks and toks[-1] == "":
        toks.pop()
    return toks


def load_charmap(path: str) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if not line or "\t" not in line:
            continue
        code, chars = line.split("\t", 1)
        out.append((code, chars.strip()))
    return out


def build_remap_and_sets(src_data_dir: str, dst_vocab_path: str, device: torch.device):
    src_toks = load_vocab_list(f"{src_data_dir}/vocab.txt")
    dst_toks = load_vocab_list(dst_vocab_path)
    dst_idx = {t: i for i, t in enumerate(dst_toks)}

    dst_cls = dst_idx.get("[CLS]", 2)
    dst_unk = dst_idx.get("[UNK]", 1)

    remap = np.full(len(src_toks), dst_unk, dtype=np.int64)
    for i, t in enumerate(src_toks):
        if t in dst_idx:
            remap[i] = dst_idx[t]
        elif len(t) == 1 and "A" <= t <= "Z" and t.lower() in dst_idx:
            remap[i] = dst_idx[t.lower()]

    cm = load_charmap(f"{src_data_dir}/charmap.tsv")
    K = max(len(chars) for _, chars in cm)
    S = np.full((len(cm) + 1, K), -1, dtype=np.int64)
    code2py = np.full((len(cm) + 1, 2), -1, dtype=np.int64)
    for i, (code_str, chars) in enumerate(cm, 1):
        ids = [dst_idx[c] for c in chars if c in dst_idx]
        S[i, : len(ids)] = ids
        if len(code_str) == 2:
            t0 = dst_idx.get(f"[PY_{code_str[0]}]", dst_idx.get(code_str[0], dst_unk))
            t1 = dst_idx.get(f"[PY_{code_str[1]}]", dst_idx.get(code_str[1], dst_unk))
            code2py[i, 0] = t0
            code2py[i, 1] = t1

    py_sep = dst_idx.get("[PY_SEP]", -1)
    gen_sep = dst_idx.get("[GEN_SEP]", -1)
    de_vec = torch.tensor([dst_idx[c] for c in "的地得" if c in dst_idx], dtype=torch.long, device=device)
    return remap, torch.tensor(S, dtype=torch.long, device=device), de_vec, dst_cls, dst_unk, code2py, py_sep, gen_sep


class Mix2Data:
    def __init__(
        self,
        d: str,
        remap: np.ndarray,
        cls_id: int,
        unk_id: int,
        ctx_max: int = 120,
        code2py: np.ndarray | None = None,
        py_sep: int = -1,
        gen_sep: int = -1,
        pinyin_prob: float = 0.0,
    ):
        self.ids = np.memmap(f"{d}/ids.u16", "<u2", "r")
        self.flags = np.memmap(f"{d}/flags.u8", "u1", "r")
        self.code = np.memmap(f"{d}/code.u16", "<u2", "r")
        self.samples = np.fromfile(f"{d}/samples.i8", dtype=SAMPLE_DT)
        docs_path = f"{d}/docs.i8"
        self.docs = np.fromfile(docs_path, dtype="<i8") if os.path.exists(docs_path) else None
        self.remap = remap
        self.cls_id = cls_id
        self.unk_id = unk_id
        self.ctx_max = ctx_max
        self.code2py = code2py
        self.py_sep = py_sep
        self.gen_sep = gen_sep
        self.pinyin_prob = pinyin_prob if (code2py is not None and py_sep >= 0 and gen_sep >= 0) else 0.0

    def make_batch_from_meta(self, meta_list: list[tuple[int, int, int, bool]]):
        n = len(meta_list)
        py_seqs: list[list[int]] = []
        lengths: list[int] = []
        for s, c, b, use_py in meta_list:
            if use_py:
                bcodes = self.code[s : s + b]
                py = [self.py_sep]
                for code_id in bcodes:
                    ci = int(code_id)
                    if 0 < ci < len(self.code2py) and self.code2py[ci, 0] >= 0:
                        py.append(int(self.code2py[ci, 0]))
                        py.append(int(self.code2py[ci, 1]))
                py.append(self.gen_sep)
                if len(py) <= 2:
                    py = []
            else:
                py = []
            py_seqs.append(py)
            lengths.append(1 + c + len(py) + b)

        T = max(lengths)
        x = np.zeros((n, T), np.int64)
        lm = np.zeros((n, T), bool)
        hm = np.zeros((n, T), bool)
        gm = np.zeros((n, T), bool)
        cd = np.zeros((n, T), np.int64)
        ln = np.zeros(n, np.int64)

        for r, ((s, c, b, _), py) in enumerate(zip(meta_list, py_seqs)):
            plen = len(py)
            L = 1 + c + plen + b
            ctx_mapped = self.remap[self.ids[s - c : s]] if c > 0 else np.empty(0, np.int64)
            body_mapped = self.remap[self.ids[s : s + b]]
            x[r, 0] = self.cls_id
            if c > 0:
                x[r, 1 : 1 + c] = ctx_mapped
            if plen > 0:
                x[r, 1 + c : 1 + c + plen] = py
            b0 = 1 + c + plen
            x[r, b0:L] = body_mapped

            f = np.zeros(L, np.uint8)
            f[b0:L] = self.flags[s : s + b]
            valid_tgt = np.ones(L, dtype=bool)
            valid_tgt[b0:L] = body_mapped != self.unk_id

            lm[r, :L] = ((f & 1) > 0) & valid_tgt
            hm[r, :L] = ((f & 2) > 0) & valid_tgt
            gm[r, :L] = ((f & 4) > 0) & valid_tgt
            cd[r, b0:L] = self.code[s : s + b]
            ln[r] = L

        return x, lm, hm, cd, ln, gm

    def resolve_meta(self, idx: np.ndarray, rng: np.random.RandomState | None = None) -> list[tuple[int, int, int, bool]]:
        max_len = 1 + self.ctx_max + 65
        out: list[tuple[int, int, int, bool]] = []
        for i in idx:
            s = int(self.samples["start"][i])
            c = int(self.samples["ctx"][i])
            b = int(self.samples["body"][i])
            if c > 0 and self.ctx_max > c and self.docs is not None:
                if rng is None or rng.rand() < 0.80:
                    di = int(np.searchsorted(self.docs, s, side="right")) - 1
                    doc_start = int(self.docs[max(0, di)])
                    c = min(self.ctx_max, s - doc_start)
            elif c > self.ctx_max:
                c = self.ctx_max
            if 1 + c + b > max_len:
                c = max(0, max_len - 1 - b)
            use_py = self.pinyin_prob > 0.0 and (self.pinyin_prob >= 1.0 or (rng is not None and rng.rand() < self.pinyin_prob))
            out.append((s, c, b, use_py))
        return out

    def batch(self, idx: np.ndarray, rng: np.random.RandomState | None = None):
        return self.make_batch_from_meta(self.resolve_meta(idx, rng=rng))


def get_hidden_and_head(model, x: torch.Tensor):
    if hasattr(model, "transformer"):
        h = model.transformer(input_ids=x).last_hidden_state
    elif hasattr(model, "model"):
        h = model.model(input_ids=x).last_hidden_state
    else:
        raise ValueError(f"Unsupported backbone: {type(model)}")
    return h, model.get_output_embeddings().weight


def compute_losses(model, x, lm, hm, cd, sets, lam: float, gm=None, G=None):
    hfull, w_out = get_hidden_and_head(model, x)
    h = hfull[:, :-1]
    tgt = x[:, 1:]
    lmt = lm[:, 1:]
    hmt = hm[:, 1:]
    cdt = cd[:, 1:]

    hs = h[lmt]
    logits = F.linear(hs, w_out).float()
    ys = tgt[lmt]
    clm = F.cross_entropy(logits, ys) if ys.numel() else torch.zeros((), device=x.device)

    hom = torch.zeros((), device=x.device)
    nh = 0
    top1 = 0
    sel = hmt[lmt]
    nh = int(sel.sum())
    if nh > 0:
        lg = logits[sel]
        yy = ys[sel]
        ss = sets[cdt[lmt][sel]]
        g = torch.gather(lg, 1, ss.clamp(min=0)).masked_fill(ss < 0, float("-inf"))
        match = ss == yy[:, None]
        has_gold = match.any(dim=1)
        if has_gold.any():
            g = g[has_gold]
            ti = match[has_gold].float().argmax(1)
            hom = F.cross_entropy(g, ti)
            top1 = int((g.argmax(1) == ti).sum())
            nh = int(has_gold.sum())
        else:
            nh = 0

    n_lm = int(lmt.sum())
    n_g = 0
    if gm is not None and G is not None and G.numel() > 0:
        gmt = gm[:, 1:]
        n_g = int(gmt.sum())
        if n_g > 0:
            lg_g = F.linear(h[gmt], w_out).float()
            marg = torch.logsumexp(lg_g, 1) - torch.logsumexp(lg_g[:, G], 1)
            s0 = clm * n_lm if n_lm else torch.zeros((), device=x.device)
            clm = (s0 + marg.sum()) / (n_lm + n_g)

    loss = clm + lam * hom if lam > 0 else clm
    return loss, clm, hom, n_lm + n_g, nh, top1


@torch.no_grad()
def evaluate(model, vd: Mix2Data, sets, G, dev: torch.device, n: int = 512, bs: int = 32, amp: bool = True):
    model.eval()
    rng = np.random.RandomState(42)
    idx = rng.choice(len(vd.samples), min(n, len(vd.samples)), replace=False)
    tot_nll = 0.0
    tot_pos = 0
    tot_hom = 0
    tot_top1 = 0
    for i in range(0, len(idx), bs):
        x, lm, hm, cd, ln, gm = vd.batch(idx[i : i + bs], rng=None)
        x, lm, hm, cd, gm = (torch.tensor(a, device=dev) for a in (x, lm, hm, cd, gm))
        with torch.autocast(dev.type, dtype=torch.bfloat16, enabled=amp):
            _, clm, _, npos, nh, t1 = compute_losses(model, x, lm, hm, cd, sets, 0.0, gm, G)
        tot_nll += float(clm) * npos
        tot_pos += npos
        tot_hom += nh
        tot_top1 += t1
    model.train()
    return tot_nll / max(tot_pos, 1), tot_top1 / max(tot_hom, 1)


def save_ckpt(model, out_dir: Path, vocab_src: str):
    out_dir.mkdir(parents=True, exist_ok=True)
    model.save_pretrained(out_dir, safe_serialization=True)
    shutil.copyfile(vocab_src, out_dir / "vocab.txt")


def main():
    ap = argparse.ArgumentParser(description="Char-level CLM + Homophone CE recovery training for Char-Qwen3.")
    ap.add_argument("--init", required=True, help="Init HF checkpoint dir (with vocab.txt)")
    ap.add_argument("--data", required=True, help="Train mix2 mmap dir (e.g. data_mix2_full)")
    ap.add_argument("--valid", required=True, help="Valid mix2 mmap dir (e.g. mix2_valid)")
    ap.add_argument("--out", required=True, help="Output directory")
    ap.add_argument("--ctx-max", type=int, default=120, help="Max in-doc context chars")
    ap.add_argument("--pinyin-cond", action="store_true", help="Inject [PY_SEP]+shuangpin+[GEN_SEP] lookahead prefix")
    ap.add_argument("--pinyin-prob", type=float, default=0.5, help="Fraction of samples using pinyin-cond prefix when --pinyin-cond is set (0.5 = dual-mode)")
    ap.add_argument("--lam", type=float, default=0.25, help="Homophone CE weight")
    ap.add_argument("--steps", type=int, default=4000, help="Optimizer steps")
    ap.add_argument("--bs", type=int, default=32, help="Micro-batch size")
    ap.add_argument("--grad-accum", type=int, default=2, help="Gradient accumulation steps")
    ap.add_argument("--lr", type=float, default=1.5e-4, help="Peak learning rate")
    ap.add_argument("--min-lr-frac", type=float, default=0.1)
    ap.add_argument("--warmup", type=int, default=150)
    ap.add_argument("--sched-start", type=int, default=0,
                    help="Step the warmup+cosine schedule starts from (re-warm a resumed run; needs ckpt.pt at or past it)")
    ap.add_argument("--wd", type=float, default=0.01)
    ap.add_argument("--clip", type=float, default=1.0)
    ap.add_argument("--eval-every", type=int, default=250)
    ap.add_argument("--save-every", type=int, default=1000)
    ap.add_argument("--log-every", type=int, default=25)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--no-amp", action="store_true")
    args = ap.parse_args()

    from transformers import AutoModelForCausalLM

    dev = torch.device("cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu")
    torch.manual_seed(args.seed)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    vocab_path = str(Path(args.init) / "vocab.txt")

    print(f"device={dev} init={args.init} ctx_max={args.ctx_max} bs={args.bs}x{args.grad_accum} steps={args.steps}", flush=True)
    model = AutoModelForCausalLM.from_pretrained(args.init, dtype=torch.float32, attn_implementation="sdpa").to(dev)
    model.config.use_cache = False
    model.train()

    remap, sets, G, cls_id, unk_id, code2py, py_sep, gen_sep = build_remap_and_sets(args.data, vocab_path, dev)
    py_prob = args.pinyin_prob if args.pinyin_cond else 0.0
    if args.pinyin_cond and (py_sep < 0 or gen_sep < 0):
        raise SystemExit("--pinyin-cond requested but [PY_SEP]/[GEN_SEP] missing from init vocab.txt")
    td = Mix2Data(args.data, remap, cls_id, unk_id, ctx_max=args.ctx_max, code2py=code2py, py_sep=py_sep, gen_sep=gen_sep, pinyin_prob=py_prob)
    vd = Mix2Data(args.valid, remap, cls_id, unk_id, ctx_max=args.ctx_max, code2py=code2py, py_sep=py_sep, gen_sep=gen_sep, pinyin_prob=0.0)
    vd_py = Mix2Data(args.valid, remap, cls_id, unk_id, ctx_max=args.ctx_max, code2py=code2py, py_sep=py_sep, gen_sep=gen_sep, pinyin_prob=1.0) if args.pinyin_cond else None
    print(f"train_samples={len(td.samples):,} valid_samples={len(vd.samples):,} vocab_cls={cls_id} unk={unk_id} py_prob={py_prob}", flush=True)

    decay = [p for p in model.parameters() if p.requires_grad and p.ndim >= 2]
    nodecay = [p for p in model.parameters() if p.requires_grad and p.ndim < 2]
    opt = torch.optim.AdamW(
        [{"params": decay, "weight_decay": args.wd}, {"params": nodecay, "weight_decay": 0.0}],
        lr=args.lr,
        betas=(0.9, 0.98),
    )

    start_step = 0
    best_nll = float("inf")
    ckpt_pt = out_dir / "ckpt.pt"
    if ckpt_pt.exists():
        st = torch.load(ckpt_pt, map_location="cpu", weights_only=False)
        model.load_state_dict(st["model"])
        opt.load_state_dict(st["opt"])
        start_step = int(st["step"])
        best_nll = float(st.get("best_nll", float("inf")))
        print(f"resumed from step={start_step} best_nll={best_nll:.4f}", flush=True)
    if not 0 <= args.sched_start <= start_step or args.sched_start >= args.steps:
        raise SystemExit(f"--sched-start {args.sched_start} needs a ckpt.pt at step >= it and < --steps (resumed step={start_step})")

    def lr_at(s: int) -> float:
        s -= args.sched_start
        if s < args.warmup:
            return args.lr * (s + 1) / max(1, args.warmup)
        p = (s - args.warmup) / max(1, args.steps - args.sched_start - args.warmup)
        return args.lr * (args.min_lr_frac + (1.0 - args.min_lr_frac) * 0.5 * (1.0 + math.cos(math.pi * min(1.0, p))))

    use_amp = not args.no_amp
    if start_step == 0:
        val_nll, val_top1 = evaluate(model, vd, sets, G, dev, amp=use_amp)
        print(f"step=0 valid_nll={val_nll:.4f} valid_hom_top1={val_top1:.4f}", flush=True)
        best_nll = val_nll

    # Length-bucketed background prefetching (8x pool -> tight padding!)
    rem_micro = max(0, (args.steps - start_step) * args.grad_accum)
    q: queue.Queue = queue.Queue(maxsize=12)

    def producer():
        rng = np.random.RandomState(args.seed + start_step * 17)
        N = len(td.samples)
        emitted = 0
        bucket_mult = 8
        while emitted < rem_micro:
            need_batches = min(bucket_mult, rem_micro - emitted)
            idx = rng.randint(0, N, size=need_batches * args.bs)
            metas = td.resolve_meta(idx, rng=rng)
            metas.sort(key=lambda t: t[1] + t[2] + (2 * t[2] + 2 if t[3] else 0))
            order = list(range(need_batches))
            rng.shuffle(order)
            for bi in order:
                sub = metas[bi * args.bs : (bi + 1) * args.bs]
                q.put(td.make_batch_from_meta(sub))
                emitted += 1
        q.put(None)

    threading.Thread(target=producer, daemon=True).start()

    log_f = open(out_dir / "log.jsonl", "a", encoding="utf-8")
    t0 = time.time()
    run_clm = run_hom = 0.0
    run_n = 0
    tok_all = tok_body = 0

    for step in range(start_step + 1, args.steps + 1):
        lr = lr_at(step - 1)
        for pg in opt.param_groups:
            pg["lr"] = lr
        opt.zero_grad(set_to_none=True)

        step_clm = step_hom = 0.0
        for _ in range(args.grad_accum):
            item = q.get()
            if item is None:
                break
            x, lm, hm, cd, ln, gm = item
            x_t, lm_t, hm_t, cd_t, gm_t = (torch.tensor(a, device=dev) for a in (x, lm, hm, cd, gm))
            with torch.autocast(dev.type, dtype=torch.bfloat16, enabled=use_amp):
                loss, clm, hom, npos, _, _ = compute_losses(model, x_t, lm_t, hm_t, cd_t, sets, args.lam, gm_t, G)
                scaled = loss / args.grad_accum
            scaled.backward()
            tok_all += int(ln.sum())
            tok_body += npos
            step_clm += float(clm.detach()) / args.grad_accum
            step_hom += float(hom.detach()) / args.grad_accum

        gn = float(torch.nn.utils.clip_grad_norm_(model.parameters(), args.clip))
        opt.step()

        run_clm += step_clm
        run_hom += step_hom
        run_n += 1

        if step % args.log_every == 0 or step == start_step + 1:
            dt = max(1e-6, time.time() - t0)
            done_steps = step - start_step
            rec = {
                "step": step,
                "lr": round(lr, 7),
                "clm": round(run_clm / run_n, 4),
                "hom": round(run_hom / run_n, 4),
                "gnorm": round(gn, 3),
                "step_s": round(done_steps / dt, 2),
                "tok_s": int(tok_all / dt),
                "elapsed_s": round(dt, 1),
            }
            print(json.dumps(rec), flush=True)
            log_f.write(json.dumps(rec) + "\n")
            log_f.flush()
            run_clm = run_hom = 0.0
            run_n = 0

        if step % args.eval_every == 0 or step == args.steps:
            val_nll, val_top1 = evaluate(model, vd, sets, G, dev, amp=use_amp)
            vrec = {"step": step, "valid_nll": round(val_nll, 4), "valid_hom_top1": round(val_top1, 4)}
            if vd_py is not None:
                py_nll, py_top1 = evaluate(model, vd_py, sets, G, dev, amp=use_amp)
                vrec["valid_py_nll"] = round(py_nll, 4)
                vrec["valid_py_hom_top1"] = round(py_top1, 4)
            print(json.dumps(vrec), flush=True)
            log_f.write(json.dumps(vrec) + "\n")
            log_f.flush()
            if val_nll < best_nll:
                best_nll = val_nll
                save_ckpt(model, out_dir / "best", vocab_path)

        if step % args.save_every == 0:
            save_ckpt(model, out_dir / f"step_{step}", vocab_path)
            torch.save({"model": model.state_dict(), "opt": opt.state_dict(), "step": step, "best_nll": best_nll}, ckpt_pt)

    save_ckpt(model, out_dir / "final", vocab_path)
    torch.save({"model": model.state_dict(), "opt": opt.state_dict(), "step": args.steps, "best_nll": best_nll}, ckpt_pt)
    log_f.close()
    print(f"DONE best_valid_nll={best_nll:.4f} elapsed={time.time() - t0:.1f}s", flush=True)


if __name__ == "__main__":
    main()
