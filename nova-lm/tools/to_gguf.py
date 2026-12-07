#!/usr/bin/env python3
"""Convert HF GPT2LMHeadModel (with BERT char vocab) -> F32 GGUF (arch gpt2) for Nova Mode A.

Zero external dependencies for .safetensors models and --check-only (uses numpy automatically if
installed for speed; only needs torch when loading legacy pytorch_model.bin).

Supports:
  - model.safetensors / sharded model.safetensors.index.json (F32, F16, BF16)
  - pytorch_model.bin / sharded pytorch_model.bin.index.json
  - config.json hyperparameters (n_head, layer_norm_epsilon, special token IDs)
  - tied and untied lm_head.weight (+ optional lm_head.bias)
  - Mode A vocab validation + charmap.tsv single-character coverage check

Usage:
  python3 to_gguf.py <hf_snapshot_dir> <out.gguf> [--vocab vocab.txt] [--charmap charmap.tsv]
  python3 to_gguf.py <hf_snapshot_dir> --check-only [--charmap charmap.tsv]
"""
from __future__ import annotations

import argparse
import array
import json
import math
import struct
import sys
from pathlib import Path

DEFAULT_CHARMAP = Path(__file__).resolve().parent.parent / "model" / "charmap.tsv"
GGUF_ALIGN = 32


def _try_numpy():
    try:
        import numpy as np
        if hasattr(np, "ndarray"):
            return np
    except ImportError:
        pass
    return None


class Tensor:
    """Lightweight F32 tensor wrapper backed by numpy.ndarray or stdlib array('f')."""

    def __init__(self, shape: tuple[int, ...], data):
        self.shape = tuple(int(d) for d in shape)
        self.data = data  # np.ndarray (float32, C-contiguous) or array.array('f')

    @property
    def nbytes(self) -> int:
        n = 1
        for d in self.shape:
            n *= d
        return n * 4

    def transpose_2d(self) -> "Tensor":
        if len(self.shape) != 2:
            raise ValueError(f"transpose_2d requires 2D tensor, got {self.shape}")
        rows, cols = self.shape
        np = _try_numpy()
        if np is not None and isinstance(self.data, np.ndarray):
            return Tensor((cols, rows), np.ascontiguousarray(self.data.T, dtype="<f4"))
        src = self.data
        out = array.array("f", [0.0]) * (rows * cols)
        for r in range(rows):
            base = r * cols
            for c in range(cols):
                out[c * rows + r] = src[base + c]
        return Tensor((cols, rows), out)

    def add_scalar(self, delta: float) -> "Tensor":
        np = _try_numpy()
        if np is not None and isinstance(self.data, np.ndarray):
            return Tensor(self.shape, np.ascontiguousarray(self.data + np.float32(delta), dtype="<f4"))
        return Tensor(self.shape, array.array("f", (v + delta for v in self.data)))

    def equal_to(self, other: "Tensor") -> bool:
        if self.shape != other.shape:
            return False
        np = _try_numpy()
        if np is not None and isinstance(self.data, np.ndarray) and isinstance(other.data, np.ndarray):
            return bool(np.array_equal(self.data, other.data))
        return self.to_le_f32_bytes() == other.to_le_f32_bytes()

    def to_le_f32_bytes(self) -> bytes:
        np = _try_numpy()
        if np is not None and isinstance(self.data, np.ndarray):
            return np.ascontiguousarray(self.data, dtype="<f4").tobytes()
        arr = self.data
        if sys.byteorder != "little":
            arr = array.array("f", arr)
            arr.byteswap()
        return arr.tobytes()


def _gguf_str(s: str) -> bytes:
    b = s.encode("utf-8")
    return struct.pack("<Q", len(b)) + b


def _gguf_kv(key: str, kind: str, value) -> bytes:
    out = _gguf_str(key)
    if kind == "u32":
        return out + struct.pack("<II", 4, int(value))
    if kind == "f32":
        return out + struct.pack("<If", 6, float(value))
    if kind == "str":
        return out + struct.pack("<I", 8) + _gguf_str(str(value))
    if kind == "arr_str":
        return out + struct.pack("<IIQ", 9, 8, len(value)) + b"".join(_gguf_str(v) for v in value)
    if kind == "arr_i32":
        return out + struct.pack("<IIQ", 9, 5, len(value)) + struct.pack(f"<{len(value)}i", *value)
    raise ValueError(f"unsupported GGUF kv kind: {kind}")


def write_gguf_f32(dst: Path, meta: list[tuple[str, str, object]], tensors: list[tuple[str, Tensor]]) -> None:
    """Write a standard GGUF v3 F32 file (32-byte aligned) using stdlib only."""
    header = bytearray(b"GGUF" + struct.pack("<IQQ", 3, len(tensors), len(meta)))
    for key, kind, value in meta:
        header.extend(_gguf_kv(key, kind, value))

    offset = 0
    prepared: list[tuple[Tensor, int]] = []
    for name, tensor in tensors:
        pad = (-offset) % GGUF_ALIGN
        offset += pad
        # GGUF stores dimensions in ggml order (innermost first = reversed row-major shape).
        ggml_dims = tuple(reversed(tensor.shape))
        header.extend(_gguf_str(name))
        header.extend(struct.pack("<I", len(ggml_dims)))
        for d in ggml_dims:
            header.extend(struct.pack("<Q", d))
        header.extend(struct.pack("<IQ", 0, offset))  # GGML_TYPE_F32 = 0
        prepared.append((tensor, pad))
        offset += tensor.nbytes

    header_pad = (-len(header)) % GGUF_ALIGN
    dst.parent.mkdir(parents=True, exist_ok=True)
    with dst.open("wb") as f:
        f.write(header)
        if header_pad:
            f.write(b"\0" * header_pad)
        for tensor, pad in prepared:
            if pad:
                f.write(b"\0" * pad)
            f.write(tensor.to_le_f32_bytes())


def _decode_safetensors_buffer(raw: bytes, dtype: str, shape: tuple[int, ...]) -> Tensor:
    np = _try_numpy()
    if np is not None:
        if dtype == "F32":
            arr = np.frombuffer(raw, dtype="<f4").reshape(shape).copy()
        elif dtype == "F16":
            arr = np.frombuffer(raw, dtype="<f2").astype(np.float32).reshape(shape)
        elif dtype == "BF16":
            u32 = np.frombuffer(raw, dtype="<u2").astype(np.uint32) << 16
            arr = u32.view("<f4").reshape(shape).copy()
        else:
            raise ValueError(f"unsupported safetensors dtype {dtype!r}")
        return Tensor(shape, np.ascontiguousarray(arr, dtype="<f4"))

    n = 1
    for d in shape:
        n *= d
    if dtype == "F32":
        arr = array.array("f")
        arr.frombytes(raw)
        if sys.byteorder != "little":
            arr.byteswap()
    elif dtype == "F16":
        arr = array.array("f", struct.unpack(f"<{n}e", raw))
    elif dtype == "BF16":
        u16 = array.array("H")
        u16.frombytes(raw)
        if sys.byteorder != "little":
            u16.byteswap()
        u32 = array.array("I", (v << 16 for v in u16))
        if sys.byteorder != "little":
            u32.byteswap()
        arr = array.array("f")
        arr.frombytes(u32.tobytes())
        if sys.byteorder != "little":
            arr.byteswap()
    else:
        raise ValueError(f"unsupported safetensors dtype {dtype!r}")
    return Tensor(shape, arr)


def read_safetensors_file(path: Path) -> dict[str, Tensor]:
    out: dict[str, Tensor] = {}
    with path.open("rb") as f:
        hdr_len = struct.unpack("<Q", f.read(8))[0]
        header = json.loads(f.read(hdr_len).decode("utf-8"))
        data_base = 8 + hdr_len
        for name, info in header.items():
            if name == "__metadata__":
                continue
            # Skip static causal-mask buffers stored by older HF GPT-2 checkpoints (e.g. U8/BOOL attn.bias).
            if name.endswith(".attn.bias") or name.endswith(".attn.masked_bias"):
                continue
            start, end = info["data_offsets"]
            f.seek(data_base + start)
            raw = f.read(end - start)
            out[name] = _decode_safetensors_buffer(raw, info["dtype"], tuple(info["shape"]))
    return out


def load_config(src: Path) -> dict:
    cfg_path = src / "config.json"
    if not cfg_path.exists():
        return {}
    return json.loads(cfg_path.read_text(encoding="utf-8"))


def load_vocab(src: Path, vocab_override: Path | None) -> tuple[list[str], str, list[str]]:
    """Return (tokens, source_label, warnings)."""
    warnings: list[str] = []
    if vocab_override is not None:
        vpath = vocab_override
    elif (src / "vocab.txt").exists():
        vpath = src / "vocab.txt"
    elif (src / "tokenizer.json").exists():
        vpath = src / "tokenizer.json"
    else:
        raise FileNotFoundError(f"neither vocab.txt nor tokenizer.json found in {src}")

    if vpath.suffix == ".json":
        data = json.loads(vpath.read_text(encoding="utf-8"))
        model = data.get("model", {})
        vocab_map = model.get("vocab", {})
        if isinstance(vocab_map, dict):
            id_to_tok = {int(i): t for t, i in vocab_map.items()}
        elif isinstance(vocab_map, list):
            id_to_tok = {i: (item[0] if isinstance(item, list) else item) for i, item in enumerate(vocab_map)}
        else:
            raise ValueError(f"unsupported tokenizer.json vocab format in {vpath}")
        for added in data.get("added_tokens", []):
            id_to_tok[int(added["id"])] = added["content"]
        max_id = max(id_to_tok)
        tokens = [id_to_tok.get(i, f"[UNUSED_ID_{i}]") for i in range(max_id + 1)]
        if model.get("type") == "BPE" and model.get("merges"):
            warnings.append("tokenizer.json contains BPE merges; Mode A requires a char-aligned vocab (BertTokenizer)")
        return tokens, vpath.name, warnings

    # Do NOT use splitlines(): BERT Chinese vocab token 343 is U+2028 (LINE SEPARATOR).
    raw = vpath.read_text(encoding="utf-8").split("\n")
    if raw and raw[-1] == "":
        raw.pop()
    return raw, vpath.name, warnings


def normalize_vocab(tokens: list[str], target_size: int) -> tuple[list[str], list[str]]:
    warnings: list[str] = []
    out = list(tokens)
    if len(out) > target_size:
        warnings.append(f"vocab truncated from {len(out)} to embedding rows {target_size}")
        out = out[:target_size]
    elif len(out) < target_size:
        warnings.append(f"vocab padded from {len(out)} to embedding rows {target_size}")
        used = set(out)
        for i in range(len(out), target_size):
            tok = f"[UNUSED_PAD_{i}]"
            while tok in used:
                tok += "_"
            used.add(tok)
            out.append(tok)

    seen: set[str] = set()
    dups = 0
    for i, t in enumerate(out):
        if t in seen:
            dups += 1
            repl = f"[DUP_{i}_{t}]"
            while repl in seen:
                repl += "_"
            out[i] = repl
            seen.add(repl)
        else:
            seen.add(t)
    if dups:
        warnings.append(f"renamed {dups} duplicate vocab token(s) so MixedTokenizer(CharOnly) accepts the table")
    return out, warnings


def resolve_special_id(tokens: list[str], names: list[str], fallback: int | None) -> int | None:
    index = {t: i for i, t in enumerate(tokens)}
    for name in names:
        if name in index:
            return index[name]
    if isinstance(fallback, int) and 0 <= fallback < len(tokens):
        return fallback
    return None


def check_charmap_coverage(tokens: list[str], charmap_path: Path) -> tuple[int, int, list[str]]:
    vocab_set = set(tokens)
    chars: list[str] = []
    seen: set[str] = set()
    for line in charmap_path.read_text(encoding="utf-8").splitlines():
        if not line or "\t" not in line:
            continue
        _, chs = line.split("\t", 1)
        for ch in chs.strip():
            if ch not in seen:
                seen.add(ch)
                chars.append(ch)
    missing = [ch for ch in chars if ch not in vocab_set]
    return len(chars) - len(missing), len(chars), missing


def load_state_dict(src: Path) -> dict[str, Tensor]:
    def load_safetensors(files: list[Path]) -> dict[str, Tensor]:
        merged: dict[str, Tensor] = {}
        for f in files:
            merged.update(read_safetensors_file(f))
        return merged

    def load_torch_bins(files: list[Path]) -> dict[str, Tensor]:
        import torch

        np = _try_numpy()
        merged: dict[str, Tensor] = {}
        for f in files:
            sd = torch.load(f, map_location="cpu", weights_only=True)
            for k, v in sd.items():
                t = v.detach().cpu().float().contiguous()
                if np is not None:
                    merged[k] = Tensor(tuple(t.shape), np.ascontiguousarray(t.numpy(), dtype="<f4"))
                else:
                    arr = array.array("f", t.view(-1).tolist())
                    merged[k] = Tensor(tuple(t.shape), arr)
        return merged

    st_single = src / "model.safetensors"
    st_index = src / "model.safetensors.index.json"
    pt_single = src / "pytorch_model.bin"
    pt_index = src / "pytorch_model.bin.index.json"

    if st_single.exists():
        return load_safetensors([st_single])
    if st_index.exists():
        wm = json.loads(st_index.read_text(encoding="utf-8"))["weight_map"]
        shards = sorted({src / name for name in wm.values()})
        return load_safetensors(shards)
    if pt_single.exists():
        return load_torch_bins([pt_single])
    if pt_index.exists():
        wm = json.loads(pt_index.read_text(encoding="utf-8"))["weight_map"]
        shards = sorted({src / name for name in wm.values()})
        return load_torch_bins(shards)
    raise FileNotFoundError(
        f"no model.safetensors, pytorch_model.bin, or sharded index found in {src}"
    )


def orient_2d(tensor: Tensor, expected_rows: int, expected_cols: int, name: str) -> Tensor:
    """Ensure ggml [out, in] (row-major shape [expected_rows, expected_cols])."""
    if tensor.shape == (expected_cols, expected_rows):
        return tensor.transpose_2d()
    if tensor.shape == (expected_rows, expected_cols):
        return tensor
    raise ValueError(
        f"{name}: unexpected shape {tensor.shape}, expected ({expected_cols}, {expected_rows}) or ({expected_rows}, {expected_cols})"
    )


def main() -> int:
    ap = argparse.ArgumentParser(description="Convert HF GPT-2 (BERT char vocab) to Nova Mode A F32 GGUF")
    ap.add_argument("src", type=Path, help="HuggingFace model directory")
    ap.add_argument("dst", type=Path, nargs="?", help="Output F32 GGUF path (omit with --check-only)")
    ap.add_argument("--vocab", type=Path, default=None, help="Explicit vocab.txt or tokenizer.json path")
    ap.add_argument("--charmap", type=Path, default=None, help="charmap.tsv path for Han coverage audit")
    ap.add_argument("--no-charmap", action="store_true", help="Skip charmap.tsv coverage audit")
    ap.add_argument("--check-only", action="store_true", help="Audit config/vocab/charmap only (stdlib only)")
    ap.add_argument("--strict", action="store_true", help="Fail if warnings or <95%% charmap coverage occur")
    args = ap.parse_args()

    if not args.check_only and args.dst is None:
        ap.error("dst is required unless --check-only is set")

    src: Path = args.src.expanduser()
    cfg = load_config(src)
    tokens, vocab_src, warnings = load_vocab(src, args.vocab.expanduser() if args.vocab else None)

    model_type = cfg.get("model_type") or "gpt2"
    if model_type == "gemma3_text":
        model_type = "gemma3"
    if model_type not in ("gpt2", "qwen3", "qwen2", "llama", "gemma3"):
        warnings.append(f"config.json model_type={model_type!r} (expected gpt2/qwen3/qwen2/llama/gemma3)")

    if cfg.get("vocab_size"):
        tokens, norm_warn = normalize_vocab(tokens, int(cfg["vocab_size"]))
        warnings.extend(norm_warn)

    bos_id = resolve_special_id(tokens, ["[CLS]", "[BOS]"], cfg.get("bos_token_id"))
    eos_id = resolve_special_id(tokens, ["[SEP]", "[EOS]"], cfg.get("eos_token_id"))
    unk_id = resolve_special_id(tokens, ["[UNK]"], cfg.get("unk_token_id"))
    if bos_id is None:
        warnings.append("no [CLS]/[BOS] or valid bos_token_id found; MixedTokenizer::root_token_id() will fail")

    charmap_path = None
    if not args.no_charmap:
        if args.charmap is not None:
            charmap_path = args.charmap.expanduser()
        elif DEFAULT_CHARMAP.exists():
            charmap_path = DEFAULT_CHARMAP

    print(
        f"model={src} arch={model_type or 'gpt2?'} vocab={len(tokens)} ({vocab_src}) "
        f"bos={bos_id} eos={eos_id} unk={unk_id}"
    )
    if cfg:
        if model_type == "gpt2":
            print(
                f"config: layers={cfg.get('n_layer')} dim={cfg.get('n_embd')} heads={cfg.get('n_head')} "
                f"ctx={cfg.get('n_positions', cfg.get('n_ctx'))} eps={cfg.get('layer_norm_epsilon', 1e-5)}"
            )
        else:
            print(
                f"config: layers={cfg.get('num_hidden_layers')} dim={cfg.get('hidden_size')} "
                f"heads={cfg.get('num_attention_heads')}/{cfg.get('num_key_value_heads')} "
                f"head_dim={cfg.get('head_dim')} ctx={cfg.get('max_position_embeddings')} "
                f"rms_eps={cfg.get('rms_norm_eps', 1e-6)}"
            )

    low_coverage = False
    if charmap_path is not None:
        covered, total, missing = check_charmap_coverage(tokens, charmap_path)
        pct = 100.0 * covered / total if total else 0.0
        print(f"charmap ({charmap_path.name}): {covered}/{total} Han chars covered ({pct:.2f}%)")
        if missing:
            sample = "".join(missing[:30])
            suffix = "..." if len(missing) > 30 else ""
            print(f"  missing ({len(missing)}): {sample}{suffix}")
        if pct < 95.0:
            low_coverage = True
            warnings.append(f"charmap coverage {pct:.2f}% < 95%; Mode A beam will skip uncovered chars")

    for wmsg in warnings:
        print(f"WARN: {wmsg}", file=sys.stderr)

    if args.check_only:
        return 1 if (args.strict and (warnings or low_coverage)) else 0
    if args.strict and (warnings or low_coverage):
        return 1

    raw_sd = load_state_dict(src)
    lm_head_w = raw_sd.get("lm_head.weight")
    lm_head_b = raw_sd.get("lm_head.bias")

    if model_type in ("qwen3", "qwen2", "llama", "gemma3"):
        is_gemma3 = model_type == "gemma3"
        embed = raw_sd["model.embed_tokens.weight"]
        V, D = embed.shape
        nl = 1 + max(int(k.split(".")[2]) for k in raw_sd if k.startswith("model.layers."))
        n_head = int(cfg["num_attention_heads"])
        n_kv_head = int(cfg.get("num_key_value_heads", n_head))
        q0 = raw_sd["model.layers.0.self_attn.q_proj.weight"]
        head_dim = int(cfg.get("head_dim") or (q0.shape[0] // n_head))
        ffn_len = raw_sd["model.layers.0.mlp.up_proj.weight"].shape[0]
        npos = int(cfg.get("max_position_embeddings", 4096))
        rms_eps = float(cfg.get("rms_norm_eps", 1e-6))
        default_theta = 1000000.0 if model_type in ("qwen2", "qwen3", "gemma3") else 10000.0
        rope_cfg = cfg.get("rope_parameters") or cfg.get("rope_scaling") or {}
        rope_theta = float(cfg.get("rope_theta") or rope_cfg.get("rope_theta") or default_theta)
        rope_kind = rope_cfg.get("rope_type") or rope_cfg.get("type") or "default"
        rope_freqs = None
        if rope_kind == "longrope":
            orig = int(rope_cfg.get("original_max_position_embeddings") or npos)
            factor = float(rope_cfg.get("factor") or npos / orig)
            attn = rope_cfg.get("attention_factor")
            if attn is None:
                attn = 1.0 if factor <= 1.0 else math.sqrt(1 + math.log(factor) / math.log(orig))
            short = [float(v) for v in rope_cfg["short_factor"]]
            if float(attn) != 1.0:
                raise SystemExit(f"longrope attention_factor={attn} is not supported")
            if npos > orig and short != [float(v) for v in rope_cfg["long_factor"]]:
                raise SystemExit("longrope long_factor beyond original_max_position_embeddings is not supported")
            if len(short) != head_dim // 2:
                raise SystemExit(f"longrope short_factor has {len(short)} entries, expected {head_dim // 2}")
            rope_freqs = Tensor((len(short),), array.array("f", short))
        elif rope_kind != "default":
            raise SystemExit(f"unsupported rope_type {rope_kind!r}")

        tokens, post_warn = normalize_vocab(tokens, V)
        for wmsg in post_warn:
            print(f"WARN: {wmsg}", file=sys.stderr)
        bos_id = resolve_special_id(tokens, ["[CLS]", "[BOS]"], cfg.get("bos_token_id"))
        eos_id = resolve_special_id(tokens, ["[SEP]", "[EOS]"], cfg.get("eos_token_id"))
        unk_id = resolve_special_id(tokens, ["[UNK]"], cfg.get("unk_token_id"))

        tied = True
        if lm_head_w is not None:
            tied = lm_head_w.equal_to(embed)
            print(f"lm_head tied to token_embd: {'yes' if tied else 'no (writing output.weight)'}")

        meta: list[tuple[str, str, object]] = [
            ("general.architecture", "str", model_type),
            ("general.file_type", "u32", 0),
            (f"{model_type}.context_length", "u32", npos),
            (f"{model_type}.embedding_length", "u32", D),
            (f"{model_type}.feed_forward_length", "u32", ffn_len),
            (f"{model_type}.block_count", "u32", nl),
            (f"{model_type}.attention.head_count", "u32", n_head),
            (f"{model_type}.attention.head_count_kv", "u32", n_kv_head),
            (f"{model_type}.attention.key_length", "u32", head_dim),
            (f"{model_type}.attention.value_length", "u32", head_dim),
            (f"{model_type}.attention.layer_norm_rms_epsilon", "f32", rms_eps),
            (f"{model_type}.rope.freq_base", "f32", rope_theta),
            (f"{model_type}.rope.dimension_count", "u32", head_dim),
            ("tokenizer.ggml.model", "str", "gpt2"),
            ("tokenizer.ggml.pre", "str", "default"),
            ("tokenizer.ggml.tokens", "arr_str", tokens),
            ("tokenizer.ggml.token_type", "arr_i32", [1] * len(tokens)),
            ("tokenizer.ggml.merges", "arr_str", ["[ CLS]"]),
        ]
        if is_gemma3:
            meta.append(("gemma3.rope.freq_base_local", "f32", float(cfg.get("rope_local_base_freq", 10000.0))))
            meta.append(("gemma3.attention.sliding_window", "u32", int(cfg.get("sliding_window", 512))))
            meta.append(("gemma3.attention.sliding_window_pattern", "u32", int(cfg.get("_sliding_window_pattern", 6))))
        if bos_id is not None:
            meta.append(("tokenizer.ggml.bos_token_id", "u32", bos_id))
        if eos_id is not None:
            meta.append(("tokenizer.ggml.eos_token_id", "u32", eos_id))
        if unk_id is not None:
            meta.append(("tokenizer.ggml.unknown_token_id", "u32", unk_id))
        if model_type == "llama":
            meta.append(("nova.rope.type", "str", "neox"))
        if cfg.get("nova_pinyin_cond"):
            meta.append(("nova.pinyin_cond", "u32", 1))
            meta.append(("nova.pinyin_sep_token", "u32", int(cfg["nova_pinyin_sep_token"])))
            meta.append(("nova.gen_sep_token", "u32", int(cfg["nova_gen_sep_token"])))

        def norm_w(t: Tensor) -> Tensor:
            # Gemma3 RMSNorm multiplies by (1 + weight); bake +1 into GGUF matching llama.cpp.
            return t.add_scalar(1.0) if is_gemma3 else t

        tensors: list[tuple[str, Tensor]] = [("token_embd.weight", embed)]
        if rope_freqs is not None:
            tensors.append(("rope_freqs.weight", rope_freqs))
        for i in range(nl):
            p = f"model.layers.{i}."
            tensors.append((f"blk.{i}.attn_norm.weight", norm_w(raw_sd[p + "input_layernorm.weight"])))
            tensors.append((f"blk.{i}.attn_q.weight", raw_sd[p + "self_attn.q_proj.weight"]))
            tensors.append((f"blk.{i}.attn_k.weight", raw_sd[p + "self_attn.k_proj.weight"]))
            tensors.append((f"blk.{i}.attn_v.weight", raw_sd[p + "self_attn.v_proj.weight"]))
            for hf_b, gg_b in [
                ("self_attn.q_proj.bias", "attn_q.bias"),
                ("self_attn.k_proj.bias", "attn_k.bias"),
                ("self_attn.v_proj.bias", "attn_v.bias"),
                ("self_attn.o_proj.bias", "attn_output.bias"),
            ]:
                if p + hf_b in raw_sd:
                    tensors.append((f"blk.{i}.{gg_b}", raw_sd[p + hf_b]))
            for hf_n, gg_n in [
                ("self_attn.q_norm.weight", "attn_q_norm.weight"),
                ("self_attn.k_norm.weight", "attn_k_norm.weight"),
            ]:
                if p + hf_n in raw_sd:
                    tensors.append((f"blk.{i}.{gg_n}", norm_w(raw_sd[p + hf_n])))
            tensors.append((f"blk.{i}.attn_output.weight", raw_sd[p + "self_attn.o_proj.weight"]))
            if is_gemma3:
                tensors.append((f"blk.{i}.post_attention_norm.weight", norm_w(raw_sd[p + "post_attention_layernorm.weight"])))
                tensors.append((f"blk.{i}.ffn_norm.weight", norm_w(raw_sd[p + "pre_feedforward_layernorm.weight"])))
                tensors.append((f"blk.{i}.post_ffw_norm.weight", norm_w(raw_sd[p + "post_feedforward_layernorm.weight"])))
            else:
                tensors.append((f"blk.{i}.ffn_norm.weight", norm_w(raw_sd[p + "post_attention_layernorm.weight"])))
            tensors.append((f"blk.{i}.ffn_gate.weight", raw_sd[p + "mlp.gate_proj.weight"]))
            tensors.append((f"blk.{i}.ffn_up.weight", raw_sd[p + "mlp.up_proj.weight"]))
            tensors.append((f"blk.{i}.ffn_down.weight", raw_sd[p + "mlp.down_proj.weight"]))

        tensors.append(("output_norm.weight", norm_w(raw_sd["model.norm.weight"])))
        if not tied and lm_head_w is not None:
            tensors.append(("output.weight", lm_head_w))
        if lm_head_b is not None:
            tensors.append(("output.bias", lm_head_b))

        dst: Path = args.dst.expanduser()
        write_gguf_f32(dst, meta, tensors)
        print(
            f"wrote {dst} arch={model_type} layers={nl} dim={D} heads={n_head}/{n_kv_head} "
            f"hd={head_dim} ffn={ffn_len} vocab={V}"
        )
        return 0

    sd = {
        k.removeprefix("transformer."): v
        for k, v in raw_sd.items()
        if k not in ("lm_head.weight", "lm_head.bias")
    }

    V, D = sd["wte.weight"].shape
    npos = sd["wpe.weight"].shape[0]
    nl = 1 + max(int(k.split(".")[1]) for k in sd if k.startswith("h."))
    n_head = int(cfg.get("n_head") or (D // 64))
    if D % n_head != 0:
        raise ValueError(f"embedding dim {D} not divisible by n_head {n_head}")
    eps = float(cfg.get("layer_norm_epsilon", 1e-5))

    c_fc0 = sd["h.0.mlp.c_fc.weight"]
    ffn_len = c_fc0.shape[1] if c_fc0.shape[0] == D else c_fc0.shape[0]

    tokens, post_warn = normalize_vocab(tokens, V)
    for wmsg in post_warn:
        print(f"WARN: {wmsg}", file=sys.stderr)
    bos_id = resolve_special_id(tokens, ["[CLS]", "[BOS]"], cfg.get("bos_token_id"))
    eos_id = resolve_special_id(tokens, ["[SEP]", "[EOS]"], cfg.get("eos_token_id"))
    unk_id = resolve_special_id(tokens, ["[UNK]"], cfg.get("unk_token_id"))

    tied = True
    if lm_head_w is not None:
        tied = lm_head_w.equal_to(sd["wte.weight"])
        print(f"lm_head tied to wte: {'yes' if tied else 'no (writing output.weight)'}")

    meta: list[tuple[str, str, object]] = [
        ("general.architecture", "str", "gpt2"),
        ("general.file_type", "u32", 0),  # ALL_F32
        ("gpt2.context_length", "u32", npos),
        ("gpt2.embedding_length", "u32", D),
        ("gpt2.feed_forward_length", "u32", ffn_len),
        ("gpt2.block_count", "u32", nl),
        ("gpt2.attention.head_count", "u32", n_head),
        ("gpt2.attention.layer_norm_epsilon", "f32", eps),
        ("tokenizer.ggml.model", "str", "gpt2"),
        ("tokenizer.ggml.pre", "str", "default"),
        ("tokenizer.ggml.tokens", "arr_str", tokens),
        ("tokenizer.ggml.token_type", "arr_i32", [1] * len(tokens)),  # NORMAL = 1
        ("tokenizer.ggml.merges", "arr_str", ["[ CLS]"]),  # sentinel recognized by MixedTokenizer as CharOnly
    ]
    if bos_id is not None:
        meta.append(("tokenizer.ggml.bos_token_id", "u32", bos_id))
    if eos_id is not None:
        meta.append(("tokenizer.ggml.eos_token_id", "u32", eos_id))
    if unk_id is not None:
        meta.append(("tokenizer.ggml.unknown_token_id", "u32", unk_id))
    if cfg.get("nova_pinyin_cond"):
        meta.append(("nova.pinyin_cond", "u32", 1))
        meta.append(("nova.pinyin_sep_token", "u32", int(cfg["nova_pinyin_sep_token"])))
        meta.append(("nova.gen_sep_token", "u32", int(cfg["nova_gen_sep_token"])))

    tensors: list[tuple[str, Tensor]] = []

    def put(name: str, t: Tensor) -> None:
        tensors.append((name, t))

    put("token_embd.weight", sd["wte.weight"])
    put("position_embd.weight", sd["wpe.weight"])
    # HF GPT2 Conv1D stores [in, out]; ggml expects [out, in].
    for i in range(nl):
        p = f"h.{i}."
        for hf, gg in [("ln_1", "attn_norm"), ("ln_2", "ffn_norm")]:
            put(f"blk.{i}.{gg}.weight", sd[p + hf + ".weight"])
            put(f"blk.{i}.{gg}.bias", sd[p + hf + ".bias"])
        put(f"blk.{i}.attn_qkv.weight", orient_2d(sd[p + "attn.c_attn.weight"], 3 * D, D, p + "attn.c_attn.weight"))
        put(f"blk.{i}.attn_qkv.bias", sd[p + "attn.c_attn.bias"])
        put(f"blk.{i}.attn_output.weight", sd[p + "attn.c_proj.weight"].transpose_2d())
        put(f"blk.{i}.attn_output.bias", sd[p + "attn.c_proj.bias"])
        put(f"blk.{i}.ffn_up.weight", orient_2d(sd[p + "mlp.c_fc.weight"], ffn_len, D, p + "mlp.c_fc.weight"))
        put(f"blk.{i}.ffn_up.bias", sd[p + "mlp.c_fc.bias"])
        put(f"blk.{i}.ffn_down.weight", orient_2d(sd[p + "mlp.c_proj.weight"], D, ffn_len, p + "mlp.c_proj.weight"))
        put(f"blk.{i}.ffn_down.bias", sd[p + "mlp.c_proj.bias"])

    put("output_norm.weight", sd["ln_f.weight"])
    put("output_norm.bias", sd["ln_f.bias"])
    if not tied and lm_head_w is not None:
        put("output.weight", lm_head_w)
    if lm_head_b is not None:
        put("output.bias", lm_head_b)

    dst: Path = args.dst.expanduser()
    write_gguf_f32(dst, meta, tensors)
    print(f"wrote {dst} layers={nl} dim={D} heads={n_head} ffn={ffn_len} vocab={V}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
