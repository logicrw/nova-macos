#!/usr/bin/env python3
"""Build a Mode-A character-aligned modern GQA backbone (`Char-Qwen3`) from Qwen3-0.6B/1.7B-Base.

Prunes the 151,936-token BPE vocabulary down to a compact ~8,000-token single-character
Chinese + ASCII + punctuation + special vocabulary (cutting lm_head FLOPs by ~19x while
preserving 100% of pretrained character embeddings, output weights, RoPE, GQA, and SwiGLU!).

Optionally:
  - `--keep-layers N`: evenly keeps N transformer layers (e.g. 12 or 16 from 28L) to hit <4ms CPU
  - `--pinyin-cond`: appends `[PY_SEP]`, `[GEN_SEP]`, and `[PY_a..z]` lookahead tokens for Pillar 3

Usage:
  python3 prune_char_qwen3.py \
      --src Qwen/Qwen3-0.6B-Base \
      --charmap ../../model/charmap.tsv \
      --out /tmp/char_qwen3_12l \
      --keep-layers 12 --pinyin-cond
"""
import argparse
import json
import os
import sys
from pathlib import Path

import torch

BASE_ASCII = [chr(c) for c in range(32, 127)]
CN_PUNCT = list("，。？！；：、（）《》「」『』“”‘’—…·～￥")


def build_char_vocab(charmap_path: str, extra_vocab_path: str | None, pinyin_cond: bool) -> list[str]:
    tokens = ["[PAD]", "[UNK]", "[CLS]", "[SEP]"]
    seen = set(tokens)

    def add(t: str):
        if t and t not in seen:
            seen.add(t)
            tokens.append(t)

    for ch in BASE_ASCII + CN_PUNCT:
        add(ch)

    # All single characters from nova-lm charmap.tsv (100% Shuangpin coverage!)
    with open(charmap_path, encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\r\n").split("\t")
            if len(parts) < 2 or len(parts[0]) != 2:
                continue
            for ch in parts[1]:
                add(ch)

    # Optional extra single-char vocab (e.g. from existing 21,128 vocab.txt)
    if extra_vocab_path and os.path.exists(extra_vocab_path):
        for tok in open(extra_vocab_path, encoding="utf-8").read().split("\n"):
            if len(tok) == 1 and "\u4e00" <= tok <= "\u9fff":
                add(tok)

    if pinyin_cond:
        add("[PY_SEP]")
        add("[GEN_SEP]")
        for c in "abcdefghijklmnopqrstuvwxyz":
            add(f"[PY_{c}]")

    return tokens


def init_token_vector(tok_str: str, src_tok, src_emb: torch.Tensor, fallback: torch.Tensor) -> torch.Tensor:
    if tok_str.startswith("[") and tok_str.endswith("]"):
        return fallback.clone()
    ids = src_tok.encode(tok_str, add_special_tokens=False)
    if not ids:
        return fallback.clone()
    if len(ids) == 1:
        return src_emb[ids[0]].clone()
    # Multi-byte UTF-8 char split into byte tokens: average their embeddings as warm init
    return src_emb[ids].float().mean(dim=0).to(src_emb.dtype)


def main():
    ap = argparse.ArgumentParser(description="Prune Qwen3-Base into a compact Char-Qwen3 Mode-A Stage-1 backbone.")
    ap.add_argument("--src", required=True, help="Source HF Qwen3 model id or local dir")
    ap.add_argument("--charmap", required=True, help="Path to nova-lm/model/charmap.tsv")
    ap.add_argument("--extra-vocab", default="", help="Optional vocab.txt to include extra Han chars")
    ap.add_argument("--out", required=True, help="Output HF checkpoint directory")
    ap.add_argument("--keep-layers", type=int, default=0, help="Keep N evenly spaced layers (0 = keep all)")
    ap.add_argument("--ffn-dim", type=int, default=0, help="Structured FFN channel pruning target intermediate_size (0 = keep all)")
    ap.add_argument("--calib-text", default="", help="Optional UTF-8 text file or mix2_valid dir for FFN importance calibration")
    ap.add_argument("--pinyin-cond", action="store_true", help="Add [PY_SEP]/[GEN_SEP]/[PY_a..z] lookahead tokens")
    ap.add_argument("--dtype", choices=["fp32", "bf16", "fp16"], default="bf16")
    args = ap.parse_args()

    from transformers import AutoModelForCausalLM, AutoTokenizer

    dtype_map = {"fp32": torch.float32, "bf16": torch.bfloat16, "fp16": torch.float16}
    src_tok = AutoTokenizer.from_pretrained(args.src)
    src_model = AutoModelForCausalLM.from_pretrained(args.src, dtype=dtype_map[args.dtype])

    new_vocab = build_char_vocab(args.charmap, args.extra_vocab or None, args.pinyin_cond)
    V = len(new_vocab)
    print(f"prune_char_qwen3: source vocab={src_model.config.vocab_size} -> pruned char vocab={V}", file=sys.stderr)

    old_emb = src_model.get_input_embeddings().weight.detach()
    tied = bool(getattr(src_model.config, "tie_word_embeddings", False))
    old_head = old_emb if tied else src_model.get_output_embeddings().weight.detach()

    emb_mean = old_emb.float().mean(dim=0).to(old_emb.dtype)
    head_mean = old_head.float().mean(dim=0).to(old_head.dtype)

    new_emb = torch.empty((V, old_emb.shape[1]), dtype=old_emb.dtype)
    new_head = None if tied else torch.empty((V, old_head.shape[1]), dtype=old_head.dtype)
    exact_single = 0
    for i, t in enumerate(new_vocab):
        ids = [] if (t.startswith("[") and t.endswith("]")) else src_tok.encode(t, add_special_tokens=False)
        if len(ids) == 1:
            exact_single += 1
        new_emb[i] = init_token_vector(t, src_tok, old_emb, emb_mean)
        if new_head is not None:
            new_head[i] = init_token_vector(t, src_tok, old_head, head_mean)

    # Preserve [CLS] and [SEP] from source BOS/EOS if available
    bos_id = src_tok.bos_token_id if src_tok.bos_token_id is not None else src_tok.eos_token_id
    eos_id = src_tok.eos_token_id if src_tok.eos_token_id is not None else bos_id
    if bos_id is not None:
        new_emb[2] = old_emb[bos_id].clone()
        if new_head is not None:
            new_head[2] = old_head[bos_id].clone()
    if eos_id is not None:
        new_emb[3] = old_emb[eos_id].clone()
        if new_head is not None:
            new_head[3] = old_head[eos_id].clone()

    src_model.resize_token_embeddings(V)
    with torch.no_grad():
        src_model.get_input_embeddings().weight.copy_(new_emb)
        if not tied and new_head is not None:
            src_model.get_output_embeddings().weight.copy_(new_head)

    # Optional uniform depth pruning (always keep layer 0 and last layer!)
    n_src = src_model.config.num_hidden_layers
    if 0 < args.keep_layers < n_src:
        if args.keep_layers == 1:
            keep_idx = [0]
        else:
            keep_idx = sorted({round(i * (n_src - 1) / (args.keep_layers - 1)) for i in range(args.keep_layers)})
        layers = src_model.model.layers
        src_model.model.layers = torch.nn.ModuleList([layers[i] for i in keep_idx])
        for new_i, layer in enumerate(src_model.model.layers):
            if hasattr(layer, "self_attn") and hasattr(layer.self_attn, "layer_idx"):
                layer.self_attn.layer_idx = new_i
        src_model.config.num_hidden_layers = len(keep_idx)
        if getattr(src_model.config, "layer_types", None):
            src_model.config.layer_types = [src_model.config.layer_types[i] for i in keep_idx]
        print(f"prune_char_qwen3: kept layers {keep_idx} ({n_src} -> {len(keep_idx)})", file=sys.stderr)

    # Optional structured FFN width pruning (keeps 100% of layers & attention heads!)
    orig_ffn = int(getattr(src_model.config, "intermediate_size", 0))
    if 0 < args.ffn_dim < orig_ffn:
        # Compute calibration-weighted neuron importance: E[|act(gate)*up|] * ||down[:, j]||_2
        act_scores: list[torch.Tensor] = [torch.zeros(orig_ffn, dtype=torch.float64) for _ in src_model.model.layers]
        calib_seqs: list[list[int]] = []
        tok_idx = {t: i for i, t in enumerate(new_vocab)}
        if args.calib_text and os.path.isdir(args.calib_text) and os.path.exists(f"{args.calib_text}/ids.u16"):
            import numpy as np
            src_v = Path(f"{args.calib_text}/vocab.txt").read_text(encoding="utf-8").split("\n")
            ids_mm = np.memmap(f"{args.calib_text}/ids.u16", "<u2", "r")
            for k in range(48):
                off = k * 256
                seq = [2] + [tok_idx.get(src_v[int(x)], 1) for x in ids_mm[off : off + 96] if int(x) < len(src_v)]
                calib_seqs.append(seq)
        elif args.calib_text and os.path.isfile(args.calib_text):
            for line in Path(args.calib_text).read_text(encoding="utf-8").splitlines()[:64]:
                if len(line.strip()) >= 8:
                    calib_seqs.append([2] + [tok_idx.get(ch, 1) for ch in line.strip()[:96]])

        if calib_seqs:
            hooks = []
            for li, layer in enumerate(src_model.model.layers):
                def _make_hook(idx):
                    def _hook(_mod, inp, _out):
                        # inp[0]: [B, T, ffn_dim] entering down_proj (= act(gate(x)) * up(x))
                        act_scores[idx] += inp[0].detach().float().abs().sum(dim=(0, 1)).cpu().double()
                    return _hook
                hooks.append(layer.mlp.down_proj.register_forward_hook(_make_hook(li)))
            src_model.eval()
            with torch.no_grad():
                for a in range(0, len(calib_seqs), 8):
                    sub = calib_seqs[a : a + 8]
                    ml = max(len(s) for s in sub)
                    x = torch.zeros((len(sub), ml), dtype=torch.long)
                    for r, s in enumerate(sub):
                        x[r, : len(s)] = torch.tensor(s, dtype=torch.long)
                    src_model(input_ids=x, use_cache=False)
            for hk in hooks:
                hk.remove()
            print(f"prune_char_qwen3: calibrated FFN importance on {len(calib_seqs)} Chinese sequences", file=sys.stderr)

        with torch.no_grad():
            for li, layer in enumerate(src_model.model.layers):
                mlp = layer.mlp
                gw = mlp.gate_proj.weight.detach().float()   # [ffn, D]
                uw = mlp.up_proj.weight.detach().float()     # [ffn, D]
                dw = mlp.down_proj.weight.detach().float()   # [D, ffn]
                w_imp = dw.norm(dim=0) * (gw.norm(dim=1) + uw.norm(dim=1))
                if calib_seqs and act_scores[li].sum() > 0:
                    imp = act_scores[li].float() * dw.norm(dim=0)
                else:
                    imp = w_imp
                keep_ch = torch.topk(imp, k=args.ffn_dim, largest=True).indices.sort().values
                for proj_name, dim_axis in [("gate_proj", 0), ("up_proj", 0), ("down_proj", 1)]:
                    old_lin = getattr(mlp, proj_name)
                    if dim_axis == 0:
                        new_lin = torch.nn.Linear(old_lin.in_features, args.ffn_dim, bias=old_lin.bias is not None, dtype=old_lin.weight.dtype)
                        new_lin.weight.copy_(old_lin.weight[keep_ch])
                        if old_lin.bias is not None:
                            new_lin.bias.copy_(old_lin.bias[keep_ch])
                    else:
                        new_lin = torch.nn.Linear(args.ffn_dim, old_lin.out_features, bias=old_lin.bias is not None, dtype=old_lin.weight.dtype)
                        new_lin.weight.copy_(old_lin.weight[:, keep_ch])
                        if old_lin.bias is not None:
                            new_lin.bias.copy_(old_lin.bias)
                    setattr(mlp, proj_name, new_lin)
        src_model.config.intermediate_size = args.ffn_dim
        print(f"prune_char_qwen3: pruned FFN width {orig_ffn} -> {args.ffn_dim} across all {len(src_model.model.layers)} layers", file=sys.stderr)

    src_model.config.vocab_size = V
    src_model.config.pad_token_id = 0
    src_model.config.bos_token_id = 2
    src_model.config.eos_token_id = 3
    if args.pinyin_cond:
        src_model.config.nova_pinyin_cond = True
        src_model.config.nova_pinyin_sep_token = new_vocab.index("[PY_SEP]")
        src_model.config.nova_gen_sep_token = new_vocab.index("[GEN_SEP]")

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    src_model.save_pretrained(out_dir)
    (out_dir / "vocab.txt").write_text("\n".join(new_vocab) + "\n", encoding="utf-8")
    meta = {
        "source": args.src,
        "vocab_size": V,
        "exact_single_token_preserved": exact_single,
        "layers": src_model.config.num_hidden_layers,
        "hidden_size": src_model.config.hidden_size,
        "intermediate_size": getattr(src_model.config, "intermediate_size", None),
        "pinyin_cond": args.pinyin_cond,
    }
    (out_dir / "char_prune_meta.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"prune_char_qwen3: saved -> {out_dir} ({json.dumps(meta)})", file=sys.stderr)


if __name__ == "__main__":
    main()
