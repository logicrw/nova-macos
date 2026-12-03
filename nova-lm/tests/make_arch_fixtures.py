#!/usr/bin/env python3
"""Tiny F32 GGUF fixtures for the architectures TreeLM supports, loadable by TreeLM *and* libllama.

Usage: make_arch_fixtures.py OUT_DIR
Writes OUT_DIR/<model>.gguf for every model below plus OUT_DIR/arch-seqs.tsv (the shared token sequences:
one per line, comma separated ids).  tests/ref/llama_logprob_ref.cc turns each (model, sequences) pair into
tests/goldens/arch-<model>.tsv; test_arch.cc compares TreeLM against those goldens.

Standard library only.  All randomness comes from random.Random(seed), so the output is reproducible.
"""
import array
import random
import struct
import sys
from pathlib import Path

V = 300  # vocabulary: 256 byte tokens + 41 merged tokens + 3 control tokens
SEQ_LENGTHS = [1, 2, 5, 12, 20, 40, 33, 27]


def bytes_to_unicode():
    """GPT-2's byte -> printable character map (the 256 byte-level tokens)."""
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(0xA1, 0xAC + 1)) + list(range(0xAE, 0xFF + 1))
    cs, n = bs[:], 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return [chr(c) for _, c in sorted(zip(bs, cs))]


def vocab():
    toks = bytes_to_unicode()
    merges, seen = [], set(toks)
    for step in (3, 5, 11):
        for i in range(26):
            a, b = chr(ord("a") + i), chr(ord("a") + (i + step) % 26)
            if len(merges) < 41 and a + b not in seen:
                seen.add(a + b)
                merges.append(a + " " + b)
                toks.append(a + b)
    toks += ["<|endoftext|>", "<|im_start|>", "<|im_end|>"]
    assert len(toks) == V
    types = [1] * (V - 3) + [3] * 3
    return toks, merges, types


def string(s):
    b = s.encode("utf-8")
    return struct.pack("<Q", len(b)) + b


def kv(key, kind, value):
    out = string(key)
    if kind == "u32":
        return out + struct.pack("<II", 4, value)
    if kind == "f32":
        return out + struct.pack("<If", 6, value)
    if kind == "str":
        return out + struct.pack("<I", 8) + string(value)
    if kind == "arr_str":
        return out + struct.pack("<IIQ", 9, 8, len(value)) + b"".join(map(string, value))
    if kind == "arr_i32":
        return out + struct.pack("<IIQ", 9, 5, len(value)) + struct.pack("<%di" % len(value), *value)
    if kind == "arr_u32":
        return out + struct.pack("<IIQ", 9, 4, len(value)) + struct.pack("<%dI" % len(value), *value)
    raise ValueError(kind)


class Model:
    def __init__(self, arch, seed, pre):
        self.arch, self.rng, self.meta, self.tensors = arch, random.Random(seed), [], []
        toks, merges, types = vocab()
        self.pre = pre
        self.vocab = (toks, merges, types)

    def m(self, key, kind, value):
        self.meta.append((self.arch + "." + key if not key.startswith("general.") and not key.startswith("tokenizer.")
                          else key, kind, value))

    def rand(self, shape, lo=-0.2, hi=0.2):
        n = 1
        for d in shape:
            n *= d
        return [self.rng.uniform(lo, hi) for _ in range(n)]

    def norm(self, shape):
        n = 1
        for d in shape:
            n *= d
        return [1.0 + self.rng.uniform(-0.15, 0.15) for _ in range(n)]

    def add(self, name, shape, values):
        n = 1
        for d in shape:
            n *= d
        assert len(values) == n, (name, shape, len(values))
        self.tensors.append((name, tuple(shape), values))

    def write(self, path):
        toks, merges, types = self.vocab
        meta = [("general.architecture", "str", self.arch), ("general.name", "str", "nova-arch-fixture")] + self.meta + [
            ("tokenizer.ggml.model", "str", "gpt2"), ("tokenizer.ggml.pre", "str", self.pre),
            ("tokenizer.ggml.tokens", "arr_str", toks), ("tokenizer.ggml.token_type", "arr_i32", types),
            ("tokenizer.ggml.merges", "arr_str", merges), ("tokenizer.ggml.bos_token_id", "u32", V - 3),
            ("tokenizer.ggml.eos_token_id", "u32", V - 3), ("tokenizer.ggml.padding_token_id", "u32", V - 3)]
        header = b"GGUF" + struct.pack("<IQQ", 3, len(self.tensors), len(meta))
        for key, kind, value in meta:
            header += kv(key, kind, value)
        data = bytearray()
        for name, shape, values in self.tensors:
            data.extend(b"\0" * (-len(data) % 32))
            header += string(name) + struct.pack("<I", len(shape))
            header += b"".join(struct.pack("<Q", d) for d in shape) + struct.pack("<IQ", 0, len(data))
            arr = array.array("f", values)
            if sys.byteorder != "little":
                arr.byteswap()
            data.extend(arr.tobytes())
        Path(path).write_bytes(header + b"\0" * (-len(header) % 32) + data)


def tiny_gpt2():
    D, NH, L, FF, NPOS = 32, 4, 2, 64, 64
    M = Model("gpt2", 11, "default")
    M.m("context_length", "u32", NPOS); M.m("embedding_length", "u32", D); M.m("feed_forward_length", "u32", FF)
    M.m("block_count", "u32", L); M.m("attention.head_count", "u32", NH)
    M.m("attention.layer_norm_epsilon", "f32", 1e-5)
    M.add("token_embd.weight", (D, V), M.rand((D, V), -0.5, 0.5))
    M.add("position_embd.weight", (D, NPOS), M.rand((D, NPOS), -0.3, 0.3))
    M.add("output_norm.weight", (D,), M.norm((D,)))
    M.add("output_norm.bias", (D,), M.rand((D,), -0.1, 0.1))
    for l in range(L):
        p = "blk.%d." % l
        for n in ("attn_norm", "ffn_norm"):
            M.add(p + n + ".weight", (D,), M.norm((D,)))
            M.add(p + n + ".bias", (D,), M.rand((D,), -0.1, 0.1))
        for n, shp in (("attn_qkv", (D, 3 * D)), ("attn_output", (D, D)), ("ffn_up", (D, FF)), ("ffn_down", (FF, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
            M.add(p + n + ".bias", (shp[1],), M.rand((shp[1],), -0.1, 0.1))
    return M


def tiny_llama2():
    D, NH, NKV, L, FF = 32, 4, 2, 2, 64
    HD = D // NH
    M = Model("llama", 22, "default")
    M.m("context_length", "u32", 512); M.m("embedding_length", "u32", D); M.m("feed_forward_length", "u32", FF)
    M.m("block_count", "u32", L); M.m("attention.head_count", "u32", NH); M.m("attention.head_count_kv", "u32", NKV)
    M.m("attention.layer_norm_rms_epsilon", "f32", 1e-5); M.m("rope.freq_base", "f32", 10000.0)
    M.m("rope.dimension_count", "u32", HD)
    M.add("token_embd.weight", (D, V), M.rand((D, V), -0.5, 0.5))
    M.add("output_norm.weight", (D,), M.norm((D,)))
    M.add("output.weight", (D, V), M.rand((D, V), -0.5, 0.5))
    for l in range(L):
        p = "blk.%d." % l
        M.add(p + "attn_norm.weight", (D,), M.norm((D,)))
        for n, shp in (("attn_q", (D, NH * HD)), ("attn_k", (D, NKV * HD)), ("attn_v", (D, NKV * HD)),
                       ("attn_output", (NH * HD, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
        M.add(p + "ffn_norm.weight", (D,), M.norm((D,)))
        for n, shp in (("ffn_gate", (D, FF)), ("ffn_up", (D, FF)), ("ffn_down", (FF, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
    return M


def tiny_qwen2():
    D, NH, NKV, L, FF = 32, 4, 2, 2, 64
    HD = D // NH
    M = Model("qwen2", 33, "qwen2")
    M.m("context_length", "u32", 512); M.m("embedding_length", "u32", D); M.m("feed_forward_length", "u32", FF)
    M.m("block_count", "u32", L); M.m("attention.head_count", "u32", NH); M.m("attention.head_count_kv", "u32", NKV)
    M.m("attention.layer_norm_rms_epsilon", "f32", 1e-6); M.m("rope.freq_base", "f32", 1000000.0)
    M.add("token_embd.weight", (D, V), M.rand((D, V), -0.5, 0.5))
    M.add("output_norm.weight", (D,), M.norm((D,)))
    M.add("output.weight", (D, V), M.rand((D, V), -0.5, 0.5))
    for l in range(L):
        p = "blk.%d." % l
        M.add(p + "attn_norm.weight", (D,), M.norm((D,)))
        for n, shp in (("attn_q", (D, NH * HD)), ("attn_k", (D, NKV * HD)), ("attn_v", (D, NKV * HD))):
            M.add(p + n + ".weight", shp, M.rand(shp))
            M.add(p + n + ".bias", (shp[1],), M.rand((shp[1],), -0.6, 0.6))
        M.add(p + "attn_output.weight", (NH * HD, D), M.rand((NH * HD, D)))
        M.add(p + "ffn_norm.weight", (D,), M.norm((D,)))
        for n, shp in (("ffn_gate", (D, FF)), ("ffn_up", (D, FF)), ("ffn_down", (FF, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
    return M


def tiny_qwen3():
    D, NH, NKV, HD, L, FF = 32, 4, 2, 16, 2, 64
    M = Model("qwen3", 44, "qwen2")
    M.m("context_length", "u32", 512); M.m("embedding_length", "u32", D); M.m("feed_forward_length", "u32", FF)
    M.m("block_count", "u32", L); M.m("attention.head_count", "u32", NH); M.m("attention.head_count_kv", "u32", NKV)
    M.m("attention.key_length", "u32", HD); M.m("attention.value_length", "u32", HD)
    M.m("attention.layer_norm_rms_epsilon", "f32", 1e-6); M.m("rope.freq_base", "f32", 1000000.0)
    M.add("token_embd.weight", (D, V), M.rand((D, V), -0.5, 0.5))  # tied: no output.weight
    M.add("output_norm.weight", (D,), M.norm((D,)))
    for l in range(L):
        p = "blk.%d." % l
        M.add(p + "attn_norm.weight", (D,), M.norm((D,)))
        for n, shp in (("attn_q", (D, NH * HD)), ("attn_k", (D, NKV * HD)), ("attn_v", (D, NKV * HD)),
                       ("attn_output", (NH * HD, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
        # Wide spread so a missing or misplaced QK-norm changes the scores.
        M.add(p + "attn_q_norm.weight", (HD,), [M.rng.uniform(0.4, 1.8) for _ in range(HD)])
        M.add(p + "attn_k_norm.weight", (HD,), [M.rng.uniform(0.4, 1.8) for _ in range(HD)])
        M.add(p + "ffn_norm.weight", (D,), M.norm((D,)))
        for n, shp in (("ffn_gate", (D, FF)), ("ffn_up", (D, FF)), ("ffn_down", (FF, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
    return M


def tiny_qwen35(fused):
    D, L, FF = 32, 4, 64
    NH, NKV, HD, ROPE = 4, 2, 16, 8            # full attention layers
    S, HK, HV, KCONV = 8, 2, 4, 4              # DeltaNet: state size, k heads, v heads, conv kernel
    DINNER = S * HV
    CONV = 2 * S * HK + DINNER
    M = Model("qwen35", 55 if not fused else 55, "qwen35")  # same seed: both variants hold identical weights
    M.m("context_length", "u32", 512); M.m("embedding_length", "u32", D); M.m("feed_forward_length", "u32", FF)
    M.m("block_count", "u32", L); M.m("attention.head_count", "u32", NH); M.m("attention.head_count_kv", "u32", NKV)
    M.m("attention.key_length", "u32", HD); M.m("attention.value_length", "u32", HD)
    M.m("attention.layer_norm_rms_epsilon", "f32", 1e-6); M.m("rope.freq_base", "f32", 10000000.0)
    M.m("rope.dimension_count", "u32", ROPE); M.m("rope.dimension_sections", "arr_u32", [2, 1, 1, 0])
    M.m("full_attention_interval", "u32", 4)
    M.m("ssm.conv_kernel", "u32", KCONV); M.m("ssm.inner_size", "u32", DINNER); M.m("ssm.state_size", "u32", S)
    M.m("ssm.group_count", "u32", HK); M.m("ssm.time_step_rank", "u32", HV)
    M.add("token_embd.weight", (D, V), M.rand((D, V), -0.5, 0.5))  # tied
    M.add("output_norm.weight", (D,), M.norm((D,)))
    for l in range(L):
        p = "blk.%d." % l
        M.add(p + "attn_norm.weight", (D,), M.norm((D,)))
        M.add(p + "post_attention_norm.weight", (D,), M.norm((D,)))
        if (l + 1) % 4 != 0:  # Gated DeltaNet layer
            qkv = M.rand((D, CONV)); z = M.rand((D, DINNER))
            if fused:
                M.add(p + "attn_qkv_gate.weight", (D, CONV + DINNER), qkv + z)
            else:
                M.add(p + "attn_qkv.weight", (D, CONV), qkv)
                M.add(p + "attn_gate.weight", (D, DINNER), z)
            M.add(p + "ssm_conv1d.weight", (KCONV, CONV), M.rand((KCONV, CONV), -0.6, 0.6))
            M.add(p + "ssm_dt.bias", (HV,), M.rand((HV,), -0.5, 0.5))
            M.add(p + "ssm_a", (HV,), [-M.rng.uniform(0.2, 2.0) for _ in range(HV)])
            beta = M.rand((D, HV)); alpha = M.rand((D, HV))
            if fused:
                M.add(p + "ssm_beta_alpha.weight", (D, 2 * HV), beta + alpha)
            else:
                M.add(p + "ssm_beta.weight", (D, HV), beta)
                M.add(p + "ssm_alpha.weight", (D, HV), alpha)
            M.add(p + "ssm_norm.weight", (S,), M.norm((S,)))
            M.add(p + "ssm_out.weight", (DINNER, D), M.rand((DINNER, D)))
        else:  # gated full attention; attn_q packs [q_h, gate_h] per head
            M.add(p + "attn_q.weight", (D, 2 * NH * HD), M.rand((D, 2 * NH * HD)))
            M.add(p + "attn_k.weight", (D, NKV * HD), M.rand((D, NKV * HD)))
            M.add(p + "attn_v.weight", (D, NKV * HD), M.rand((D, NKV * HD)))
            M.add(p + "attn_output.weight", (NH * HD, D), M.rand((NH * HD, D)))
            M.add(p + "attn_q_norm.weight", (HD,), [M.rng.uniform(0.4, 1.8) for _ in range(HD)])
            M.add(p + "attn_k_norm.weight", (HD,), [M.rng.uniform(0.4, 1.8) for _ in range(HD)])
        for n, shp in (("ffn_gate", (D, FF)), ("ffn_up", (D, FF)), ("ffn_down", (FF, D))):
            M.add(p + n + ".weight", shp, M.rand(shp))
    return M


MODELS = {
    "tiny-gpt2": tiny_gpt2,
    "tiny-llama2": tiny_llama2,
    "tiny-qwen2": tiny_qwen2,
    "tiny-qwen3": tiny_qwen3,
    "tiny-qwen35": lambda: tiny_qwen35(False),
    "tiny-qwen35-fused": lambda: tiny_qwen35(True),
}


def sequences():
    rng = random.Random(2024)
    seqs = []
    for i, n in enumerate(SEQ_LENGTHS):
        if i == 4:
            seqs.append([7] * n)          # repeated token
        elif i == 7:
            seqs.append([(5 if k % 2 else 9) + 100 * (k % 3 == 0) for k in range(n)])  # periodic pattern
        else:
            seqs.append([rng.randrange(V) for _ in range(n)])
    return seqs


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    for name, build in MODELS.items():
        build().write(out / (name + ".gguf"))
    with (out / "arch-seqs.tsv").open("w") as f:
        for s in sequences():
            f.write(",".join(map(str, s)) + "\n")


if __name__ == "__main__":
    main()
