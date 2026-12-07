#!/usr/bin/env python3
"""Word-level valid readings for polyphone words in nova_lexicon.txt.

    python3 -I word_readings.py nova_wx.dict.yaml nova-schema/nova_lexicon.txt \
        nova-schema/nova_rare.txt nova-schema/nova_word_readings.txt

GPT-2 only sees characters, not pinyin. Single-character rare-reading penalties
(nova_rare.txt) cannot distinguish word-bound readings such as 六 = lù (六安) vs
liù (六级), so high-frequency compounds like 六级 can overpower a single-char
penalty when the user types luji (录几).

This table lists every 2-4 char word in nova_lexicon.txt that contains at least
one polyphone character (present in nova_rare.txt), mapped to its valid ZRM
2-letter-per-char codes from the dictionary. nova_lm checks segmented words
against this table so out-of-reading compounds (e.g. 六级 for luji) are rejected
while valid ones (e.g. 六安 for luan) pass untouched.
"""
import collections
import sys

MAX_LEN = 4


def load_polyphone_chars(rare_path):
    chars = set()
    with open(rare_path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("#"):
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) == 3 and len(parts[0]) == 2:
                chars.add(parts[1])
    return chars


def load_lexicon(lex_path):
    words = set()
    with open(lex_path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("#"):
                continue
            w = line.split("\t", 1)[0]
            if 2 <= len(w) <= MAX_LEN:
                words.add(w)
    return words


def main(dict_path, lex_path, rare_path, out_path):
    poly_chars = load_polyphone_chars(rare_path)
    lex_words = load_lexicon(lex_path)
    readings = collections.defaultdict(set)
    body = False
    with open(dict_path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("..."):
                body = True
                continue
            if not body or line.startswith("#"):
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 2:
                continue
            w = parts[0]
            if w not in lex_words or not any(c in poly_chars for c in w):
                continue
            syls = [s.split(";")[0] for s in parts[1].split(" ") if s]
            if len(syls) != len(w) or any(len(s) != 2 or not s.islower() for s in syls):
                continue
            readings[w].add("".join(syls))
    with open(out_path, "w", encoding="utf-8") as out:
        out.write("# 多音字词的合法双拼读音集合（word \\t code1,code2...）。由 scripts/wanxiang/word_readings.py 生成。\n")
        for w in sorted(readings):
            out.write(f"{w}\t{','.join(sorted(readings[w]))}\n")
    print(f"{len(readings)} polyphone words -> {out_path}")


if __name__ == "__main__":
    main(*sys.argv[1:5])
