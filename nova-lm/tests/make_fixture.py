#!/usr/bin/env python3
"""Tiny F32 Llama/GQA GGUF plus independent Python BPE/token-span goldens.

Standard library only; no downloaded model, training checkout or GPU needed.
"""
import array
import random
import struct
import sys
from pathlib import Path

CASES = ["这个 CUDA kernel 的 L2 cache 命中率太低", "git rebase 后 CI 报 segfault",
         "这个 L2 cache miss", "中国人知道了", "a ab abc abcd abcde",
         "CUDA\t  kernel\u3000L2\r\ncache", "这个🐈的缓存", "[BOS] is ordinary text [EOS]"]
ASCII = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"
MERGES = ["a b", "ab c", "c a", "ca c", "cac h", "cach e", "k e", "ke r", "ker n", "kern e", "kerne l"]
TOKENS = ["[PAD]", "[UNK]", "[CLS]", "[EOS]", "[BOS]"] + sorted(set(ASCII + " \n" + "".join(CASES)) - set("\t\r\u3000🐈"))
TOKENS += [m.replace(" ", "") for m in MERGES]
IDS = {t: i for i, t in enumerate(TOKENS)}
RANK = {tuple(m.split()): i for i, m in enumerate(MERGES)}

def encode(text):
    pieces, i = [], 0
    while i < len(text):
        start = i
        if text[i] in ASCII:
            while i < len(text) and text[i] in ASCII:
                i += 1
            run = [(c, j, j + 1) for j, c in enumerate(text[start:i], start)]
            while True:
                pairs = [(RANK[(run[j][0], run[j + 1][0])], j) for j in range(len(run) - 1)
                         if (run[j][0], run[j + 1][0]) in RANK]
                if not pairs:
                    break
                _, j = min(pairs)
                run[j:j + 2] = [(run[j][0] + run[j + 1][0], run[j][1], run[j + 1][2])]
            pieces.extend((IDS[t], a, b) for t, a, b in run)
        else:
            c = text[i]
            i += 1
            if c in " \t\u3000":
                while i < len(text) and text[i] in " \t\u3000":
                    i += 1
                c = " "
            elif c == "\r":
                if i < len(text) and text[i] == "\n":
                    i += 1
                c = "\n"
            pieces.append((IDS.get(c, 1), start, i))
    return pieces

def string(s):
    b = s.encode("utf-8")
    return struct.pack("<Q", len(b)) + b

def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    metadata = [("general.architecture", 8, "llama"), ("llama.block_count", 4, 2),
                ("llama.embedding_length", 4, 32), ("llama.attention.head_count", 4, 4),
                ("llama.attention.head_count_kv", 4, 2), ("llama.context_length", 4, 512),
                ("llama.attention.layer_norm_rms_epsilon", 6, 1e-5),
                ("tokenizer.ggml.model", 8, "gpt2"), ("tokenizer.ggml.bos_token_id", 4, 4),
                ("tokenizer.ggml.unknown_token_id", 4, 1),
                ("tokenizer.ggml.tokens", 9, TOKENS), ("tokenizer.ggml.merges", 9, MERGES)]
    rng, tensors = random.Random(123), []
    def tensor(name, shape, norm=False):
        count = 1
        for dim in shape:
            count *= dim
        values = array.array("f", (1.0 if norm else rng.uniform(-0.1, 0.1) for _ in range(count)))
        if sys.byteorder != "little":
            values.byteswap()
        tensors.append((name, shape, values.tobytes()))
    tensor("token_embd.weight", (32, len(TOKENS)))
    tensor("output_norm.weight", (32,), True)
    for layer in range(2):
        prefix = f"blk.{layer}."
        for norm in ("attn_norm", "ffn_norm"):
            tensor(prefix + norm + ".weight", (32,), True)
        for name, shape in (("attn_q", (32, 32)), ("attn_k", (32, 16)), ("attn_v", (32, 16)),
                            ("attn_output", (32, 32)), ("ffn_gate", (32, 64)),
                            ("ffn_up", (32, 64)), ("ffn_down", (64, 32))):
            tensor(prefix + name + ".weight", shape)
    header = b"GGUF" + struct.pack("<IQQ", 3, len(tensors), len(metadata))
    for key, kind, value in metadata:
        header += string(key) + struct.pack("<I", kind)
        header += (string(value) if kind == 8 else struct.pack("<I", value) if kind == 4 else
                   struct.pack("<f", value) if kind == 6 else
                   struct.pack("<IQ", 8, len(value)) + b"".join(map(string, value)))
    data = bytearray()
    for name, shape, values in tensors:
        data.extend(b"\0" * (-len(data) % 32))
        header += string(name) + struct.pack("<I", len(shape))
        header += b"".join(struct.pack("<Q", d) for d in shape) + struct.pack("<IQ", 0, len(data))
        data.extend(values)
    (out / "tiny-llama.gguf").write_bytes(header + b"\0" * (-len(header) % 32) + data)
    def escape(text):
        return text.replace("\\", "\\\\").replace("\t", "\\t").replace("\r", "\\r").replace("\n", "\\n")
    with (out / "tokenizer-goldens.tsv").open("w", encoding="utf-8") as f:
        for text in CASES:
            pieces = encode(text)
            f.write(escape(text) + "\t" + ",".join(str(t) for t, _, _ in pieces) + "\t" +
                    ",".join(f"{a}:{b}" for _, a, b in pieces) + "\n")

if __name__ == "__main__":
    main()
