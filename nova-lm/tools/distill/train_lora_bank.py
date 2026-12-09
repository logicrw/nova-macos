#!/usr/bin/env python3
"""Sentence-Level Routed LoRA Expert Bank Trainer & GGUF Exporter (Pillar 4).

Trains lightweight rank-r LoRA adapters on `attn_out` and `ffn_down` for each domain
(e.g. tech, chat, formal, medical, legal) while keeping the base Stage-1 model frozen,
and packs all domain experts into a single sidecar `lora_bank.gguf` loadable by
`TreeLM::load_lora_bank()` (<0.1 ms overhead, 100% sparse across the whole beam!).

Tensor layout in `lora_bank.gguf` (matches `tree_lm.h` ggml_mul_mat convention):
  - Metadata:
      nova.lora.domains : string[] (e.g. ["tech", "chat", "formal"])
      nova.lora.rank    : uint32
      nova.lora.alpha   : float32
  - Tensors (F32, 2D [ne0, ne1] in ggml order == (ne1, ne0) in NumPy/C-order):
      lora.<domain>.blk.<l>.attn_out.a : ggml [in_dim, rank]  (NumPy [rank, in_dim])
      lora.<domain>.blk.<l>.attn_out.b : ggml [rank, out_dim] (NumPy [out_dim, rank])
      lora.<domain>.blk.<l>.ffn_down.a : ggml [ff_dim, rank]  (NumPy [rank, ff_dim])
      lora.<domain>.blk.<l>.ffn_down.b : ggml [rank, out_dim] (NumPy [out_dim, rank])

Usage:
  # Train one or more domain adapters and pack into lora_bank.gguf:
  python3 train_lora_bank.py \
      --init /path/to/G136k/step_136000 \
      --vocab /path/to/vocab.txt \
      --domain tech=/tmp/tech_scored.jsonl \
      --domain chat=/tmp/chat_scored.jsonl \
      --rank 16 --alpha 16 --steps 400 --out /tmp/lora_bank.gguf
"""
from __future__ import annotations

import argparse
import json
import math
import struct
import sys
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

GGUF_MAGIC = b"GGUF"
GGUF_VERSION = 3
GGUF_ALIGN = 32
GGUF_TYPE_UINT32 = 4
GGUF_TYPE_FLOAT32 = 6
GGUF_TYPE_STRING = 8
GGUF_TYPE_ARRAY = 9
GGML_TYPE_F32 = 0


def _pack_str(s: str) -> bytes:
    b = s.encode("utf-8")
    return struct.pack("<Q", len(b)) + b


def write_lora_bank_gguf(out_path: Path, domains: list[str], rank: int, alpha: float, tensors: dict[str, np.ndarray]):
    """Write a clean GGUF v3 file with domain metadata and F32 LoRA tensors."""
    kv = bytearray()
    # 1. nova.lora.domains (string array)
    kv += _pack_str("nova.lora.domains")
    kv += struct.pack("<IIQ", GGUF_TYPE_ARRAY, GGUF_TYPE_STRING, len(domains))
    for d in domains:
        kv += _pack_str(d)
    # 2. nova.lora.rank (uint32)
    kv += _pack_str("nova.lora.rank")
    kv += struct.pack("<II", GGUF_TYPE_UINT32, int(rank))
    # 3. nova.lora.alpha (float32)
    kv += _pack_str("nova.lora.alpha")
    kv += struct.pack("<If", GGUF_TYPE_FLOAT32, float(alpha))
    n_kv = 3

    names = sorted(tensors.keys())
    tinfo = bytearray()
    blobs = []
    offset = 0
    for name in names:
        arr = np.ascontiguousarray(tensors[name], dtype="<f4")
        assert arr.ndim == 2, f"{name} must be 2D"
        # ggml ne[0] = arr.shape[1] (cols / in_dim), ne[1] = arr.shape[0] (rows / out_dim)
        ne0, ne1 = arr.shape[1], arr.shape[0]
        tinfo += _pack_str(name)
        tinfo += struct.pack("<IQQIQ", 2, ne0, ne1, GGML_TYPE_F32, offset)
        raw = arr.tobytes()
        pad = (-len(raw)) % GGUF_ALIGN
        blobs.append(raw + b"\x00" * pad)
        offset += len(raw) + pad

    header = bytearray()
    header += GGUF_MAGIC
    header += struct.pack("<IQQ", GGUF_VERSION, len(names), n_kv)
    header += kv
    header += tinfo
    pad_hdr = (-len(header)) % GGUF_ALIGN
    header += b"\x00" * pad_hdr

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(header)
        for b in blobs:
            f.write(b)


class LinearLoRA(nn.Module):
    """Drop-in LoRA wrapper for Conv1D (GPT-2) or nn.Linear (Qwen3/Llama) output projections."""

    def __init__(self, base: nn.Module, in_dim: int, out_dim: int, rank: int, alpha: float):
        super().__init__()
        self.base = base
        for p in self.base.parameters():
            p.requires_grad_(False)
        self.scale = float(alpha) / float(rank)
        self.lora_a = nn.Parameter(torch.empty(rank, in_dim))
        self.lora_b = nn.Parameter(torch.zeros(out_dim, rank))
        nn.init.kaiming_uniform_(self.lora_a, a=math.sqrt(5))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out = self.base(x)
        delta = F.linear(F.linear(x, self.lora_a.to(x.dtype)), self.lora_b.to(x.dtype))
        return out + delta * self.scale


def attach_lora(model: nn.Module, rank: int, alpha: float) -> list[tuple[int, str, LinearLoRA]]:
    """Attach LoRA wrappers to attn_out and ffn_down of every transformer block."""
    attached: list[tuple[int, str, LinearLoRA]] = []
    if hasattr(model, "transformer") and hasattr(model.transformer, "h"):
        # GPT-2 style (Conv1D: weight shape [in_dim, out_dim])
        for l, blk in enumerate(model.transformer.h):
            w_attn = blk.attn.c_proj.weight
            la = LinearLoRA(blk.attn.c_proj, w_attn.shape[0], w_attn.shape[1], rank, alpha)
            blk.attn.c_proj = la
            attached.append((l, "attn_out", la))

            w_ffn = blk.mlp.c_proj.weight
            lf = LinearLoRA(blk.mlp.c_proj, w_ffn.shape[0], w_ffn.shape[1], rank, alpha)
            blk.mlp.c_proj = lf
            attached.append((l, "ffn_down", lf))
    elif hasattr(model, "model") and hasattr(model.model, "layers"):
        # Qwen3 / Llama style (nn.Linear: weight shape [out_dim, in_dim])
        for l, blk in enumerate(model.model.layers):
            w_attn = blk.self_attn.o_proj.weight
            la = LinearLoRA(blk.self_attn.o_proj, w_attn.shape[1], w_attn.shape[0], rank, alpha)
            blk.self_attn.o_proj = la
            attached.append((l, "attn_out", la))

            w_ffn = blk.mlp.down_proj.weight
            lf = LinearLoRA(blk.mlp.down_proj, w_ffn.shape[1], w_ffn.shape[0], rank, alpha)
            blk.mlp.down_proj = lf
            attached.append((l, "ffn_down", lf))
    else:
        raise ValueError(f"Unsupported model architecture: {type(model)}")
    return attached


def main():
    ap = argparse.ArgumentParser(description="Train domain-routed LoRA expert bank and export lora_bank.gguf.")
    ap.add_argument("--init", required=True, help="Frozen base Stage-1 checkpoint dir (GPT-2 or Char-Qwen3)")
    ap.add_argument("--vocab", required=True, help="Path to vocab.txt")
    ap.add_argument("--domain", action="append", required=True, help="domain=scored.jsonl (repeatable)")
    ap.add_argument("--out", required=True, help="Output lora_bank.gguf path")
    ap.add_argument("--rank", type=int, default=16)
    ap.add_argument("--alpha", type=float, default=16.0)
    ap.add_argument("--steps", type=int, default=400)
    ap.add_argument("--bs", type=int, default=16)
    ap.add_argument("--lr", type=float, default=2e-4)
    ap.add_argument("--temp", type=float, default=1.25)
    ap.add_argument("--alpha-gold", type=float, default=0.15)
    ap.add_argument("--wM", type=float, default=0.65)
    ap.add_argument("--wT", type=float, default=1.0)
    ap.add_argument("--ctx-chars", type=int, default=30)
    ap.add_argument("--seed", type=int, default=42)
    args = ap.parse_args()

    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import train_distill as td
    from transformers import AutoModelForCausalLM

    dev = torch.device("cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu")
    vocab, cls_id, unk_id, punct_ids = td.load_vocab(args.vocab)
    punct_t = torch.tensor(punct_ids, dtype=torch.long, device=dev)

    domains: list[str] = []
    all_tensors: dict[str, np.ndarray] = {}

    for spec in args.domain:
        if "=" not in spec:
            raise ValueError(f"Expected domain=path, got {spec}")
        dom, data_path = spec.split("=", 1)
        domains.append(dom)
        torch.manual_seed(args.seed)
        rng = np.random.default_rng(args.seed)

        model = AutoModelForCausalLM.from_pretrained(args.init)
        for p in model.parameters():
            p.requires_grad_(False)
        attached = attach_lora(model, args.rank, args.alpha)
        model.to(dev)
        lora_params = [p for _, _, m in attached for p in (m.lora_a, m.lora_b)]
        opt = torch.optim.AdamW(lora_params, lr=args.lr, weight_decay=0.01)

        ds = td.DistillDataset(data_path, vocab, cls_id, unk_id, val_frac=0.05, seed=args.seed)
        t0 = time.time()
        print(f"train_lora_bank[{dom}]: train={len(ds.train_rows)} rank={args.rank} steps={args.steps}", file=sys.stderr)
        model.train()
        for step in range(1, args.steps + 1):
            pick = rng.integers(0, len(ds.train_rows), size=min(args.bs, len(ds.train_rows)))
            kb = ds.make_batch([ds.train_rows[int(i)] for i in pick], args.wM, args.wT, args.temp, args.alpha_gold)
            opt.zero_grad(set_to_none=True)
            loss, kl, s1, t1, ag = td.compute_kd_loss(model, kb, dev, args.temp, 0.25, punct_t)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(lora_params, 1.0)
            opt.step()
            if step == 1 or step % max(1, args.steps // 5) == 0 or step == args.steps:
                print(
                    f"  [{dom}] step={step}/{args.steps} kl={float(kl):.4f} s1={float(s1):.3f} agree={float(ag):.3f} ({time.time()-t0:.1f}s)",
                    file=sys.stderr,
                    flush=True,
                )

        for l, kind, mod in attached:
            all_tensors[f"lora.{dom}.blk.{l}.{kind}.a"] = mod.lora_a.detach().float().cpu().numpy()
            all_tensors[f"lora.{dom}.blk.{l}.{kind}.b"] = mod.lora_b.detach().float().cpu().numpy()

    out_path = Path(args.out)
    write_lora_bank_gguf(out_path, domains, args.rank, args.alpha, all_tensors)
    print(f"train_lora_bank: wrote {out_path} ({len(domains)} domains, {len(all_tensors)} tensors)", file=sys.stderr)


if __name__ == "__main__":
    main()
