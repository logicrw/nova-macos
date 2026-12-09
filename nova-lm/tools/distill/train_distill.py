#!/usr/bin/env python3
"""Stage-1 Student Knowledge Distillation Trainer (Nova-1 Medium 12L & Nova-1 Lite 6L).

Trains a character-level GPT-2 student on real librime + beam hard-negative candidate pools
using calibrated Qwen3 teacher soft labels (listwise KL with temperature scaling + optional
clause-end eos_lp alignment + optional anchor CLM/homophone-CE regularizer).

Output checkpoints are standard HuggingFace GPT2LMHeadModel directories directly exportable
to Q8_0 GGUF via `nova-lm/tools/to_gguf.py`.

Usage:
  python3 train_distill.py \
      --init /path/to/G136k/step_136000 \
      --distill-data scored.jsonl \
      --vocab /path/to/vocab.txt \
      --out runs/medium_kd_v2 \
      --steps 5000 --kd-bs 32 --lr 2e-5 --temp 1.25 --alpha 0.15 --wT 1.0 --wM 0.65
"""
import argparse
import json
import math
import os
import random
import shutil
import sys
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F

PUNCT_CHARS = ["，", "。", "？", "！", "；", "：", "、", ",", ".", "”", "）"]
SAMPLES_DT = np.dtype([("start", "<i8"), ("ctx", "u1"), ("body", "u1")])


def load_vocab(vocab_path: str, init_bert_pinyin_slots: bool = False) -> tuple[dict[str, int], int, int, list[int], list[str]]:
    toks = open(vocab_path, encoding="utf-8").read().split("\n")
    if toks and toks[-1] == "":
        toks.pop()
    if init_bert_pinyin_slots and len(toks) >= 29 and toks[1] == "[unused1]":
        toks[1] = "[PY_SEP]"
        toks[2] = "[GEN_SEP]"
        for i, ch in enumerate("abcdefghijklmnopqrstuvwxyz"):
            toks[3 + i] = f"[PY_{ch}]"
    v = {t: i for i, t in enumerate(toks)}
    cls_id = v.get("[CLS]", 101)
    unk_id = v.get("[UNK]", 100)
    punct_ids = []
    for special in ("[SEP]", "<|endoftext|>"):
        if special in v:
            punct_ids.append(v[special])
    for ch in PUNCT_CHARS:
        if ch in v and v[ch] not in punct_ids:
            punct_ids.append(v[ch])
    return v, cls_id, unk_id, punct_ids, toks


def char_to_id(vocab: dict[str, int], unk: int, ch: str) -> int:
    if "A" <= ch <= "Z":
        ch = ch.lower()
    return vocab.get(ch, unk)


def clean_ctx(ctx: str, max_chars: int = 30) -> str:
    return "".join(c for c in ctx if c not in " \t\n\r\ufffc\u200b\ufeff")[-max_chars:]


def get_hidden_and_head(model, x: torch.Tensor):
    """Unified backbone forward for both GPT2LMHeadModel and Qwen3ForCausalLM / LlamaForCausalLM."""
    if hasattr(model, "transformer"):
        h = model.transformer(input_ids=x).last_hidden_state
    elif hasattr(model, "model"):
        h = model.model(input_ids=x).last_hidden_state
    else:
        raise ValueError(f"Unsupported model backbone: {type(model)}")
    w_out = model.get_output_embeddings().weight
    return h, w_out


class DistillDataset:
    def __init__(
        self,
        path: str,
        vocab: dict[str, int],
        cls_id: int,
        unk_id: int,
        val_frac: float,
        seed: int,
        ctx_chars: int = 30,
        pinyin_cond: bool = False,
    ):
        rows = [json.loads(l) for l in open(path, encoding="utf-8") if l.strip()]
        rows = [r for r in rows if len(r.get("cands", [])) >= 2 and len(r.get("sT", [])) == len(r["cands"])]
        rng = random.Random(seed)
        idx = list(range(len(rows)))
        rng.shuffle(idx)
        n_val = max(1, int(round(len(rows) * val_frac))) if len(rows) >= 10 else 0
        self.val_rows = [rows[i] for i in idx[:n_val]]
        self.train_rows = [rows[i] for i in idx[n_val:]] or rows
        self.vocab = vocab
        self.cls_id = cls_id
        self.unk_id = unk_id
        self.ctx_chars = ctx_chars
        self.pinyin_cond = pinyin_cond
        self.py_sep = vocab.get("[PY_SEP]", -1)
        self.gen_sep = vocab.get("[GEN_SEP]", -1)

    def _pinyin_prefix(self, code: str) -> list[int]:
        if not self.pinyin_cond or self.py_sep < 0 or self.gen_sep < 0 or not code:
            return []
        ids = [self.py_sep]
        for k in range(0, len(code), 2):
            syl = code[k : k + 2]
            tid = self.vocab.get(f"[PY_{syl}]")
            if tid is not None:
                ids.append(tid)
            else:
                for ch in syl:
                    ids.append(self.vocab.get(f"[PY_{ch}]", char_to_id(self.vocab, self.unk_id, ch)))
        ids.append(self.gen_sep)
        return ids

    def make_batch(self, rows: list[dict], wM: float, wT: float, temp: float, alpha: float, py_mode: str = "auto", rng=None, dynamic_ctx: bool = False):
        """py_mode: 'auto' (follow self.pinyin_cond), 'off' (causal only), 'on' (pinyin-cond only), 'dual' (50/50 split)."""
        seqs, clause_idx, cand_idx, end_pos = [], [], [], []
        Cmax = max(len(r["cands"]) for r in rows)
        B = len(rows)
        q = np.zeros((B, Cmax), dtype=np.float32)
        gold = np.zeros(B, dtype=np.int64)
        for b, r in enumerate(rows):
            nc = len(r["cands"])
            if dynamic_ctx and rng is not None:
                u = float(rng.random())
                if u < 0.25:
                    c_lim = 0
                elif u < 0.80:
                    c_lim = int(rng.integers(1, 31))
                else:
                    c_lim = self.ctx_chars
            else:
                c_lim = min(30, self.ctx_chars) if dynamic_ctx else self.ctx_chars
            ctx_str = clean_ctx(r.get("ctx", ""), c_lim) if c_lim > 0 else ""
            pre = [self.cls_id] + [char_to_id(self.vocab, self.unk_id, ch) for ch in ctx_str]
            if py_mode == "on":
                use_py = True
            elif py_mode == "off":
                use_py = False
            elif py_mode == "dual":
                use_py = (b % 2 == 1) if rng is None else (float(rng.random()) < 0.5)
            else:
                use_py = self.pinyin_cond
            if use_py:
                saved = self.pinyin_cond
                self.pinyin_cond = True
                pre.extend(self._pinyin_prefix(r.get("code", "")))
                self.pinyin_cond = saved
            for k, cand in enumerate(r["cands"]):
                cids = [char_to_id(self.vocab, self.unk_id, ch) for ch in cand]
                seqs.append((pre, cids))
                clause_idx.append(b)
                cand_idx.append(k)
                end_pos.append(len(pre) + len(cids) - 1)
            sT = np.asarray(r["sT"], dtype=np.float64)
            sM = np.asarray(r.get("sM", [0.0] * nc), dtype=np.float64)
            logits = (wT * sT + wM * sM) / max(temp, 1e-4)
            logits -= logits.max()
            p = np.exp(logits)
            p /= p.sum()
            g = int(r.get("gold_idx", 0))
            oh = np.zeros(nc, dtype=np.float64)
            oh[g] = 1.0
            q[b, :nc] = ((1.0 - alpha) * p + alpha * oh).astype(np.float32)
            gold[b] = g
        L = max(len(p) + len(c) for p, c in seqs)
        N = len(seqs)
        x = np.zeros((N, L), dtype=np.int64)
        cm = np.zeros((N, L), dtype=bool)
        for i, (pre, cids) in enumerate(seqs):
            x[i, : len(pre) + len(cids)] = pre + cids
            cm[i, len(pre) : len(pre) + len(cids)] = True
        return dict(
            x=x,
            cm=cm,
            end_pos=np.asarray(end_pos, dtype=np.int64),
            clause=np.asarray(clause_idx, dtype=np.int64),
            cand=np.asarray(cand_idx, dtype=np.int64),
            q=q,
            gold=gold,
        )


class ClauseDualData:
    """Clean 1:1 single-clause (ctx<=ctx_chars, gold_hanzi, exact_zrm) dual-mode CLM + Homophone-CE dataset."""

    def __init__(
        self,
        tsv_path: str,
        charmap_path: str,
        vocab: dict[str, int],
        cls_id: int,
        unk_id: int,
        ctx_chars: int = 120,
        py_prob: float = 0.5,
    ):
        self.vocab = vocab
        self.cls_id = cls_id
        self.unk_id = unk_id
        self.ctx_chars = ctx_chars
        self.py_sep = vocab.get("[PY_SEP]", -1)
        self.gen_sep = vocab.get("[GEN_SEP]", -1)
        self.py_prob = py_prob if (self.py_sep >= 0 and self.gen_sep >= 0) else 0.0
        self.code2idx: dict[str, int] = {}
        sets_list = [[]]
        with open(charmap_path, encoding="utf-8") as f:
            for line in f:
                parts = line.rstrip("\r\n").split("\t")
                if len(parts) >= 2 and len(parts[0]) == 2:
                    self.code2idx[parts[0]] = len(sets_list)
                    sets_list.append([vocab[ch] for ch in parts[1] if ch in vocab])
        K = max((len(s) for s in sets_list), default=1)
        sets = np.full((len(sets_list), K), -1, dtype=np.int64)
        for i, s in enumerate(sets_list):
            if s:
                sets[i, : len(s)] = s
        self.sets = sets

        self.rows: list[tuple[str, str, str]] = []
        with open(tsv_path, encoding="utf-8") as f:
            hdr = f.readline().rstrip("\r\n").split("\t")
            ci = hdr.index("context") if "context" in hdr else 1
            gi = hdr.index("gold") if "gold" in hdr else 2
            zi = hdr.index("zrm") if "zrm" in hdr else 3
            for line in f:
                p = line.rstrip("\r\n").split("\t")
                if len(p) > max(ci, gi, zi):
                    g, z = p[gi], p[zi]
                    if len(z) == 2 * len(g) and len(g) >= 2:
                        self.rows.append((p[ci][-ctx_chars:], g, z))
        print(f"ClauseDualData: loaded {len(self.rows)} clean clauses (py_prob={self.py_prob})", file=sys.stderr, flush=True)

    def _py_ids(self, zrm: str) -> list[int]:
        ids = [self.py_sep]
        for ch in zrm:
            ids.append(self.vocab.get(f"[PY_{ch}]", char_to_id(self.vocab, self.unk_id, ch)))
        ids.append(self.gen_sep)
        return ids

    def sample_batch(self, bs: int, rng: np.random.Generator):
        idx = rng.integers(0, len(self.rows), size=bs)
        seqs = []
        for r_i, i in enumerate(idx):
            ctx, gold, zrm = self.rows[int(i)]
            pre = [self.cls_id] + [char_to_id(self.vocab, self.unk_id, ch) for ch in clean_ctx(ctx, self.ctx_chars)]
            use_py = self.py_prob > 0.0 and (r_i % 2 == 1 if self.py_prob == 0.5 else float(rng.random()) < self.py_prob)
            if use_py:
                pre.extend(self._py_ids(zrm))
            gids = [char_to_id(self.vocab, self.unk_id, ch) for ch in gold]
            cids = [self.code2idx.get(zrm[2 * k : 2 * k + 2], 0) for k in range(len(gold))]
            seqs.append((pre, gids, cids))
        L = max(len(p) + len(g) for p, g, _ in seqs)
        x = np.zeros((bs, L), dtype=np.int64)
        lm = np.zeros((bs, L), dtype=bool)
        hm = np.zeros((bs, L), dtype=bool)
        cd = np.zeros((bs, L), dtype=np.int64)
        for r_i, (pre, gids, cids) in enumerate(seqs):
            p0 = len(pre)
            p1 = p0 + len(gids)
            x[r_i, :p0] = pre
            x[r_i, p0:p1] = gids
            valid = np.array(gids, dtype=np.int64) != self.unk_id
            lm[r_i, p0:p1] = valid
            hm[r_i, p0:p1] = valid & (np.array(cids, dtype=np.int64) > 0)
            cd[r_i, p0:p1] = cids
        return x, lm, hm, cd


class AnchorMmapData:
    """Reads existing retrain/data.py mmap stream for anchor CLM + homophone CE (auto-remaps vocab)."""

    def __init__(self, data_dir: str, dst_vocab: dict[str, int], cls_id: int, unk_id: int, max_seq: int = 160):
        self.cls_id = cls_id
        self.unk_id = unk_id
        self.max_seq = max_seq
        self.ids = np.memmap(os.path.join(data_dir, "ids.u16"), dtype=np.uint16, mode="r")
        self.flags = np.memmap(os.path.join(data_dir, "flags.u8"), dtype=np.uint8, mode="r")
        self.code = np.memmap(os.path.join(data_dir, "code.u16"), dtype=np.uint16, mode="r")
        self.samples = np.fromfile(os.path.join(data_dir, "samples.i8"), dtype=SAMPLES_DT)
        src_toks = open(os.path.join(data_dir, "vocab.txt"), encoding="utf-8").read().split("\n")
        if src_toks and src_toks[-1] == "":
            src_toks.pop()
        remap = np.full(len(src_toks), unk_id, dtype=np.int64)
        for i, t in enumerate(src_toks):
            if t in dst_vocab:
                remap[i] = dst_vocab[t]
            elif len(t) == 1 and "A" <= t <= "Z" and t.lower() in dst_vocab:
                remap[i] = dst_vocab[t.lower()]
        self.remap = remap
        sets_list = [[]]  # index 0 = unused
        with open(os.path.join(data_dir, "charmap.tsv"), encoding="utf-8") as f:
            for line in f:
                parts = line.rstrip("\r\n").split("\t")
                if len(parts) >= 2 and len(parts[0]) == 2:
                    sets_list.append([dst_vocab[ch] for ch in parts[1] if ch in dst_vocab])
        K = max((len(s) for s in sets_list), default=1)
        sets = np.full((len(sets_list), K), -1, dtype=np.int64)
        for i, s in enumerate(sets_list):
            if s:
                sets[i, : len(s)] = s
        self.sets = sets

    def sample_batch(self, bs: int, rng: np.random.Generator, drop_ctx_prob: float = 0.0):
        idx = rng.integers(0, len(self.samples), size=bs)
        x = np.zeros((bs, self.max_seq), dtype=np.int64)
        lm = np.zeros((bs, self.max_seq), dtype=bool)
        hm = np.zeros((bs, self.max_seq), dtype=bool)
        cd = np.zeros((bs, self.max_seq), dtype=np.int64)
        max_L = 2
        for r, i in enumerate(idx):
            s = int(self.samples[i]["start"])
            ctx = int(self.samples[i]["ctx"])
            if drop_ctx_prob > 0.0 and float(rng.random()) < drop_ctx_prob:
                ctx = 0
            body = int(self.samples[i]["body"])
            if 1 + ctx + body > self.max_seq:
                body = max(0, self.max_seq - 1 - ctx)
            L = 1 + ctx + body
            max_L = max(max_L, L)
            mapped = self.remap[self.ids[s - ctx : s + body]]
            x[r, 0] = self.cls_id
            x[r, 1:L] = mapped
            valid = mapped != self.unk_id
            fl = self.flags[s : s + body]
            lm[r, 1 + ctx : L] = ((fl & 1) > 0) & valid[ctx:]
            hm[r, 1 + ctx : L] = ((fl & 2) > 0) & valid[ctx:]
            cd[r, 1 + ctx : L] = self.code[s : s + body]
        return x[:, :max_L], lm[:, :max_L], hm[:, :max_L], cd[:, :max_L]


def compute_kd_loss(model, batch: dict, dev: torch.device, temp: float, student_eos_w: float, punct_t: torch.Tensor):
    x = torch.tensor(batch["x"], device=dev)
    cm = torch.tensor(batch["cm"], device=dev)
    h_full, wte = get_hidden_and_head(model, x)
    h = h_full[:, :-1]
    tgt = x[:, 1:]
    m = cm[:, 1:]
    lp = F.log_softmax((h[m] @ wte.T).float(), dim=-1)
    picked = lp.gather(1, tgt[m][:, None])[:, 0]
    row_ids = torch.arange(x.shape[0], device=dev)[:, None].expand_as(m)[m]
    zs = torch.zeros(x.shape[0], device=dev).index_add(0, row_ids, picked)

    if student_eos_w > 0.0 and punct_t.numel() > 0:
        ep = torch.tensor(batch["end_pos"], device=dev)
        h_end = h_full[torch.arange(x.shape[0], device=dev), ep]
        lp_end = F.log_softmax((h_end @ wte.T).float(), dim=-1)
        eos_lp = torch.logsumexp(lp_end.index_select(1, punct_t), dim=-1)
        zs = zs + student_eos_w * eos_lp

    B, Cm = batch["q"].shape
    z = torch.full((B, Cm), float("-inf"), device=dev)
    z[torch.tensor(batch["clause"], device=dev), torch.tensor(batch["cand"], device=dev)] = zs

    logp = F.log_softmax(z / max(temp, 1e-4), dim=-1)
    q = torch.tensor(batch["q"], device=dev, dtype=torch.float32)
    kl = -(q * logp.masked_fill(q <= 0, 0.0)).sum(1).mean() + torch.xlogy(q, q).sum(1).mean()
    loss = (temp * temp) * kl

    gold = torch.tensor(batch["gold"], device=dev)
    s_top1 = (z.argmax(1) == gold).float().mean().detach()
    t_top1 = (q.argmax(1) == gold).float().mean().detach()
    agree = (z.argmax(1) == q.argmax(1)).float().mean().detach()
    return loss, kl.detach(), s_top1, t_top1, agree


def compute_anchor_loss(model, anchor_batch, sets_t: torch.Tensor, dev: torch.device, homo_w: float):
    x_np, lm_np, hm_np, cd_np = anchor_batch
    x = torch.tensor(x_np, device=dev)
    lm = torch.tensor(lm_np[:, 1:], device=dev)
    hm = torch.tensor(hm_np[:, 1:], device=dev)
    cd = torch.tensor(cd_np[:, 1:], device=dev)
    tgt = x[:, 1:]
    h_full, wte = get_hidden_and_head(model, x)
    h = h_full[:, :-1]
    mask = lm | (hm & (cd > 0))
    if not mask.any():
        return torch.zeros((), device=dev), torch.zeros((), device=dev)
    logits = (h[mask] @ wte.T).float()
    tgt_m = tgt[mask]
    lm_m = lm[mask]
    hm_m = hm[mask] & (cd[mask] > 0)
    clm = F.cross_entropy(logits[lm_m], tgt_m[lm_m]) if lm_m.any() else torch.zeros((), device=dev)
    homo = torch.zeros((), device=dev)
    if homo_w > 0.0 and hm_m.any():
        S = sets_t[cd[mask][hm_m]]  # [Nh, K]
        hl = logits[hm_m].gather(1, S.clamp(min=0)).masked_fill(S < 0, -1e9)
        pos = (S == tgt_m[hm_m][:, None]).float()
        has_gold = pos.sum(1) > 0
        if has_gold.any():
            target_idx = pos[has_gold].argmax(1)
            homo = F.cross_entropy(hl[has_gold], target_idx)
    return clm, homo


@torch.no_grad()
def evaluate(model, ds: DistillDataset, dev: torch.device, args, punct_t: torch.Tensor):
    if not ds.val_rows:
        return None
    model.eval()
    bs = max(1, args.kd_bs)
    modes = ["off", "on"] if (args.pinyin_cond and args.pinyin_prob < 1.0) else (["on"] if args.pinyin_cond else ["off"])
    res: dict[str, float | int] = {"n": len(ds.val_rows)}
    for mode in modes:
        kls, s1s, t1s, ags = [], [], [], []
        for a in range(0, len(ds.val_rows), bs):
            sub = ds.val_rows[a : a + bs]
            kb = ds.make_batch(sub, args.wM, args.wT, args.temp, args.alpha, py_mode=mode, dynamic_ctx=args.dynamic_ctx)
            _, kl, s1, t1, ag = compute_kd_loss(model, kb, dev, args.temp, args.student_eos_w, punct_t)
            w = len(sub)
            kls.append((float(kl), w))
            s1s.append((float(s1), w))
            t1s.append((float(t1), w))
            ags.append((float(ag), w))
        tot = sum(w for _, w in kls)
        pfx = "py_" if mode == "on" else "causal_"
        res[f"{pfx}kl"] = round(sum(v * w for v, w in kls) / tot, 5)
        res[f"{pfx}top1"] = round(sum(v * w for v, w in s1s) / tot, 4)
        res[f"{pfx}agree"] = round(sum(v * w for v, w in ags) / tot, 4)
        res["teacher_top1"] = round(sum(v * w for v, w in t1s) / tot, 4)
    if "py_top1" in res and "causal_top1" in res:
        res["student_top1"] = round(0.5 * float(res["causal_top1"]) + 0.5 * float(res["py_top1"]), 4)
    elif "py_top1" in res:
        res["student_top1"] = float(res["py_top1"])
    else:
        res["student_top1"] = float(res["causal_top1"])
    model.train()
    return res


def main():
    ap = argparse.ArgumentParser(description="Stage-1 Student KD Trainer for Nova-1 Medium/Lite.")
    ap.add_argument("--init", required=True, help="Init HF GPT2LMHeadModel checkpoint dir (Medium 12L or Lite 6L)")
    ap.add_argument("--distill-data", required=True, help="Scored distillation JSONL (from score_teacher_gguf/hf)")
    ap.add_argument("--vocab", required=True, help="Path to vocab.txt (21128 char vocab)")
    ap.add_argument("--out", required=True, help="Output directory for checkpoints & metrics log")
    ap.add_argument("--anchor-data", default="", help="Optional mmap data dir for anchor CLM + homophone CE")
    ap.add_argument("--clauses-tsv", default="", help="Optional clean 1:1 clauses TSV (id, context, gold, zrm) for dual-mode pretrain/anchor")
    ap.add_argument("--charmap", default="", help="Path to charmap.tsv (required when --clauses-tsv is set)")
    ap.add_argument("--pretrain-steps", type=int, default=0, help="Clean-clause dual-mode warm-in steps before KD")
    ap.add_argument("--pretrain-lr", type=float, default=1e-4, help="Peak LR during --pretrain-steps")
    ap.add_argument("--pretrain-bs", type=int, default=64, help="Batch size during --pretrain-steps")
    ap.add_argument("--anchor-bs", type=int, default=32)
    ap.add_argument("--clm-w", type=float, default=0.5)
    ap.add_argument("--homo-w", type=float, default=0.25)
    ap.add_argument("--kd-bs", type=int, default=16)
    ap.add_argument("--kd-w", type=float, default=1.0)
    ap.add_argument("--wM", type=float, default=0.65, help="Student baseline weight in teacher target blend")
    ap.add_argument("--wT", type=float, default=1.0, help="Teacher weight in target blend")
    ap.add_argument("--temp", type=float, default=1.25, help="KD softmax temperature")
    ap.add_argument("--alpha", type=float, default=0.15, help="Gold one-hot blend weight")
    ap.add_argument("--student-eos-w", type=float, default=0.25, help="Student clause-end eos_lp weight")
    ap.add_argument("--ctx-chars", type=int, default=30, help="Context window (30 for GPT-2, 180 for Char-Qwen3)")
    ap.add_argument("--dynamic-ctx", action="store_true", help="Sample 25%% ctx=0, 55%% ctx=1..30, 20%% ctx=31..ctx-chars during training")
    ap.add_argument("--pinyin-cond", action="store_true", help="Enable [PY_SEP]+zrm+[GEN_SEP] lookahead prefix")
    ap.add_argument("--pinyin-prob", type=float, default=1.0, help="Probability of pinyin-cond per KD/clause sample (0.5 = dual-mode)")
    ap.add_argument("--init-bert-pinyin-slots", action="store_true", help="Map BERT [unused1..28] -> [PY_SEP],[GEN_SEP],[PY_a..z] in-place")
    ap.add_argument("--steps", type=int, default=2000)
    ap.add_argument("--warmup", type=int, default=100)
    ap.add_argument("--lr", type=float, default=2e-5)
    ap.add_argument("--wd", type=float, default=0.01)
    ap.add_argument("--grad-clip", type=float, default=1.0)
    ap.add_argument("--eval-every", type=int, default=100)
    ap.add_argument("--save-every", type=int, default=500)
    ap.add_argument("--val-frac", type=float, default=0.05)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--no-amp", action="store_true")
    args = ap.parse_args()

    from transformers import AutoModelForCausalLM

    torch.manual_seed(args.seed)
    np.random.seed(args.seed)
    rng = np.random.default_rng(args.seed)
    dev = torch.device("cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu")

    vocab, cls_id, unk_id, punct_ids, vocab_toks = load_vocab(args.vocab, args.init_bert_pinyin_slots)
    punct_t = torch.tensor(punct_ids, dtype=torch.long, device=dev)
    ds = DistillDataset(
        args.distill_data, vocab, cls_id, unk_id, args.val_frac, args.seed, args.ctx_chars, args.pinyin_cond
    )
    clause_ds = (
        ClauseDualData(args.clauses_tsv, args.charmap, vocab, cls_id, unk_id, args.ctx_chars, args.pinyin_prob if args.pinyin_cond else 0.0)
        if args.clauses_tsv
        else None
    )
    anchor = AnchorMmapData(args.anchor_data, vocab, cls_id, unk_id) if args.anchor_data else None
    sets_t = (
        torch.tensor(clause_ds.sets, dtype=torch.long, device=dev)
        if clause_ds is not None
        else (torch.tensor(anchor.sets, dtype=torch.long, device=dev) if anchor else None)
    )

    model = AutoModelForCausalLM.from_pretrained(args.init, attn_implementation="sdpa").to(dev)
    model.config.use_cache = False
    if args.init_bert_pinyin_slots and "[PY_SEP]" in vocab:
        with torch.no_grad():
            emb = model.get_input_embeddings().weight
            mean_e = emb[100:min(6800, emb.shape[0])].mean(dim=0)
            std_e = emb[100:min(6800, emb.shape[0])].std(dim=0) * 0.1
            for tid in range(1, 29):
                emb[tid] = mean_e + torch.randn_like(mean_e) * std_e
        model.config.nova_pinyin_cond = True
        model.config.nova_pinyin_sep_token = int(vocab["[PY_SEP]"])
        model.config.nova_gen_sep_token = int(vocab["[GEN_SEP]"])
    elif args.pinyin_cond and "[PY_SEP]" in vocab and "[GEN_SEP]" in vocab:
        model.config.nova_pinyin_cond = True
        model.config.nova_pinyin_sep_token = int(vocab["[PY_SEP]"])
        model.config.nova_gen_sep_token = int(vocab["[GEN_SEP]"])
    else:
        model.config.nova_pinyin_cond = False
    model.train()

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    log_f = open(out_dir / "train_log.jsonl", "a", encoding="utf-8")

    use_amp = (not args.no_amp) and dev.type in ("cuda", "mps")
    amp_dtype = torch.bfloat16 if (dev.type == "cuda" and torch.cuda.is_bf16_supported()) else torch.float16
    if dev.type == "mps":
        amp_dtype = torch.bfloat16

    n_layers = getattr(model.config, "n_layer", getattr(model.config, "num_hidden_layers", 0))
    d_model = getattr(model.config, "n_embd", getattr(model.config, "hidden_size", 0))
    print(
        f"train_distill: dev={dev} layers={n_layers} dim={d_model} ctx={args.ctx_chars} "
        f"pinyin_cond={args.pinyin_cond} py_prob={args.pinyin_prob} train={len(ds.train_rows)} val={len(ds.val_rows)} "
        f"clauses={len(clause_ds.rows) if clause_ds else 0} pretrain={args.pretrain_steps} kd_steps={args.steps}",
        file=sys.stderr,
        flush=True,
    )

    def save_ckpt(dst: Path):
        model.save_pretrained(dst)
        Path(dst / "vocab.txt").write_text("\n".join(vocab_toks) + "\n", encoding="utf-8")

    ckpt_pt = out_dir / "ckpt.pt"
    resume_phase = "pretrain" if (args.pretrain_steps > 0 and clause_ds is not None) else "kd"
    resume_step = 0
    best_s1 = -1.0
    if ckpt_pt.exists():
        st = torch.load(ckpt_pt, map_location="cpu", weights_only=False)
        model.load_state_dict(st["model"])
        resume_phase = st.get("phase", "kd")
        resume_step = int(st.get("step", 0))
        best_s1 = float(st.get("best_s1", -1.0))
        print(f"resumed from phase={resume_phase} step={resume_step} best_s1={best_s1:.4f}", file=sys.stderr, flush=True)

    # Phase A: Clean single-clause dual-mode warm-in (teaches exact 1:1 [PY_SEP]+zrm+[GEN_SEP] -> hanzi)
    if args.pretrain_steps > 0 and clause_ds is not None and resume_phase == "pretrain":
        opt_pre = torch.optim.AdamW(model.parameters(), lr=args.pretrain_lr, weight_decay=args.wd, betas=(0.9, 0.95))
        if ckpt_pt.exists():
            st = torch.load(ckpt_pt, map_location="cpu", weights_only=False)
            if st.get("phase") == "pretrain" and "opt" in st:
                opt_pre.load_state_dict(st["opt"])
        t_pre = time.time()
        pre_warm = min(300, max(50, args.pretrain_steps // 20))
        for step in range(resume_step + 1, args.pretrain_steps + 1):
            if step <= pre_warm:
                lr_now = args.pretrain_lr * (step / pre_warm)
            else:
                prog = (step - pre_warm) / max(1, args.pretrain_steps - pre_warm)
                lr_now = args.pretrain_lr * (0.1 + 0.9 * 0.5 * (1.0 + math.cos(math.pi * min(1.0, prog))))
            for pg in opt_pre.param_groups:
                pg["lr"] = lr_now
            cb = clause_ds.sample_batch(args.pretrain_bs, rng)
            opt_pre.zero_grad(set_to_none=True)
            with torch.autocast(device_type=dev.type, dtype=amp_dtype, enabled=use_amp):
                clm_l, homo_l = compute_anchor_loss(model, cb, sets_t, dev, args.homo_w)
                loss = clm_l + args.homo_w * homo_l
            loss.backward()
            if args.grad_clip > 0:
                torch.nn.utils.clip_grad_norm_(model.parameters(), args.grad_clip)
            opt_pre.step()
            if step == 1 or step % 200 == 0 or step == args.pretrain_steps:
                rec = dict(phase="pretrain", step=step, lr=round(lr_now, 7), clm=round(float(clm_l.detach()), 4),
                           homo=round(float(homo_l.detach()), 4), sec=round(time.time() - t_pre, 1))
                print(f"pretrain {step}/{args.pretrain_steps} {json.dumps(rec)}", file=sys.stderr, flush=True)
                log_f.write(json.dumps(rec) + "\n")
                log_f.flush()
            if args.eval_every > 0 and (step % max(1000, args.eval_every) == 0 or step == args.pretrain_steps):
                val = evaluate(model, ds, dev, args, punct_t)
                if val:
                    print(f"pretrain step={step} VAL {json.dumps(val)}", file=sys.stderr, flush=True)
                    log_f.write(json.dumps({"phase": "pretrain", "step": step, "val": val}) + "\n")
                    log_f.flush()
            if args.save_every > 0 and (step % max(2000, args.save_every) == 0 or step == args.pretrain_steps):
                torch.save({"phase": "pretrain" if step < args.pretrain_steps else "kd",
                            "step": step if step < args.pretrain_steps else 0,
                            "model": model.state_dict(), "opt": opt_pre.state_dict(), "best_s1": best_s1}, ckpt_pt)
        save_ckpt(out_dir / "post_pretrain")
        resume_phase = "kd"
        resume_step = 0

    opt = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=args.wd, betas=(0.9, 0.95))
    if ckpt_pt.exists():
        st = torch.load(ckpt_pt, map_location="cpu", weights_only=False)
        if st.get("phase") == "kd" and resume_step > 0 and "opt" in st:
            opt.load_state_dict(st["opt"])

    if resume_step == 0:
        val0 = evaluate(model, ds, dev, args, punct_t)
        if val0:
            print(f"step=0 VAL {json.dumps(val0)}", file=sys.stderr, flush=True)
            log_f.write(json.dumps({"step": 0, "val": val0}) + "\n")
            log_f.flush()

    t0 = time.time()
    kd_py_mode = "dual" if (args.pinyin_cond and 0.0 < args.pinyin_prob < 1.0) else ("on" if args.pinyin_cond else "off")
    for step in range(resume_step + 1, args.steps + 1):
        # Cosine LR with linear warmup
        if step <= args.warmup and args.warmup > 0:
            lr_now = args.lr * (step / args.warmup)
        else:
            prog = (step - args.warmup) / max(1, args.steps - args.warmup)
            lr_now = args.lr * (0.1 + 0.9 * 0.5 * (1.0 + math.cos(math.pi * min(1.0, prog))))
        for pg in opt.param_groups:
            pg["lr"] = lr_now

        pick = rng.integers(0, len(ds.train_rows), size=min(args.kd_bs, len(ds.train_rows)))
        kb = ds.make_batch([ds.train_rows[int(i)] for i in pick], args.wM, args.wT, args.temp, args.alpha, py_mode=kd_py_mode, rng=rng, dynamic_ctx=args.dynamic_ctx)
        ab = (
            clause_ds.sample_batch(args.anchor_bs, rng)
            if clause_ds is not None
            else (anchor.sample_batch(args.anchor_bs, rng, drop_ctx_prob=0.25 if args.dynamic_ctx else 0.0) if anchor else None)
        )

        opt.zero_grad(set_to_none=True)
        with torch.autocast(device_type=dev.type, dtype=amp_dtype, enabled=use_amp):
            kd_loss, kl, s1, t1, ag = compute_kd_loss(model, kb, dev, args.temp, args.student_eos_w, punct_t)
            loss = args.kd_w * kd_loss
            clm_v, homo_v = 0.0, 0.0
            if ab is not None:
                clm_l, homo_l = compute_anchor_loss(model, ab, sets_t, dev, args.homo_w)
                loss = loss + args.clm_w * clm_l + args.homo_w * homo_l
                clm_v, homo_v = float(clm_l.detach()), float(homo_l.detach())

        loss.backward()
        if args.grad_clip > 0:
            torch.nn.utils.clip_grad_norm_(model.parameters(), args.grad_clip)
        opt.step()

        if step == 1 or step % max(1, min(100, args.eval_every)) == 0 or step == args.steps:
            rec = dict(
                step=step,
                lr=round(lr_now, 8),
                loss=round(float(loss.detach()), 5),
                kl=round(float(kl), 5),
                s_top1=round(float(s1), 4),
                t_top1=round(float(t1), 4),
                agree=round(float(ag), 4),
                clm=round(clm_v, 4),
                homo=round(homo_v, 4),
                sec=round(time.time() - t0, 1),
            )
            print(f"step={step}/{args.steps} {json.dumps(rec)}", file=sys.stderr, flush=True)
            log_f.write(json.dumps(rec) + "\n")
            log_f.flush()

        if args.eval_every > 0 and (step % args.eval_every == 0 or step == args.steps):
            val = evaluate(model, ds, dev, args, punct_t)
            if val:
                print(f"step={step} VAL {json.dumps(val)}", file=sys.stderr, flush=True)
                log_f.write(json.dumps({"step": step, "val": val}) + "\n")
                log_f.flush()
                if val["student_top1"] > best_s1:
                    best_s1 = val["student_top1"]
                    save_ckpt(out_dir / "best")

        if args.save_every > 0 and step % args.save_every == 0:
            torch.save({"phase": "kd", "step": step, "model": model.state_dict(), "opt": opt.state_dict(), "best_s1": best_s1}, ckpt_pt)

    save_ckpt(out_dir / "final")
    log_f.close()
    print(f"train_distill: done -> {out_dir / 'final'} (export with nova-lm/tools/to_gguf.py)", file=sys.stderr)


if __name__ == "__main__":
    main()
