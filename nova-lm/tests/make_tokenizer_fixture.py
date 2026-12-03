#!/usr/bin/env python3
"""Tiny vocab-only GGUF fixtures for ByteLevelBpe (Qwen2/3/3.5) and SentencePiece (Llama-2/MiniCPM).

Usage: make_tokenizer_fixture.py OUT_DIR
Writes OUT_DIR/tiny-bytebpe.gguf, OUT_DIR/tiny-spm.gguf, and OUT_DIR/tokenizer-cases.tsv.
Standard library only.
"""
import struct
import sys
from pathlib import Path

CASES = [
    "今天我们去中国",
    "你好，世界！",
    "Hello world! It's 2026.",
    "don't you're we'll I've I'm he'd",
    "  leading and   multiple   spaces  ",
    "line1\nline2\r\n\tindented",
    "中文 English 12345 混合测试！",
    "今天工作很开心🚀🎉",
    "生僻字测试：龘靐齉",
    "<|endoftext|> literal text",
    "a-b_c.d/e:f",
    "",
]


def bytes_to_unicode():
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(0xA1, 0xAC + 1)) + list(range(0xAE, 0xFF + 1))
    cs, n = bs[:], 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return {b: chr(c) for b, c in zip(bs, cs)}


def escape(text):
    return text.replace("\\", "\\\\").replace("\t", "\\t").replace("\r", "\\r").replace("\n", "\\n")


def string(s):
    b = s.encode("utf-8")
    return struct.pack("<Q", len(b)) + b


def kv(key, kind, value):
    out = string(key)
    if kind == "u32":
        return out + struct.pack("<II", 4, value)
    if kind == "f32":
        return out + struct.pack("<If", 6, value)
    if kind == "bool":
        return out + struct.pack("<IB", 7, 1 if value else 0)
    if kind == "str":
        return out + struct.pack("<I", 8) + string(value)
    if kind == "arr_str":
        return out + struct.pack("<IIQ", 9, 8, len(value)) + b"".join(map(string, value))
    if kind == "arr_i32":
        return out + struct.pack("<IIQ", 9, 5, len(value)) + struct.pack("<%di" % len(value), *value)
    if kind == "arr_f32":
        return out + struct.pack("<IIQ", 9, 6, len(value)) + struct.pack("<%df" % len(value), *value)
    raise ValueError(kind)


def write_gguf(path, meta):
    header = b"GGUF" + struct.pack("<IQQ", 3, 0, len(meta))
    for k, kind, v in meta:
        header += kv(k, kind, v)
    Path(path).write_bytes(header + b"\0" * (-len(header) % 32))


def make_bytebpe(path):
    b2u = bytes_to_unicode()
    toks = [b2u[b] for b in range(256)]
    seen = set(toks)
    merges = []

    def add_word(s):
        syms = [b2u[b] for b in s.encode("utf-8")]
        while len(syms) > 1:
            pair = syms[0] + syms[1]
            if pair not in seen:
                seen.add(pair)
                merges.append(syms[0] + " " + syms[1])
                toks.append(pair)
            syms = [pair] + syms[2:]

    for w in ["今天", "我们", "中国", "世界", "你好", "工作", "开心", "中文", "测试",
              "Hello", " world", " world", "ing", "tion", "leading", " spaces", "English", "text"]:
        add_word(w)
    eos_id = len(toks)
    toks += ["<|endoftext|>", "<|im_start|>", "<|im_end|>"]
    types = [1] * eos_id + [3, 3, 3]
    meta = [
        ("general.architecture", "str", "qwen2"),
        ("tokenizer.ggml.model", "str", "gpt2"),
        ("tokenizer.ggml.pre", "str", "qwen2"),
        ("tokenizer.ggml.tokens", "arr_str", toks),
        ("tokenizer.ggml.token_type", "arr_i32", types),
        ("tokenizer.ggml.merges", "arr_str", merges),
        ("tokenizer.ggml.eos_token_id", "u32", eos_id),
    ]
    write_gguf(path, meta)


def make_spm(path):
    toks = ["<unk>", "<s>", "</s>"]
    scores = [0.0, 0.0, 0.0]
    types = [2, 3, 3]
    for b in range(256):
        toks.append("<0x%02X>" % b)
        scores.append(0.0)
        types.append(6)  # BYTE
    pieces = [
        ("▁", -1.0), ("今", -2.0), ("天", -2.0), ("我", -2.0), ("们", -2.0),
        ("去", -2.0), ("中", -2.0), ("国", -2.0), ("你", -2.0), ("好", -2.0),
        ("世", -2.0), ("界", -2.0), ("今天", -0.5), ("我们", -0.5), ("中国", -0.5),
        ("你好", -0.5), ("世界", -0.5), ("▁今天", -0.2), ("▁Hello", -0.3), ("▁world", -0.3),
        ("H", -3.0), ("e", -3.0), ("l", -3.0), ("o", -3.0), ("w", -3.0), ("r", -3.0), ("d", -3.0),
        ("He", -1.5), ("Hel", -1.2), ("Hell", -1.0), ("Hello", -0.6),
        ("wo", -1.5), ("wor", -1.2), ("worl", -1.0), ("world", -0.6),
        ("!", -2.0), ("，", -2.0), ("！", -2.0), ("1", -2.0), ("2", -2.0), ("3", -2.0),
    ]
    for p, sc in pieces:
        toks.append(p)
        scores.append(sc)
        types.append(1)
    meta = [
        ("general.architecture", "str", "llama"),
        ("tokenizer.ggml.model", "str", "llama"),
        ("tokenizer.ggml.tokens", "arr_str", toks),
        ("tokenizer.ggml.scores", "arr_f32", scores),
        ("tokenizer.ggml.token_type", "arr_i32", types),
        ("tokenizer.ggml.unknown_token_id", "u32", 0),
        ("tokenizer.ggml.bos_token_id", "u32", 1),
        ("tokenizer.ggml.eos_token_id", "u32", 2),
        ("tokenizer.ggml.add_space_prefix", "bool", True),
    ]
    write_gguf(path, meta)


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    make_bytebpe(out / "tiny-bytebpe.gguf")
    make_spm(out / "tiny-spm.gguf")
    with (out / "tokenizer-cases.tsv").open("w", encoding="utf-8") as f:
        for c in CASES:
            f.write(escape(c) + "\n")


if __name__ == "__main__":
    main()
