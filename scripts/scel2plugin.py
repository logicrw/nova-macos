#!/usr/bin/env python3
"""将 .scel 细胞词库或 Rime 文本词库（.dict.yaml / .tsv / .txt）转成 Nova 词库插件（type: dict，.novaplugin）。

只用 Python 3 标准库，生成后双击 .novaplugin 或在 Nova 设置 → 插件里「导入插件…」即可生效。

用法：
  python3 scripts/scel2plugin.py medical.scel -o medical.novaplugin
  python3 scripts/scel2plugin.py medical.scel --id my-medical --name 医学词库 -o medical.novaplugin
  python3 scripts/scel2plugin.py custom.dict.yaml -o custom.novaplugin
  python3 scripts/scel2plugin.py medical.scel --dir ./my-medical   # 输出文件夹而不是 zip
"""
import argparse
import hashlib
import os
import re
import struct
import sys
import zipfile
from pathlib import Path

SCEL_MAGICS = (
    b"\x40\x15\x00\x00\x44\x43\x53\x01",
    b"\x40\x15\x00\x00\x45\x43\x53\x01",
)
PY_TABLE_OFFSET = 0x1540
WORD_TABLE_OFFSET = 0x2628

PINYIN_FIX = {
    "lue": "lve",
    "nue": "nve",
    "lüe": "lve",
    "nüe": "nve",
    "lü": "lv",
    "nü": "nv",
    "qv": "qu",
    "xv": "xu",
    "jv": "ju",
    "yv": "yu",
}


def decode_utf16_z(buf):
    raw = buf.decode("utf-16-le", errors="ignore")
    zero = raw.find("\x00")
    return (raw[:zero] if zero >= 0 else raw).strip()


def normalize_syllable(s):
    s = s.strip().lower().replace("ü", "v").replace("u:", "v")
    s = PINYIN_FIX.get(s, s)
    return s if re.fullmatch(r"[a-z]+", s) else ""


def parse_scel(data):
    """解析 .scel 细胞词库二进制文件，返回 (meta_dict, [(word, pinyin_str, weight), ...])。"""
    if len(data) < WORD_TABLE_OFFSET or data[:8] not in SCEL_MAGICS:
        raise ValueError("不是有效的 .scel 细胞词库文件")

    meta = {
        "name": decode_utf16_z(data[0x130:0x338]),
        "category": decode_utf16_z(data[0x338:0x540]),
        "description": decode_utf16_z(data[0x540:0xD40]),
    }

    # 拼音表（0x1540 起，前 4 字节魔数 9D 01 00 00）
    py_map = {}
    pos = PY_TABLE_OFFSET + 4
    while pos + 4 <= WORD_TABLE_OFFSET:
        idx, length = struct.unpack_from("<HH", data, pos)
        pos += 4
        if pos + length > WORD_TABLE_OFFSET:
            break
        py = data[pos:pos + length].decode("utf-16-le", errors="ignore")
        pos += length
        norm = normalize_syllable(py)
        if norm:
            py_map[idx] = norm

    # 词条表（0x2628 起）
    words = []
    pos = WORD_TABLE_OFFSET
    total = len(data)
    while pos + 4 <= total:
        same, py_len = struct.unpack_from("<HH", data, pos)
        pos += 4
        if py_len == 0 or pos + py_len > total:
            break
        py_indices = struct.unpack_from(f"<{py_len // 2}H", data, pos)
        pos += py_len
        syls = [py_map.get(i, "") for i in py_indices]
        valid_py = bool(syls) and all(syls)

        for _ in range(same):
            if pos + 2 > total:
                break
            word_len, = struct.unpack_from("<H", data, pos)
            pos += 2
            if pos + word_len > total:
                break
            word = data[pos:pos + word_len].decode("utf-16-le", errors="ignore").strip()
            pos += word_len
            if pos + 2 > total:
                break
            ext_len, = struct.unpack_from("<H", data, pos)
            pos += 2
            if pos + ext_len > total:
                break
            freq = struct.unpack_from("<H", data, pos)[0] if ext_len >= 2 else 100
            pos += ext_len
            if valid_py and word and len(word) == len(syls):
                words.append((word, " ".join(syls), max(1, freq)))

    return meta, words


def parse_text_dict(text):
    """解析 Rime .dict.yaml 或 TAB 分隔文本（词<Tab>拼音[<Tab>权重]）。"""
    words = []
    lines = text.splitlines()
    has_yaml_sep = any(line.strip() == "..." for line in lines[:50])
    body = not has_yaml_sep
    for raw in lines:
        line = raw.strip()
        if not body:
            if line == "...":
                body = True
            continue
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        word = parts[0].strip()
        syls = [normalize_syllable(s) for s in parts[1].strip().split()]
        if not word or not syls or not all(syls) or len(word) != len(syls):
            continue
        weight = int(parts[2]) if len(parts) >= 3 and parts[2].strip().isdigit() else 100
        words.append((word, " ".join(syls), max(1, weight)))
    return {}, words


def load_valid_syllables(quanpin_path):
    if not quanpin_path or not quanpin_path.is_file():
        return None
    out = set()
    for line in quanpin_path.read_text(encoding="utf-8").splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and parts[0] == "s":
            out.add(parts[1])
    return out


def slugify(name):
    raw = name[5:] if name.startswith("dict-") else name
    slug = re.sub(r"[^a-z0-9_-]+", "-", raw.lower()).strip("-_")
    if not slug:
        return "dict-" + hashlib.sha256(raw.encode("utf-8")).hexdigest()[:8]
    return ("dict-" + slug)[:64]


def yaml_quote(s):
    s = s.replace("\r", " ").replace("\n", " ").replace('"', "'").strip()
    return f'"{s}"'


def main():
    ap = argparse.ArgumentParser(description="将 .scel 细胞词库或文本词库转成 Nova 词库插件（.novaplugin）")
    ap.add_argument("input", type=Path, help="输入文件（.scel / .dict.yaml / .tsv / .txt）")
    ap.add_argument("-o", "--output", type=Path, help="输出 .novaplugin 路径（默认同名 .novaplugin）")
    ap.add_argument("--dir", type=Path, help="输出为插件文件夹而不是 .novaplugin 压缩包")
    ap.add_argument("--id", dest="plugin_id", help="插件 id（小写字母/数字/-/_，默认按文件名生成）")
    ap.add_argument("--name", help="插件显示名称（默认读 .scel 标题或文件名）")
    ap.add_argument("--description", help="插件说明（可选）")
    ap.add_argument("--author", default="用户导入", help="作者（默认：用户导入）")
    ap.add_argument("--license", default="Custom", help="许可（默认：Custom）")
    ap.add_argument("--quanpin", type=Path, help="nova_quanpin.txt 路径，用于过滤非标准音节")
    args = ap.parse_args()

    src = args.input
    if not src.is_file():
        sys.exit(f"找不到输入文件：{src}")

    raw = src.read_bytes()
    if src.suffix.lower() == ".scel" or raw[:8] in SCEL_MAGICS:
        meta, entries = parse_scel(raw)
    else:
        meta, entries = parse_text_dict(raw.decode("utf-8-sig"))

    # 默认自动寻找仓库内的 nova-schema/nova_quanpin.txt
    qp_path = args.quanpin
    if qp_path is None:
        candidate = Path(__file__).resolve().parent.parent / "nova-schema" / "nova_quanpin.txt"
        if candidate.is_file():
            qp_path = candidate
    valid_syls = load_valid_syllables(qp_path)

    # 去重，同词同拼音保留最大权重；过滤掉含非标准音节的词条。
    dedup = {}
    skipped = 0
    for word, py, weight in entries:
        if valid_syls is not None and any(s not in valid_syls for s in py.split(" ")):
            skipped += 1
            continue
        key = (word, py)
        if key not in dedup or weight > dedup[key]:
            dedup[key] = weight

    if not dedup:
        sys.exit("没有转换出有效词条。")

    sorted_rows = sorted(dedup.items(), key=lambda kv: (-kv[1], kv[0][1], kv[0][0]))
    words_bytes = "".join(f"{w}\t{py}\t{wt}\n" for (w, py), wt in sorted_rows).encode("utf-8")
    digest = hashlib.sha256(words_bytes).hexdigest()

    plugin_id = args.plugin_id or slugify("dict-" + src.stem)
    if not re.fullmatch(r"[a-z0-9_-]{1,64}", plugin_id):
        sys.exit(f"id 不合规（只能用小写字母、数字、- 和 _）：{plugin_id}")
    name = args.name or meta.get("name") or src.stem
    desc = args.description or meta.get("description") or f"共 {len(sorted_rows)} 条词条"
    if len(desc) > 80:
        desc = desc[:77] + "..."

    manifest = (
        f"id: {plugin_id}\n"
        f"type: dict\n"
        f"name: {yaml_quote(name)}\n"
        f"description: {yaml_quote(desc)}\n"
        f"version: 1.0.0\n"
        f"author: {yaml_quote(args.author)}\n"
        f"license: {yaml_quote(args.license)}\n"
        f"source: {yaml_quote(src.name)}\n"
        f"files:\n"
        f"  words.tsv: {digest}\n"
    ).encode("utf-8")

    if args.dir:
        args.dir.mkdir(parents=True, exist_ok=True)
        (args.dir / "manifest.yaml").write_bytes(manifest)
        (args.dir / "words.tsv").write_bytes(words_bytes)
        print(f"已生成插件文件夹：{args.dir}（{len(sorted_rows)} 条，跳过 {skipped} 条）")
    else:
        out = args.output or src.with_suffix(".novaplugin")
        with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("manifest.yaml", manifest)
            zf.writestr("words.tsv", words_bytes)
        print(f"已生成词库插件：{out}（{len(sorted_rows)} 条，跳过 {skipped} 条）")


if __name__ == "__main__":
    main()
