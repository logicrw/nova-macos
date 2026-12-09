#!/usr/bin/env python3
"""Extract clean (context<=180, gold_clause, zrm_code) rows for Stage-1 distillation.

Supports two input modes:
  1. Plain UTF-8 text corpus (one document per line, split into Han clauses on punctuation)
  2. Existing retrain mmap stream directory (`ids.u16`, `docs.i8`, `vocab.txt`)

Always applies strict anti-leakage filtering against all provided eval TSV files
(matching after norm: 的/地/得 -> 的, 她/它 -> 他, dropping any matching clause).

Usage:
  python3 prepare_clauses.py --input corpus.txt --out clauses.tsv \
      --charmap ../../model/charmap.tsv --exclude-eval eval0.gold.tsv ...
  python3 prepare_clauses.py --mmap-dir /path/to/mix2_valid --limit 500 --out clauses.tsv \
      --charmap ../../model/charmap.tsv --exclude-eval nova-eval-full.tsv
"""
import argparse
import array
import os
import random
import re
import struct
import sys
from pathlib import Path

HAN_RE = re.compile(r"^[\u4e00-\u9fff]+$")
SPLIT_RE = re.compile(r"[，。？！；：、,\.?!;:\n\r\t\(\)（）《》「」『』“”\"'—…\s]+")

# ZRM (自然码) Shuangpin table matching nova-schema/zrm.yaml & prep.py
ZRM_INIT = {
    "zh": "v", "ch": "i", "sh": "u",
    "b": "b", "p": "p", "m": "m", "f": "f", "d": "d", "t": "t", "n": "n", "l": "l",
    "g": "g", "k": "k", "h": "h", "j": "j", "q": "q", "x": "x", "r": "r",
    "z": "z", "c": "c", "s": "s", "y": "y", "w": "w",
}
ZRM_FIN = {
    "a": "a", "o": "o", "e": "e", "i": "i", "u": "u", "v": "v",
    "ai": "l", "ei": "z", "ui": "v", "ao": "k", "ou": "b", "iu": "q",
    "ie": "x", "ve": "t", "ue": "t", "er": "e",
    "an": "j", "en": "f", "in": "n", "un": "p", "vn": "p",
    "ang": "h", "eng": "g", "ing": "y", "ong": "s",
    "ia": "w", "iao": "c", "ian": "m", "iang": "d", "iong": "s",
    "ua": "w", "uo": "o", "uai": "y", "uan": "r", "uang": "d", "van": "r",
}
ZRM_ZERO = {
    "a": "aa", "o": "oo", "e": "ee", "ai": "ai", "ei": "ei", "ao": "ao", "ou": "ou",
    "an": "an", "en": "en", "er": "er", "ang": "ah", "eng": "eg",
}


def norm_text(s: str) -> str:
    return (
        s.replace("地", "的")
        .replace("得", "的")
        .replace("她", "他")
        .replace("它", "他")
        .strip()
    )


def py_to_zrm(py: str) -> str | None:
    py = py.strip().lower().replace("ü", "v")
    if not py:
        return None
    if py in ZRM_ZERO:
        return ZRM_ZERO[py]
    for init in ("zh", "ch", "sh"):
        if py.startswith(init):
            fin = py[2:]
            f = ZRM_FIN.get(fin)
            return (ZRM_INIT[init] + f) if f else None
    init, fin = py[0], py[1:]
    if init in ZRM_INIT:
        if init in ("j", "q", "x", "y") and fin.startswith("u"):
            if fin == "u":
                fin = "u"
            elif fin == "ue":
                fin = "ue"
            elif fin == "uan":
                fin = "van"
            elif fin == "un":
                fin = "vn"
        f = ZRM_FIN.get(fin)
        return (ZRM_INIT[init] + f) if f else None
    return None


def load_charmap(path: str) -> tuple[dict[str, set[str]], dict[str, str]]:
    code_chars: dict[str, set[str]] = {}
    char_default: dict[str, str] = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\r\n").split("\t")
            if len(parts) < 2 or len(parts[0]) != 2:
                continue
            code, chars = parts[0], parts[1]
            s = code_chars.setdefault(code, set())
            for ch in chars:
                s.add(ch)
                if ch not in char_default:
                    char_default[ch] = code
    return code_chars, char_default


def load_word_readings(path: str | None) -> dict[str, str]:
    out: dict[str, str] = {}
    if not path or not os.path.exists(path):
        return out
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\r\n")
            if not line or line.startswith("#") or "\t" not in line:
                continue
            word, codes = line.split("\t", 1)
            first = codes.split(",")[0].strip()
            if len(first) == len(word) * 2:
                out[word] = first
    return out


class ZrmEncoder:
    def __init__(self, charmap_path: str, word_readings_path: str | None = None):
        self.code_chars, self.char_default = load_charmap(charmap_path)
        self.word_readings = load_word_readings(word_readings_path)
        try:
            from pypinyin import Style, lazy_pinyin  # type: ignore

            self._lazy_pinyin = lazy_pinyin
            self._style = Style.NORMAL
            self.backend = "pypinyin"
        except ImportError:
            self._lazy_pinyin = None
            self._style = None
            self.backend = "charmap+word_readings"

    def encode(self, clause: str) -> str | None:
        if self._lazy_pinyin is not None:
            pys = self._lazy_pinyin(clause, style=self._style, v_to_u=False)
            if len(pys) != len(clause):
                return None
            out = []
            for ch, py in zip(clause, pys):
                c = py_to_zrm(py)
                if not c or ch not in self.code_chars.get(c, ()):
                    # Fall back to charmap default if pypinyin disagrees on rare spelling
                    c = self.char_default.get(ch)
                if not c:
                    return None
                out.append(c)
            return "".join(out)

        # Pure-stdlib fallback: greedy longest match in word_readings, then charmap default
        n = len(clause)
        out = []
        i = 0
        while i < n:
            matched = None
            for L in range(min(6, n - i), 1, -1):
                sub = clause[i : i + L]
                c = self.word_readings.get(sub)
                if c:
                    matched = (L, c)
                    break
            if matched:
                out.append(matched[1])
                i += matched[0]
            else:
                c = self.char_default.get(clause[i])
                if not c:
                    return None
                out.append(c)
                i += 1
        res = "".join(out)
        return res if len(res) == 2 * n else None


def load_eval_banlist(paths: list[str]) -> set[str]:
    banned: set[str] = set()
    for p in paths:
        if not os.path.exists(p):
            print(f"WARN: exclude-eval path not found: {p}", file=sys.stderr)
            continue
        with open(p, encoding="utf-8") as f:
            header = None
            for line in f:
                cols = line.rstrip("\r\n").split("\t")
                if not cols:
                    continue
                if header is None and any(c in ("sentence", "gold", "text") for c in cols):
                    header = cols
                    continue
                cand_strs = []
                if header:
                    for name in ("sentence", "gold", "text"):
                        if name in header:
                            idx = header.index(name)
                            if idx < len(cols):
                                cand_strs.append(cols[idx])
                else:
                    # eval*.gold.tsv: id \t gold \t zrm ...
                    if len(cols) >= 2:
                        cand_strs.append(cols[1])
                    cand_strs.append(cols[0])
                for s in cand_strs:
                    ns = norm_text(s)
                    if len(ns) >= 5:
                        banned.add(ns)
    return banned


def iter_docs_text(path: str):
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                yield line


def iter_docs_mmap(mmap_dir: str):
    vocab_path = os.path.join(mmap_dir, "vocab.txt")
    toks = open(vocab_path, encoding="utf-8").read().split("\n")[:21128]
    docs_bytes = open(os.path.join(mmap_dir, "docs.i8"), "rb").read()
    n_docs = len(docs_bytes) // 8
    if n_docs < 2:
        return
    docs = struct.unpack(f"<{n_docs}q", docs_bytes[: n_docs * 8])
    with open(os.path.join(mmap_dir, "ids.u16"), "rb") as f_ids:
        for i in range(n_docs - 1):
            a, b = docs[i], docs[i + 1]
            if b <= a:
                continue
            f_ids.seek(a * 2)
            arr = array.array("H")
            arr.frombytes(f_ids.read((b - a) * 2))
            chars = []
            for tid in arr:
                t = toks[tid] if tid < len(toks) else ""
                if len(t) == 1:
                    chars.append(t)
                elif t == "[UNK]":
                    chars.append(" ")
            doc = "".join(chars).strip()
            if doc:
                yield doc


def extract_clauses(doc: str, min_len: int, max_len: int, max_ctx: int):
    pos = 0
    for m in SPLIT_RE.finditer(doc):
        seg = doc[pos : m.start()]
        if min_len <= len(seg) <= max_len and HAN_RE.match(seg):
            ctx = doc[max(0, pos - max_ctx) : pos].replace("\t", " ").replace("\n", " ").replace("\r", " ")
            yield ctx, seg
        pos = m.end()
    if pos < len(doc):
        seg = doc[pos:]
        if min_len <= len(seg) <= max_len and HAN_RE.match(seg):
            ctx = doc[max(0, pos - max_ctx) : pos].replace("\t", " ").replace("\n", " ").replace("\r", " ")
            yield ctx, seg


def main():
    ap = argparse.ArgumentParser(description="Prepare anti-leaked (ctx, gold, zrm) clauses for Stage-1 distillation.")
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--input", help="Plain UTF-8 corpus text (one doc per line)")
    src.add_argument("--mmap-dir", help="Retrain mmap directory (ids.u16, docs.i8, vocab.txt)")
    ap.add_argument("--out", required=True, help="Output TSV path (id\\tcontext\\tgold\\tzrm)")
    ap.add_argument("--charmap", required=True, help="Path to nova-lm/model/charmap.tsv")
    ap.add_argument("--word-readings", default="", help="Optional path to nova_word_readings.txt")
    ap.add_argument("--exclude-eval", nargs="*", default=[], help="Eval TSV files to strictly exclude")
    ap.add_argument("--min-len", type=int, default=4)
    ap.add_argument("--max-len", type=int, default=24)
    ap.add_argument("--max-ctx", type=int, default=180)
    ap.add_argument("--limit", type=int, default=0, help="Max clauses to write (0 = all)")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--sample-rate", type=float, default=1.0, help="Random keep rate per clause")
    args = ap.parse_args()

    banned = load_eval_banlist(args.exclude_eval)
    enc = ZrmEncoder(args.charmap, args.word_readings or None)
    rng = random.Random(args.seed)

    docs = iter_docs_text(args.input) if args.input else iter_docs_mmap(args.mmap_dir)
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)

    kept = 0
    leaked_docs = 0
    leaked_clauses = 0
    skipped_enc = 0
    seen_pairs: set[tuple[str, str]] = set()

    with open(args.out, "w", encoding="utf-8") as out:
        out.write("id\tcontext\tgold\tzrm\n")
        for doc in docs:
            if args.limit and kept >= args.limit:
                break
            # Document-level anti-leakage check (drop entire doc if any >=8-char eval sentence appears)
            clauses = list(extract_clauses(doc, args.min_len, args.max_len, args.max_ctx))
            if not clauses:
                continue
            doc_leaked = False
            if banned:
                for _, seg in clauses:
                    ns = norm_text(seg)
                    if len(ns) >= 8 and ns in banned:
                        doc_leaked = True
                        break
            if doc_leaked:
                leaked_docs += 1
                continue
            for ctx, seg in clauses:
                if args.limit and kept >= args.limit:
                    break
                if args.sample_rate < 1.0 and rng.random() > args.sample_rate:
                    continue
                if banned and norm_text(seg) in banned:
                    leaked_clauses += 1
                    continue
                key = (ctx[-30:], seg)
                if key in seen_pairs:
                    continue
                code = enc.encode(seg)
                if not code or len(code) != 2 * len(seg):
                    skipped_enc += 1
                    continue
                seen_pairs.add(key)
                kept += 1
                out.write(f"c{kept:07d}\t{ctx}\t{seg}\t{code}\n")

    print(
        f"prepare_clauses: kept={kept} leaked_docs={leaked_docs} leaked_clauses={leaked_clauses} "
        f"skipped_enc={skipped_enc} banlist={len(banned)} encoder={enc.backend}",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
