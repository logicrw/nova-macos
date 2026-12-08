#!/usr/bin/env python3
"""Nova 插件（docs/plugins.md）的校验、封装工具。只用标准库，nova-plugins 仓库的 CI 也用它。
校验规则和 app 里的 sources/NovaPlugins.swift 一样，改一边要改另一边。

  novaplugin.py check <插件文件夹或 .novaplugin>... [--quanpin nova_quanpin.txt] [--base nova_wx.base.txt]
      校验。有错误时退出码 1。双拼插件要 --quanpin（音节表），辅助码插件给了 --base 才查覆盖率。
  novaplugin.py seal <插件文件夹>...
      按文件夹里的文件重写 manifest.yaml 的 files:（SHA-256）。
  novaplugin.py pack <插件文件夹> <输出.novaplugin> [--quanpin …] [--base …]
      校验通过后打成 .novaplugin（zip，manifest.yaml 在根上）。

manifest.yaml 只用 YAML 的一个子集（Swift、Lua 里也是手写的解析）：
  key: 值                顶层标量，值可以加引号；# 后面是注释
  key: [a, b]            流式列表
  key:                   下一层，缩进两个空格：
    name: 值             标量
    name: {a: b, c: d}   流式映射（keymap 用）
"""
import hashlib
import io
import re
import sys
import zipfile
from pathlib import Path

ID_RE = re.compile(r"^[a-z0-9_-]{1,64}$")
FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
TYPES = ("shuangpin", "aux", "table", "dict", "theme", "keymap", "phrase", "hook", "algebra", "model", "punct")
REQUIRED = ("id", "type", "name", "version", "author", "license", "files")
NEEDS = {
    "shuangpin": "keys.tsv",
    "aux": "codes.tsv",
    "table": "table.tsv",
    "dict": "words.tsv",
    "theme": "theme.yaml",
    "keymap": "keys.yaml",
    "phrase": "phrases.tsv",
    "hook": "hook.lua",
    "algebra": "rules.tsv",
    "model": "model.gguf",
    "punct": "symbols.yaml",
}
COMMON_MANIFEST_KEYS = {
    "id", "type", "name", "version", "author", "license", "files",
    "description", "homepage", "source", "min_nova", "api_version", "settings",
}
TYPE_MANIFEST_KEYS = {
    "shuangpin": {"semicolon", "keymap", "unreachable"},
    "aux": {"label"},
    "table": {"max_code_len", "alphabet", "delimiter"},
    "dict": {"lang"},
    "theme": {"appearance"},
    "keymap": {"bindings"},
    "phrase": set(),
    "hook": {"priority", "hook_point", "capabilities"},
    "algebra": {"mode"},
    "model": {"arch", "role", "tokenizer", "context", "tau", "repick_tau", "reranker_weight", "eval", "charmap", "rare"},
    "punct": set(),
}
ALLOWED_CAPABILITIES = {"clear_composition", "override_empty_tree"}
ALLOWED_HOOK_POINTS = {
    "key", "translate", "filter", "commit", "idle",
    "on_key", "on_translate", "on_filter", "on_commit", "on_idle",
}
THEME_TOP_KEYS = {"version", "name", "author", "appearance", "font", "shape", "colors"}
THEME_SECTION_KEYS = {
    "font": {"face", "mono", "size"},
    "shape": {"card_radius", "chip_radius", "edge", "chip_padding", "column_gap", "row_height", "chip_height"},
    "colors": {
        "blue", "purple", "orange", "green", "chip_text", "focus", "focus_text",
        "alt_fill", "alt_hover", "card", "text", "dim", "share", "branch",
    },
}
KEYMAP_NO_MOD_KEYS = {
    "left", "right", "up", "down",
    "home", "end",
    "page_up", "pageup", "pgup", "page_down", "pagedown", "pgdn",
    "delete", "del",
    "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
}
KEYMAP_MOD_REQUIRED_KEYS = {
    "tab", "iso_left_tab", "return", "enter", "backspace", "escape", "esc", "space",
    "comma", "period",
    "bracketleft", "bracket_left", "bracketright", "bracket_right",
    "semicolon", "minus", "equal", "slash", "backslash",
}
KEYMAP_ACTIONS = {
    "letter", "syllable", "focus", "resize",
    "toggle_ascii", "toggle_punct", "toggle_full_shape",
    "page", "select_char", "commit", "select_num",
    "delete_word", "home", "end", "cycle_alt",
    "backspace", "delete_char", "cancel", "kill_line", "transpose", "kill_block",
}
KEYMAP_DIRECTIONAL_ACTIONS = {
    "letter", "syllable", "focus", "resize", "page", "select_char", "cycle_alt", "kill_block",
}
NON_ASCII_WS = {
    0x0085, 0x00A0, 0x1680,
    0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
    0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
}
# Windows 保留设备名（无论是否带扩展名都不能在 Windows 上创建文件）。
WIN_RESERVED_NAMES = (
    {"con", "prn", "aux", "nul"}
    | {f"com{i}" for i in range(1, 10)}
    | {f"lpt{i}" for i in range(1, 10)}
)


def is_win_reserved_name(name):
    stem = name.split(".", 1)[0].lower()
    return stem in WIN_RESERVED_NAMES
# 插件只是数据：带这些扩展名的文件一律拒绝。
FORBIDDEN = {".lua", ".py", ".pyc", ".sh", ".bash", ".zsh", ".command", ".js", ".mjs", ".rb", ".pl",
             ".so", ".dylib", ".dll", ".exe", ".bat", ".cmd", ".ps1", ".app", ".jar", ".scpt", ".bin"}
# 只有模型插件可以带这些扩展名。
MODEL_ONLY_EXTS = {".gguf", ".json"}
# 可选 README.md 上限：256 KB。
README_MAX_BYTES = 256 * 1024
# 打包工具顺手带进来的，导入时忽略。
IGNORED = {".DS_Store", "__MACOSX"}
# 不能用作插件 id：全拼是 Nova 自己的输入方式。
RESERVED_IDS = {"quanpin"}
AUX_COVERAGE = 0.99
NOVA_VERSION = "1.0.6"


class Manifest(dict):
    pass


def ascii_trim(s):
    return s.strip(" \t")


def has_non_ascii_whitespace(s):
    return any(ord(c) in NON_ASCII_WS for c in s)


def strip_comment(s):
    out, quote = [], None
    for i, c in enumerate(s):
        if quote:
            if c == quote:
                quote = None
        elif c in "\"'":
            quote = c
        elif c == "#" and (i == 0 or s[i - 1] in " \t"):
            break
        out.append(c)
    return "".join(out).rstrip(" \t")


def scalar(s):
    s = ascii_trim(s)
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        return s[1:-1]
    return s


def split_flow_items(s):
    items, buf, quote = [], [], None
    for c in s:
        if quote:
            if c == quote:
                quote = None
            buf.append(c)
        elif c in "\"'":
            quote = c
            buf.append(c)
        elif c == ",":
            items.append("".join(buf))
            buf = []
        else:
            buf.append(c)
    items.append("".join(buf))
    return items


def flow(s):
    s = ascii_trim(s)
    if s.startswith("[") and s.endswith("]"):
        inner = ascii_trim(s[1:-1])
        return [scalar(x) for x in split_flow_items(inner)] if inner else []
    if s.startswith("{") and s.endswith("}"):
        inner = ascii_trim(s[1:-1])
        out = {}
        for part in split_flow_items(inner) if inner else []:
            k, sep, v = part.partition(":")
            if not sep:
                raise ValueError(f"看不懂：{s}")
            out[scalar(k)] = scalar(v)
        return out
    return scalar(s)


def parse_manifest(text):
    """返回 (Manifest, 错误列表)。「key:」后面没有值时，下一层是映射（name: 值）或列表（- 项），看第一项。"""
    if text.startswith("\ufeff"):
        text = text[1:]
    m, errors, parent = Manifest(), [], None
    for n, raw in enumerate(text.replace("\r", "").split("\n"), 1):
        line = strip_comment(raw)
        if not ascii_trim(line):
            continue
        if has_non_ascii_whitespace(line):
            errors.append(f"manifest.yaml 第 {n} 行：不能包含非 ASCII 空白字符")
        lead = line[:len(line) - len(line.lstrip(" \t"))]
        if "\t" in lead:
            errors.append(f"manifest.yaml 第 {n} 行：缩进不能用 Tab")
            continue
        indent = len(lead)
        body = ascii_trim(line)
        if indent == 0:
            key, sep, value = body.partition(":")
            if not sep or not ascii_trim(key):
                errors.append(f"manifest.yaml 第 {n} 行：应为「键: 值」")
                parent = None
                continue
            key = scalar(key)
            if key in m:
                errors.append(f"manifest.yaml 第 {n} 行：{key} 重复")
            try:
                m[key], parent = (flow(value), None) if ascii_trim(value) else (None, key)
            except ValueError:
                # 和 NovaPlugins.swift、nova-windows 的 NovaPlugins.h 一样：值原样写出（带冒号后的空格）。
                errors.append(f"manifest.yaml 第 {n} 行：看不懂 {value}")
            continue
        if indent != 2 or parent is None:
            errors.append(f"manifest.yaml 第 {n} 行：缩进只能是 0 或 2 个空格，且要跟在「键:」后面")
            continue
        if body.startswith("- ") or body == "-":
            if m[parent] is None:
                m[parent] = []
            if not isinstance(m[parent], list):
                errors.append(f"manifest.yaml 第 {n} 行：{parent} 下混了列表和映射")
                continue
            m[parent].append(scalar(body[1:]))
            continue
        key, sep, value = body.partition(":")
        if not sep or not ascii_trim(key):
            errors.append(f"manifest.yaml 第 {n} 行：应为「键: 值」")
            continue
        if m[parent] is None:
            m[parent] = {}
        if not isinstance(m[parent], dict):
            errors.append(f"manifest.yaml 第 {n} 行：{parent} 下混了列表和映射")
            continue
        try:
            m[parent][scalar(key)] = flow(value)
        except ValueError:
            # 下一层的值只给键位图用，看不懂的原样记成字符串，不算错（和 NovaPlugins.swift 一样）。
            m[parent][scalar(key)] = scalar(value)
    for key, value in m.items():
        if value is None:
            m[key] = ""
    return m, errors


def version_tuple(v):
    return tuple(int(x) for x in re.findall(r"[0-9]+", v))


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def load_syllables(path):
    """nova_quanpin.txt：音节 → 自然码编码。"""
    out = {}
    for line in open(path, encoding="utf-8"):
        f = line.rstrip("\n").split("\t")
        if f[0] == "s":
            out[f[1]] = f[2]
    return out


def load_base_chars(path):
    """nova_wx.base.txt：每个字在词条里出现的次数（覆盖率按它算），和按词频加权的次数（列缺码的常用字）。"""
    occ, freq = {}, {}
    for line in open(path, encoding="utf-8"):
        word, _, rest = line.partition("\t")
        weight = rest.rpartition("\t")[2]
        m = re.match(r"\d+", weight)
        w = int(m.group()) if m else 0
        for ch in word.replace("·", ""):
            occ[ch] = occ.get(ch, 0) + 1
            freq[ch] = freq.get(ch, 0) + w
    return occ, freq


def read_lines(data, name, errors):
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        errors.append(f"{name} 不是 UTF-8")
        return []
    if text.startswith("﻿"):
        text = text[1:]
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return [line.rstrip("\r") for line in lines]


def check_shuangpin(m, data, syllables, errors, warnings):
    semicolon = m.get("semicolon", "false")
    if semicolon not in ("true", "false"):
        errors.append(f"semicolon 只能是 true 或 false，现在是 {semicolon}")
        semicolon = "false"
    semicolon = semicolon == "true"
    if "keymap" in m and not isinstance(m["keymap"], dict):
        errors.append("keymap 应是映射")
    unreachable = m.get("unreachable", [])
    if not isinstance(unreachable, list):
        errors.append("unreachable 应是列表")
        unreachable = []
    table, uses_semicolon = {}, False
    for n, line in enumerate(read_lines(data, "keys.tsv", errors), 1):
        parts = line.split("\t")
        if len(parts) != 2:
            errors.append(f"keys.tsv 第 {n} 行：应为「两个键<Tab>音节」")
            continue
        keys, syl = parts
        if not re.fullmatch(r"[a-z;]{2}", keys):
            errors.append(f"keys.tsv 第 {n} 行：键只能是两个 a–z 或 ;，现在是 {keys}")
            continue
        if keys[0] == ";":
            errors.append(f"keys.tsv 第 {n} 行：{keys} 和 Nova 保留的键冲突（; 开头是选第一个候选）")
            continue
        if keys[1] == ";":
            uses_semicolon = True
            if not semicolon:
                errors.append(f"keys.tsv 第 {n} 行：用到了 ; 键，manifest 里要写 semicolon: true")
        if syllables is not None and syl not in syllables:
            errors.append(f"keys.tsv 第 {n} 行：{syl} 不是 Nova 的音节（ü 写成 v）")
            continue
        if keys in table:
            errors.append(f"keys.tsv 第 {n} 行：{keys} 重复（已经是 {table[keys]}）")
            continue
        table[keys] = syl
    if semicolon and not uses_semicolon:
        errors.append("semicolon: true，但 keys.tsv 里没有用到 ; 键")
    if syllables is None:
        warnings.append("没给音节表（--quanpin），没查覆盖")
        return
    # 覆盖：Nova 内部的每个自然码编码都要打得出。lo 和 luo 在自然码里都是 lo，有一个就行。
    reached = {syllables[s] for s in table.values()}
    missing = [s for s in syllables if syllables[s] not in reached]
    for s in unreachable:
        if s not in syllables:
            errors.append(f"unreachable 里的 {s} 不是 Nova 的音节")
        elif s not in missing:
            errors.append(f"unreachable 里的 {s} 其实打得出，删掉它")
    really = [s for s in missing if s not in unreachable]
    if really:
        errors.append(f"打不出这些音节：{' '.join(really)}")
    declared = [s for s in missing if s in unreachable]
    if declared:
        warnings.append(f"方案本身分不开、打不出的音节：{' '.join(declared)}")


def check_aux(data, base, errors, warnings):
    table = {}
    for n, line in enumerate(read_lines(data, "codes.tsv", errors), 1):
        parts = line.split("\t")
        if len(parts) != 2 or len(parts[0]) != 1:
            errors.append(f"codes.tsv 第 {n} 行：应为「一个字<Tab>辅助码[,辅助码…]」")
            continue
        ch, codes = parts
        bad = [c for c in codes.split(",") if not re.fullmatch(r"[a-z]{2}", c)]
        if bad:
            errors.append(f"codes.tsv 第 {n} 行：辅助码要是两个小写字母，{','.join(bad)} 不是")
            continue
        if ch in table:
            errors.append(f"codes.tsv 第 {n} 行：{ch} 重复")
            continue
        table[ch] = codes
    if base is None:
        warnings.append("没给词条表（--base），没查覆盖率")
        return
    occ, freq = base
    total = sum(occ.values())
    covered = sum(c for ch, c in occ.items() if ch in table)
    share = covered / total if total else 0
    top = [ch for ch, _ in sorted(freq.items(), key=lambda kv: (-kv[1], ord(kv[0]))) if ch not in table][:20]
    if share < AUX_COVERAGE:
        errors.append(f"只覆盖词库里 {share:.2%} 的字（要 99% 以上）")
    else:
        warnings.append(f"覆盖词库里 {share:.2%} 的字")
    if top:
        warnings.append(f"缺码的常用字：{''.join(top)}")


def check_table(m, data, errors, warnings):
    max_len_raw = m.get("max_code_len", "4")
    if not isinstance(max_len_raw, str) or not re.fullmatch(r"[1-6]", max_len_raw):
        errors.append(f"max_code_len 应为 1–6 的整数，现在是 {max_len_raw}")
        max_len = 4
    else:
        max_len = int(max_len_raw)
    alphabet = m.get("alphabet", "abcdefghijklmnopqrstuvwxy")
    if not isinstance(alphabet, str) or not alphabet or not re.fullmatch(r"[a-z]+", alphabet):
        errors.append(f"alphabet 应为非空小写字母，现在是 {alphabet}")
        alphabet = "abcdefghijklmnopqrstuvwxy"
    alpha_set = set(alphabet)
    delimiter = m.get("delimiter", ";")
    if not isinstance(delimiter, str) or len(delimiter) != 1 or delimiter in alpha_set or ord(delimiter) < 33 or ord(delimiter) > 126:
        errors.append(f"delimiter 应为不在 alphabet 里的单个 ASCII 符号，现在是 {delimiter}")
    count = 0
    bad_lines = 0
    for n, line in enumerate(read_lines(data, "table.tsv", errors), 1):
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) != 2 or not parts[0] or not parts[1]:
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"table.tsv 第 {n} 行：应为「编码<Tab>字词」")
            continue
        code = parts[0]
        if len(code) > max_len or any(c not in alpha_set for c in code):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"table.tsv 第 {n} 行：编码 {code} 超出长度或字母表")
            continue
        count += 1
    if bad_lines > 5:
        errors.append(f"table.tsv 另有 {bad_lines - 5} 行格式不对")
    if count < 100:
        errors.append(f"table.tsv 词条太少（{count} 条，至少 100 条）")


def check_dict(m, data, syllables, errors, warnings):
    lang = "zh"
    if "lang" in m:
        raw_lang = m["lang"]
        if not isinstance(raw_lang, str) or raw_lang not in ("zh", "en"):
            errors.append("lang 只能是 zh 或 en")
        else:
            lang = raw_lang
    count, bad_lines, unknown_syl = 0, 0, 0
    for n, line in enumerate(read_lines(data, "words.tsv", errors), 1):
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if lang == "en":
            if len(parts) not in (1, 2) or not parts[0]:
                bad_lines += 1
                if bad_lines <= 5:
                    errors.append(f"words.tsv 第 {n} 行：英文词库应为「单词[<Tab>权重]」")
                continue
            word = parts[0]
            if not re.fullmatch(r"[A-Za-z][A-Za-z0-9'.-]{0,63}", word):
                bad_lines += 1
                if bad_lines <= 5:
                    errors.append(f"words.tsv 第 {n} 行：英文词条格式不对：{word}")
                continue
            if len(parts) == 2 and parts[1] and not re.fullmatch(r"[0-9]+", parts[1]):
                bad_lines += 1
                if bad_lines <= 5:
                    errors.append(f"words.tsv 第 {n} 行：权重应为非负整数，现在是 {parts[1]}")
                continue
            count += 1
            continue
        if len(parts) not in (2, 3) or not parts[0] or not parts[1]:
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"words.tsv 第 {n} 行：应为「词<Tab>空格分隔拼音[<Tab>权重]」")
            continue
        word, py = parts[0], parts[1]
        if len(parts) == 3 and parts[2] and not re.fullmatch(r"[0-9]+", parts[2]):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"words.tsv 第 {n} 行：权重应为非负整数，现在是 {parts[2]}")
            continue
        syls = py.split(" ")
        if not syls or any(not re.fullmatch(r"[a-z]+", s) for s in syls):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"words.tsv 第 {n} 行：拼音应为空格分隔的小写字母，现在是 {py}")
            continue
        if len(syls) != len(word):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"words.tsv 第 {n} 行：字数（{len(word)}）和音节数（{len(syls)}）不符：{word}")
            continue
        if syllables is not None and any(s not in syllables for s in syls):
            unknown_syl += 1
        count += 1
    if bad_lines > 5:
        errors.append(f"words.tsv 另有 {bad_lines - 5} 行格式不对")
    if count == 0:
        errors.append("words.tsv 没有有效词条")
    if unknown_syl > 0:
        warnings.append(f"有 {unknown_syl} 条含非标准音节，加载时会跳过")


def check_theme(data, errors):
    before = len(errors)
    lines = read_lines(data, "theme.yaml", errors)
    if len(errors) > before:
        return
    has_content = False
    has_name = False
    section = ""
    bad_fields = []
    for line in lines:
        raw = strip_comment(line)
        s = ascii_trim(raw)
        if not s:
            continue
        has_content = True
        indent = len(raw) - len(raw.lstrip(" "))
        if ":" not in s:
            continue
        k, v = s.split(":", 1)
        key = scalar(k)
        val = ascii_trim(v)
        if indent == 0:
            if key == "name":
                has_name = True
            if key == "appearance":
                av = scalar(val)
                if av not in ("light", "dark"):
                    errors.append(f"theme.yaml 的 appearance 只能是 light 或 dark，现在是 {av}")
            if key not in THEME_TOP_KEYS:
                bad_fields.append(key)
                section = ""
            elif key in THEME_SECTION_KEYS and val == "":
                section = key
            else:
                section = ""
        elif section in THEME_SECTION_KEYS:
            if key not in THEME_SECTION_KEYS[section]:
                bad_fields.append(f"{section}/{key}")
    if not has_content:
        errors.append("theme.yaml 为空")
        return
    if not has_name:
        errors.append("theme.yaml 缺少 name:")
    for f in bad_fields[:5]:
        errors.append(f"theme.yaml 含有未知字段：{f}")
    if len(bad_fields) > 5:
        errors.append(f"theme.yaml 另有 {len(bad_fields) - 5} 个未知字段")


def check_punct(data, errors):
    before = len(errors)
    lines = read_lines(data, "symbols.yaml", errors)
    if len(errors) > before:
        return
    count = 0
    bad = 0
    for line in lines:
        raw = strip_comment(line)
        s = ascii_trim(raw)
        if not s:
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if indent > 0:
            continue
        if ":" not in s:
            continue
        k = scalar(s.split(":", 1)[0])
        if not re.fullmatch(r"/[a-z]{1,16}", k):
            bad += 1
            if bad <= 5:
                errors.append(f"symbols.yaml 键名必须以 / 加小写字母开头：{k}")
            continue
        if k[1] in ("o", "u"):
            bad += 1
            if bad <= 5:
                errors.append(f"symbols.yaml 键名不能以 /o 或 /u 开头：{k}")
            continue
        count += 1
    if count == 0 and bad == 0:
        errors.append("symbols.yaml 为空")


def is_valid_keymap_step(act, has_step, step):
    if act == "select_num":
        return has_step and len(step) == 1 and "1" <= step <= "9"
    if act in KEYMAP_DIRECTIONAL_ACTIONS:
        return not has_step or step in ("1", "-1")
    return not has_step


def check_keymap(data, errors):
    before = len(errors)
    lines = read_lines(data, "keys.yaml", errors)
    if len(errors) > before:
        return
    has_content = False
    in_bindings = False
    for n, line in enumerate(lines, 1):
        raw = strip_comment(line)
        s = ascii_trim(raw)
        if not s:
            continue
        has_content = True
        lead = raw[:len(raw) - len(raw.lstrip(" \t"))]
        if "\t" in lead:
            errors.append(f"keys.yaml 第 {n} 行：缩进不能用 Tab")
            continue
        indent = len(lead)
        if ":" not in s:
            continue
        k, v = s.split(":", 1)
        key = scalar(k)
        val_raw = ascii_trim(v)
        val = scalar(v)
        if indent == 0:
            in_bindings = (key == "bindings" and val_raw == "")
        elif in_bindings:
            spec = ascii_trim(key)
            if not spec:
                errors.append(f"keys.yaml 第 {n} 行：无法识别的按键：{key}")
            else:
                parts = ["+"] if spec == "+" else spec.split("+")
                has_ctrl = False
                has_alt = False
                mod_ok = True
                for part in parts[:-1]:
                    mod = ascii_trim(part).lower()
                    if mod in ("ctrl", "control"):
                        has_ctrl = True
                    elif mod in ("alt", "option", "opt", "meta"):
                        has_alt = True
                    elif mod == "shift":
                        pass
                    else:
                        errors.append(f"keys.yaml 第 {n} 行：未知修饰键 {mod}（{key}）")
                        mod_ok = False
                        break
                if mod_ok:
                    key_part = ascii_trim(parts[-1])
                    kl = key_part.lower()
                    is_no_mod = kl in KEYMAP_NO_MOD_KEYS
                    is_mod_req = (kl in KEYMAP_MOD_REQUIRED_KEYS) or (
                        len(key_part) == 1 and 0x21 <= ord(key_part[0]) <= 0x7E
                    )
                    if not (is_no_mod or is_mod_req):
                        errors.append(f"keys.yaml 第 {n} 行：无法识别的按键：{key}")
                    elif is_mod_req and not (has_ctrl or has_alt):
                        errors.append(f"keys.yaml 第 {n} 行：按键 {key} 必须搭配 ctrl 或 alt 修饰键")
            act, sep, step = val.partition(":")
            has_step = bool(sep)
            if act not in KEYMAP_ACTIONS:
                errors.append(f"keys.yaml 第 {n} 行：未知动作：{act}")
            elif not is_valid_keymap_step(act, has_step, step):
                errors.append(f"keys.yaml 第 {n} 行：动作 {act} 的参数不合法：{val}")
    if not has_content:
        errors.append("keys.yaml 为空")


def check_phrase(data, errors):
    count, bad_lines = 0, 0
    for n, line in enumerate(read_lines(data, "phrases.tsv", errors), 1):
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 2 or not parts[0] or not parts[1]:
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"phrases.tsv 第 {n} 行：应为「短语<Tab>编码」")
            continue
        code = parts[1]
        if not re.fullmatch(r"[a-z]+", code):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"phrases.tsv 第 {n} 行：编码应为小写英文字母，现在是 {code}")
            continue
        count += 1
    if bad_lines > 5:
        errors.append(f"phrases.tsv 另有 {bad_lines - 5} 行格式不对")
    if count == 0:
        errors.append("phrases.tsv 没有有效词条")


def check_algebra(data, errors):
    count, bad_lines = 0, 0
    for n, line in enumerate(read_lines(data, "rules.tsv", errors), 1):
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) not in (3, 4) or not parts[0] or not parts[1] or not parts[2]:
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"rules.tsv 第 {n} 行：应为「类型<Tab>原拼写<Tab>目标拼写[<Tab>代价]」")
            continue
        kind, src, dst = parts[0], parts[1], parts[2]
        if kind not in ("initial", "final", "syllable"):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"rules.tsv 第 {n} 行：类型应为 initial、final 或 syllable，现在是 {kind}")
            continue
        if not re.fullmatch(r"[a-z]+", src) or not re.fullmatch(r"[a-z]+", dst):
            bad_lines += 1
            if bad_lines <= 5:
                errors.append(f"rules.tsv 第 {n} 行：拼写应为小写英文字母，现在是 {src} -> {dst}")
            continue
        if len(parts) == 4 and parts[3]:
            if not re.fullmatch(r"[0-9]+(\.[0-9]+)?", parts[3]) or float(parts[3]) <= 0:
                bad_lines += 1
                if bad_lines <= 5:
                    errors.append(f"rules.tsv 第 {n} 行：代价应为正数，现在是 {parts[3]}")
                continue
        count += 1
    if bad_lines > 5:
        errors.append(f"rules.tsv 另有 {bad_lines - 5} 行格式不对")
    if count == 0:
        errors.append("rules.tsv 没有有效规则")


def strip_lua_comments_and_strings(text):
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "-" and i + 1 < n and text[i + 1] == "-":
            j = i + 2
            if j < n and text[j] == "[":
                k = j + 1
                while k < n and text[k] == "=":
                    k += 1
                if k < n and text[k] == "[":
                    eq = k - (j + 1)
                    i = k + 1
                    while i < n:
                        if text[i] == "]":
                            m = i + 1
                            while m < n and m - (i + 1) < eq and text[m] == "=":
                                m += 1
                            if m - (i + 1) == eq and m < n and text[m] == "]":
                                i = m + 1
                                break
                        i += 1
                    out.append(" ")
                    continue
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            out.append(" ")
        elif c == "[":
            k = i + 1
            while k < n and text[k] == "=":
                k += 1
            if k < n and text[k] == "[":
                eq = k - (i + 1)
                i = k + 1
                while i < n:
                    if text[i] == "]":
                        m = i + 1
                        while m < n and m - (i + 1) < eq and text[m] == "=":
                            m += 1
                        if m - (i + 1) == eq and m < n and text[m] == "]":
                            i = m + 1
                            break
                    i += 1
                out.append(" ")
                continue
            out.append(c)
            i += 1
        elif c in "\"'":
            q = c
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                elif text[i] == q:
                    i += 1
                    break
                else:
                    i += 1
            out.append(" ")
        else:
            out.append(c)
            i += 1
    return "".join(out)


def check_hook(data, errors):
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        errors.append("hook.lua 不是 UTF-8")
        return
    if text.startswith("\ufeff"):
        text = text[1:]
    stripped = strip_lua_comments_and_strings(text)
    if not stripped.strip():
        errors.append("hook.lua 为空")
        return
    banned = [
        ("os.", r"(?<![A-Za-z0-9_])os\s*\."),
        ("io.", r"(?<![A-Za-z0-9_])io\s*\."),
        ("package.", r"(?<![A-Za-z0-9_])package\s*\."),
        ("require(", r"(?<![A-Za-z0-9_])require\s*\("),
        ("dofile(", r"(?<![A-Za-z0-9_])dofile\s*\("),
        ("loadfile(", r"(?<![A-Za-z0-9_])loadfile\s*\("),
        ("debug.", r"(?<![A-Za-z0-9_])debug\s*\."),
    ]
    for label, pat in banned:
        if re.search(pat, stripped):
            errors.append(f"hook.lua 禁止使用沙盒外全局符号：{label}")


SETTING_KEY_RE = re.compile(r"^[A-Za-z0-9_]{1,64}$")
FINITE_NUM_RE = re.compile(r"^-?[0-9]+(\.[0-9]+)?$")


def parse_finite_num(s):
    if not isinstance(s, str) or not FINITE_NUM_RE.fullmatch(s):
        return None
    return float(s)


def check_settings(m, errors):
    if "settings" not in m:
        return
    raw = m.get("settings")
    if not isinstance(raw, dict) or not raw:
        errors.append("settings 应为非空映射")
        return
    for key, spec in raw.items():
        if not SETTING_KEY_RE.fullmatch(key):
            errors.append(f"settings 的键只能用字母、数字和 _：{key}")
            continue
        if not isinstance(spec, dict):
            errors.append(f"settings.{key} 应为 {{...}} 映射")
            continue
        stype = spec.get("type", "")
        if stype not in ("bool", "slider", "select"):
            errors.append(f"settings.{key} 的 type 只能是 bool、slider 或 select，现在是 {stype}")
            continue
        label = spec.get("label", "")
        if not label:
            errors.append(f"settings.{key} 缺少 label")
        if stype == "bool":
            dval = spec.get("default", "")
            if dval not in ("true", "false"):
                errors.append(f"settings.{key} 的 default 只能是 true 或 false，现在是 {dval}")
        elif stype == "slider":
            vmin = parse_finite_num(spec.get("min"))
            vmax = parse_finite_num(spec.get("max"))
            vdef = parse_finite_num(spec.get("default"))
            if vmin is None or vmax is None or vdef is None or not (vmin < vmax) or vdef < vmin or vdef > vmax:
                errors.append(f"settings.{key} 的 min、max、default 应为有效数字且满足 min <= default <= max")
            step_raw = spec.get("step", "")
            if step_raw != "":
                vstep = parse_finite_num(step_raw)
                if vstep is None or vstep <= 0:
                    errors.append(f"settings.{key} 的 step 应为正数，现在是 {step_raw}")
        elif stype == "select":
            opts_raw = spec.get("options", "")
            seen_vals = set()
            ok = bool(opts_raw)
            for item in opts_raw.split("|") if opts_raw else []:
                ov, sep, ot = item.partition(":")
                ov, ot = ascii_trim(ov), ascii_trim(ot)
                if not sep or not ov or not ot or ov in seen_vals:
                    ok = False
                    break
                seen_vals.add(ov)
            if not ok:
                errors.append(f"settings.{key} 的 options 应为「值:名称|值:名称」")
            else:
                dval = spec.get("default", "")
                if dval not in seen_vals:
                    errors.append(f"settings.{key} 的 default 不在 options 里：{dval}")


def is_unit_open_float(s):
    if not isinstance(s, str) or not re.fullmatch(r"[0-9]+\.[0-9]+", s):
        return False
    whole, frac = s.split(".", 1)
    return all(c == "0" for c in whole) and any(c in "123456789" for c in frac)


def is_reranker_weight(s):
    if not isinstance(s, str) or not re.fullmatch(r"[0-9]+(\.[0-9]+)?", s):
        return False
    val = float(s)
    return 0.0 <= val <= 5.0


def check_model(m, data, errors):
    if len(data) == 0:
        errors.append("model.gguf 为空")
    elif len(data) < 4 or data[:4] != b"GGUF":
        errors.append("model.gguf 不是有效的 GGUF 文件（文件头不是 GGUF）")
    if "arch" in m:
        arch = m["arch"] if isinstance(m["arch"], str) else ""
        if arch not in ("gpt2", "llama", "qwen2", "qwen3", "qwen35"):
            errors.append(f"arch 只能是 gpt2、llama、qwen2、qwen3 或 qwen35，现在是 {arch}")
    if "role" in m:
        role = m["role"] if isinstance(m["role"], str) else ""
        if role not in ("primary", "reranker"):
            errors.append(f"role 只能是 primary 或 reranker，现在是 {role}")
    if "tokenizer" in m:
        tok = m["tokenizer"] if isinstance(m["tokenizer"], str) else ""
        listed = m.get("files")
        if not tok or not FILE_RE.match(tok):
            errors.append(f"tokenizer 应为插件内的文件名，现在是 {tok}")
        elif not isinstance(listed, dict) or tok not in listed:
            errors.append(f"tokenizer 指定的 {tok} 不在 manifest 的 files 里")
    if "context" in m:
        ctx = m["context"] if isinstance(m["context"], str) else ""
        if not re.fullmatch(r"[0-9]+", ctx) or not any(c in "123456789" for c in ctx):
            errors.append(f"context 应为正整数，现在是 {ctx}")
    for key in ("tau", "repick_tau"):
        if key in m:
            val = m[key] if isinstance(m[key], str) else ""
            if not is_unit_open_float(val):
                errors.append(f"{key} 应为 0 到 1 之间的小数，现在是 {val}")
    if "reranker_weight" in m:
        val = m["reranker_weight"] if isinstance(m["reranker_weight"], str) else ""
        if not is_reranker_weight(val):
            errors.append(f"reranker_weight 应为 0 到 5 之间的数字，现在是 {val}")


def check_files(files, m, errors):
    """files: {文件名: 字节}（不含 manifest.yaml）。"""
    listed = m.get("files")
    if not isinstance(listed, dict):
        errors.append("files 应是「文件名: SHA-256」的映射")
        return
    ptype = m.get("type")
    for name, data in files.items():
        ext = Path(name).suffix.lower()
        if ext in FORBIDDEN and not (ptype == "hook" and name == "hook.lua"):
            errors.append(f"{name}：插件只能带数据，不能带脚本或可执行文件")
        elif ext in MODEL_ONLY_EXTS and ptype != "model":
            errors.append(f"{name}：只有模型插件可以带 {ext} 文件")
        elif name not in listed:
            errors.append(f"{name} 不在 manifest 的 files 里")
        elif not isinstance(listed[name], str) or listed[name].lower() != sha256(data):
            errors.append(f"{name} 的 SHA-256 和 manifest 不符")
        if name == "README.md":
            if len(data) > README_MAX_BYTES:
                errors.append("README.md 太大（不能超过 256 KB）")
            else:
                try:
                    data.decode("utf-8")
                except UnicodeDecodeError:
                    errors.append("README.md 不是 UTF-8")
    for name in listed:
        if name not in files:
            errors.append(f"manifest 的 files 里有 {name}，但插件里没有这个文件")


def check(files, manifest_text, syllables=None, base=None, folder_name=None):
    """files：{文件名: 字节}，不含 manifest.yaml。返回 (manifest, 错误, 提示)。"""
    errors, warnings = [], []
    m, perr = parse_manifest(manifest_text)
    errors += perr
    for key in REQUIRED:
        if key not in m or (m[key] in ("", {}, []) and key != "files"):
            errors.append(f"manifest 缺少 {key}")
    pid = m.get("id", "")
    if isinstance(pid, str) and pid and not ID_RE.match(pid):
        errors.append(f"id 只能用小写字母、数字、- 和 _：{pid}")
    if pid in RESERVED_IDS:
        errors.append(f"id 不能是 {pid}（Nova 保留）")
    if folder_name is not None and pid and folder_name != pid:
        errors.append(f"文件夹名 {folder_name} 和 id {pid} 不一致")
    ptype = m.get("type")
    if ptype not in TYPES:
        errors.append(f"type 只能是 {' | '.join(TYPES)}")
    else:
        allowed_keys = COMMON_MANIFEST_KEYS | TYPE_MANIFEST_KEYS[ptype]
        for k in m:
            if k not in allowed_keys:
                errors.append(f"manifest 含有未知字段：{k}")
    if "api_version" in m:
        av = m["api_version"] if isinstance(m["api_version"], str) else ""
        if av not in ("1", "2"):
            errors.append(f"api_version 应为 1 或 2，现在是 {av}")
    if ptype == "hook":
        if "priority" in m:
            pr = m["priority"] if isinstance(m["priority"], str) else ""
            if not re.fullmatch(r"0|-?[1-9][0-9]{0,3}", pr, re.ASCII) or not (-1000 <= int(pr) <= 1000):
                errors.append(f"priority 应为 -1000 到 1000 的整数，现在是 {pr}")
        if "hook_point" in m:
            hp = m["hook_point"]
            if isinstance(hp, dict):
                errors.append("hook_point 应为列表或逗号分隔字符串")
            else:
                items = hp if isinstance(hp, list) else [ascii_trim(x) for x in str(hp).split(",") if ascii_trim(x)]
                for item in items:
                    if item not in ALLOWED_HOOK_POINTS:
                        errors.append(f"hook_point 含有无效回调：{item}")
        if "capabilities" in m:
            caps = m["capabilities"]
            if isinstance(caps, dict):
                errors.append("capabilities 应为列表或逗号分隔字符串")
            else:
                items = caps if isinstance(caps, list) else [ascii_trim(x) for x in str(caps).split(",") if ascii_trim(x)]
                for item in items:
                    if item not in ALLOWED_CAPABILITIES:
                        errors.append(f"capabilities 含有未知能力：{item}")
    if ptype == "algebra" and "mode" in m:
        mode = m["mode"] if isinstance(m["mode"], str) else ""
        if mode not in ("append", "replace"):
            errors.append(f"mode 只能是 append 或 replace，现在是 {mode}")
    if ptype == "theme" and "appearance" in m:
        av = m["appearance"] if isinstance(m["appearance"], str) else ""
        if av not in ("light", "dark"):
            errors.append(f"appearance 只能是 light 或 dark，现在是 {av}")
    if isinstance(m.get("min_nova"), str) and version_tuple(m["min_nova"]) > version_tuple(NOVA_VERSION):
        errors.append(f"要 Nova {m['min_nova']} 以上")
    for name in files:
        if not FILE_RE.match(name):
            errors.append(f"文件名 {name} 不合规（不能有子文件夹）")
        elif is_win_reserved_name(name):
            errors.append(f"文件名 {name} 是 Windows 保留设备名，跨平台插件不能使用")
    check_files(files, m, errors)
    check_settings(m, errors)
    need = NEEDS.get(ptype)
    if need and need not in files:
        errors.append(f"{ptype} 插件要有 {need}")
    elif ptype == "shuangpin":
        check_shuangpin(m, files[need], syllables, errors, warnings)
    elif ptype == "aux":
        check_aux(files[need], base, errors, warnings)
    elif ptype == "table":
        check_table(m, files[need], errors, warnings)
    elif ptype == "dict":
        check_dict(m, files[need], syllables, errors, warnings)
    elif ptype == "theme":
        check_theme(files[need], errors)
    elif ptype == "keymap":
        check_keymap(files[need], errors)
    elif ptype == "phrase":
        check_phrase(files[need], errors)
    elif ptype == "hook":
        check_hook(files[need], errors)
    elif ptype == "algebra":
        check_algebra(files[need], errors)
    elif ptype == "model":
        check_model(m, files[need], errors)
    elif ptype == "punct":
        check_punct(files[need], errors)
    return m, errors, warnings


def read_folder(path):
    files, errors = {}, []
    for p in sorted(path.iterdir()):
        if p.name in IGNORED or p.name == "manifest.yaml":
            continue
        if p.is_symlink() or not p.is_file():
            errors.append(f"{p.name}：插件里只能有普通文件，不能有文件夹或链接")
            continue
        files[p.name] = p.read_bytes()
    manifest = path / "manifest.yaml"
    text = manifest.read_text(encoding="utf-8") if manifest.is_file() else None
    return files, text, errors


def read_zip(path):
    """manifest.yaml 要在根上；Finder「压缩」出来的 zip 外面多一层文件夹，也认（和 app 一样）。"""
    files, errors, text = {}, [], None
    with zipfile.ZipFile(path) as z:
        infos = [i for i in z.infolist()
                 if i.filename.split("/")[0] not in IGNORED and not i.filename.endswith("/.DS_Store")]
        names = {i.filename for i in infos}
        prefix = ""
        if "manifest.yaml" not in names:
            tops = {n.split("/")[0] for n in names}
            if len(tops) == 1 and f"{next(iter(tops))}/manifest.yaml" in names:
                prefix = next(iter(tops)) + "/"
        for info in infos:
            name = info.filename
            if prefix and name == prefix:
                continue
            if name.startswith("/") or ".." in name.split("/"):
                errors.append(f"{name}：zip 里的路径不合规")
                continue
            name = name[len(prefix):] if prefix and name.startswith(prefix) else name
            if info.is_dir() or "/" in name or "\\" in name:
                errors.append(f"{info.filename}：插件里不能有文件夹")
                continue
            if (info.external_attr >> 16) & 0o170000 == 0o120000:
                errors.append(f"{name}：插件里不能有链接")
                continue
            data = z.read(info)
            if name == "manifest.yaml":
                text = data.decode("utf-8", errors="replace")
            else:
                files[name] = data
    return files, text, errors


def cmd_check(args):
    quanpin = base = None
    paths = []
    it = iter(args)
    for a in it:
        if a == "--quanpin":
            quanpin = next(it)
        elif a == "--base":
            base = next(it)
        else:
            paths.append(Path(a))
    syllables = load_syllables(quanpin) if quanpin else None
    base_chars = load_base_chars(base) if base else None
    failed = 0
    for p in paths:
        try:
            files, text, errors = read_folder(p) if p.is_dir() else read_zip(p)
        except (zipfile.BadZipFile, OSError) as e:
            files, text, errors = {}, None, [f"不是有效的 .novaplugin（zip）文件：{e}"]
        if text is None:
            errors.append("没有 manifest.yaml")
            m, warnings = {}, []
        else:
            m, e2, warnings = check(files, text, syllables, base_chars, p.name if p.is_dir() else None)
            errors += e2
        label = f"{p}（{m.get('id', '?')}，{m.get('type', '?')}）"
        print(("✗ " if errors else "✓ ") + label)
        for e in errors:
            print(f"    错误：{e}")
        for w in warnings:
            print(f"    提示：{w}")
        failed += bool(errors)
    return 1 if failed else 0


def seal(path):
    text = (path / "manifest.yaml").read_text(encoding="utf-8")
    kept, skipping = [], False
    for line in text.split("\n"):
        if re.match(r"^files:\s*(#.*)?$", line):
            skipping = True
            continue
        if skipping and (line.startswith(" ") or not line.strip()):
            continue
        skipping = False
        kept.append(line)
    while kept and not kept[-1].strip():
        kept.pop()
    files, _, errors = read_folder(path)
    if errors:
        raise SystemExit("\n".join(errors))
    kept.append("files:")
    kept += [f"  {name}: {sha256(data)}" for name, data in sorted(files.items())]
    (path / "manifest.yaml").write_text("\n".join(kept) + "\n", encoding="utf-8")


def cmd_pack(args):
    src, out = Path(args[0]), Path(args[1])
    if cmd_check([str(src)] + args[2:]):
        return 1
    files, text, _ = read_folder(src)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("manifest.yaml", text)
        for name, data in sorted(files.items()):
            z.writestr(name, data)
    out.write_bytes(buf.getvalue())
    print(f"已打包：{out}")
    return 0


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "check":
        sys.exit(cmd_check(args))
    elif cmd == "seal":
        for a in args:
            seal(Path(a))
    elif cmd == "pack":
        sys.exit(cmd_pack(args))
    else:
        raise SystemExit(f"不认识的命令：{cmd}")


if __name__ == "__main__":
    main()
