#!/usr/bin/env python3
"""Nova Agent Harness CLI for plugin schema, validation, benchmarking, install, and rollback.

Uses Python 3 stdlib only (matching scripts/novaplugin.py's YAML subset).
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ID_RE = re.compile(r"^[a-z0-9_-]{1,64}$")
FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
RESERVED_IDS = {"quanpin"}
IGNORED_FILES = {".DS_Store", "__MACOSX"}
REQUIRED_MANIFEST_KEYS = ("id", "type", "name", "version", "author", "license", "files")
DEFAULT_USER_DIR = Path("~/Library/NovaSquirrel/plugins")
DEFAULTS_DOMAIN = "im.nova.inputmethod.NovaSquirrel"
DEFAULTS_ENABLED_KEY = "NovaPluginsEnabled"
BENCH_BUDGET_MS = 5.0

FORBIDDEN_NON_HOOK_EXTS = {
    ".lua", ".py", ".pyc", ".sh", ".bash", ".zsh", ".command", ".js", ".mjs",
    ".rb", ".pl", ".so", ".dylib", ".dll", ".exe", ".bat", ".cmd", ".ps1",
    ".app", ".jar", ".scpt", ".bin",
}
FORBIDDEN_HOOK_EXTS = FORBIDDEN_NON_HOOK_EXTS - {".lua"}
MODEL_ONLY_EXTS = {".gguf", ".json"}
README_MAX_BYTES = 256 * 1024
NOVA_VERSION = "1.0.6"

BANNED_LUA_APIS = [
    ("os.", re.compile(r"\bos\s*\.")),
    ("io.", re.compile(r"\bio\s*\.")),
    ("require", re.compile(r"\brequire\b")),
    ("loadfile", re.compile(r"\bloadfile\b")),
    ("dofile", re.compile(r"\bdofile\b")),
    ("debug.", re.compile(r"\bdebug\s*\.")),
]

PLUGIN_TYPES = {
    "shuangpin": {
        "description": "Double-pinyin key mapping table (two keys -> syllable).",
        "required_files": ["keys.tsv"],
        "optional_manifest_fields": ["semicolon", "keymap", "unreachable"],
    },
    "aux": {
        "description": "Auxiliary shape-code table for character filtering.",
        "required_files": ["aux.tsv"],
        "optional_manifest_fields": [],
    },
    "table": {
        "description": "Shape-based input table (e.g. Wubi, Cangjie).",
        "required_files": ["table.tsv"],
        "optional_manifest_fields": ["max_code_len", "alphabet", "delimiter"],
    },
    "dict": {
        "description": "Custom word/phrase dictionary with pinyin and optional weight.",
        "required_files": ["words.tsv"],
        "optional_manifest_fields": [],
    },
    "theme": {
        "description": "UI appearance and color theme definition.",
        "required_files": [],
        "optional_manifest_fields": ["appearance", "colors"],
    },
    "keymap": {
        "description": "Keybinding / shortcut override configuration.",
        "required_files": [],
        "optional_manifest_fields": ["bindings"],
    },
    "phrase": {
        "description": "Custom quick-phrase expansion list.",
        "required_files": [],
        "optional_manifest_fields": [],
    },
    "hook": {
        "description": "Sandboxed Lua hook script (hook.lua) with Plugin API v2 (nova.settings, nova.storage, nova.lookup, nova.tree, nova.commit_text, nova.request_idle).",
        "required_files": ["hook.lua"],
        "optional_manifest_fields": ["hook_point", "priority", "settings"],
    },
    "algebra": {
        "description": "Fuzzy/spelling algebra rules (rules.tsv) for quanpin.",
        "required_files": ["rules.tsv"],
        "optional_manifest_fields": [],
    },
    "model": {
        "description": "Third-party GGUF language model (model.gguf and optional tokenizer JSON).",
        "required_files": ["model.gguf"],
        "optional_manifest_fields": ["arch", "tokenizer", "context", "tau", "repick_tau", "eval"],
    },
}


def strip_comment(s: str) -> str:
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
    return "".join(out).rstrip()


def scalar(s: str) -> str:
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        return s[1:-1]
    return s


def split_flow_items(s: str):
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


def flow(s: str):
    s = s.strip()
    if s.startswith("[") and s.endswith("]"):
        inner = s[1:-1].strip()
        return [scalar(x) for x in split_flow_items(inner)] if inner else []
    if s.startswith("{") and s.endswith("}"):
        inner = s[1:-1].strip()
        out = {}
        for part in split_flow_items(inner) if inner else []:
            k, sep, v = part.partition(":")
            if not sep:
                raise ValueError(f"Invalid flow mapping: {s}")
            out[scalar(k)] = scalar(v)
        return out
    return scalar(s)


def parse_manifest(text: str):
    """Parse Nova's YAML subset matching scripts/novaplugin.py."""
    m, errors, parent = {}, [], None
    for n, raw in enumerate(text.replace("\r", "").split("\n"), 1):
        line = strip_comment(raw)
        if not line.strip():
            continue
        if "\t" in line[: len(line) - len(line.lstrip())]:
            errors.append(f"manifest.yaml line {n}: tabs are not allowed for indentation")
            continue
        indent = len(line) - len(line.lstrip(" "))
        body = line.strip()
        if indent == 0:
            key, sep, value = body.partition(":")
            if not sep or not key.strip():
                errors.append(f"manifest.yaml line {n}: expected 'key: value'")
                parent = None
                continue
            key = scalar(key)
            if key in m:
                errors.append(f"manifest.yaml line {n}: duplicate key '{key}'")
            try:
                m[key], parent = (flow(value), None) if value.strip() else (None, key)
            except ValueError as e:
                errors.append(f"manifest.yaml line {n}: {e}")
            continue
        if indent != 2 or parent is None:
            errors.append(f"manifest.yaml line {n}: indentation must be 0 or 2 spaces under a parent key")
            continue
        if body.startswith("- ") or body == "-":
            if m[parent] is None:
                m[parent] = []
            if not isinstance(m[parent], list):
                errors.append(f"manifest.yaml line {n}: mixed list and mapping under '{parent}'")
                continue
            m[parent].append(scalar(body[1:]))
            continue
        key, sep, value = body.partition(":")
        if not sep or not key.strip():
            errors.append(f"manifest.yaml line {n}: expected 'key: value'")
            continue
        if m[parent] is None:
            m[parent] = {}
        if not isinstance(m[parent], dict):
            errors.append(f"manifest.yaml line {n}: mixed list and mapping under '{parent}'")
            continue
        try:
            m[parent][scalar(key)] = flow(value)
        except ValueError:
            m[parent][scalar(key)] = scalar(value)
    for key, value in m.items():
        if value is None:
            m[key] = ""
    return m, errors


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def collect_plugin_files(plugin_dir: Path):
    files = {}
    errors = []
    for p in sorted(plugin_dir.iterdir()):
        if p.name in IGNORED_FILES or p.name == "manifest.yaml":
            continue
        if p.is_symlink() or not p.is_file():
            errors.append(f"{p.name}: only regular files are allowed (no directories or symlinks)")
            continue
        files[p.name] = p.read_bytes()
    return files, errors


def fix_manifest_hashes(plugin_dir: Path, files: dict) -> None:
    manifest_path = plugin_dir / "manifest.yaml"
    text = manifest_path.read_text(encoding="utf-8")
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
    kept.append("files:")
    for name, data in sorted(files.items()):
        kept.append(f"  {name}: {sha256_bytes(data)}")
    manifest_path.write_text("\n".join(kept) + "\n", encoding="utf-8")


def strip_lua_comments(source: str) -> str:
    # Remove block comments --[[...]] and line comments --...
    source = re.sub(r"--\[\[.*?\]\]", "", source, flags=re.DOTALL)
    lines = []
    for line in source.split("\n"):
        out = []
        quote = None
        i = 0
        while i < len(line):
            c = line[i]
            if quote:
                if c == "\\" and i + 1 < len(line):
                    out.append(c)
                    out.append(line[i + 1])
                    i += 2
                    continue
                if c == quote:
                    quote = None
                out.append(c)
            else:
                if c in "\"'":
                    quote = c
                    out.append(c)
                elif c == "-" and i + 1 < len(line) and line[i + 1] == "-":
                    break
                else:
                    out.append(c)
            i += 1
        lines.append("".join(out))
    return "\n".join(lines)


def check_hook_lua(data: bytes) -> list:
    errors = []
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return ["hook.lua: must be valid UTF-8"]
    cleaned = strip_lua_comments(text)
    for lineno, line in enumerate(cleaned.split("\n"), 1):
        for api_name, pattern in BANNED_LUA_APIS:
            if pattern.search(line):
                errors.append(f"hook.lua line {lineno}: banned API '{api_name}' is not allowed")
    return errors


def check_algebra_rules(data: bytes) -> list:
    errors = []
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return ["rules.tsv: must be valid UTF-8"]
    if text.startswith("\ufeff"):
        text = text[1:]
    count = 0
    for lineno, raw in enumerate(text.replace("\r\n", "\n").split("\n"), 1):
        line = raw
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) not in (3, 4) or not parts[0] or not parts[1] or not parts[2]:
            errors.append(f"rules.tsv line {lineno}: expected '<kind>\\t<from>\\t<to>[\\t<cost>]'")
            continue
        kind, src, dst = parts[0], parts[1], parts[2]
        if kind not in ("initial", "final", "syllable"):
            errors.append(f"rules.tsv line {lineno}: invalid kind '{kind}'")
            continue
        if not re.fullmatch(r"[a-z]+", src) or not re.fullmatch(r"[a-z]+", dst):
            errors.append(f"rules.tsv line {lineno}: expected lowercase ASCII pinyin, got '{src}' -> '{dst}'")
            continue
        if len(parts) == 4 and parts[3]:
            if not re.fullmatch(r"\d+(\.\d+)?", parts[3]) or float(parts[3]) <= 0:
                errors.append(f"rules.tsv line {lineno}: cost must be a positive number, got '{parts[3]}'")
                continue
        count += 1
    if count == 0:
        errors.append("rules.tsv: must contain at least 1 valid rule")
    return errors


def is_unit_open_float(s: str) -> bool:
    if not isinstance(s, str) or not re.fullmatch(r"\d+\.\d+", s):
        return False
    whole, frac = s.split(".", 1)
    return all(c == "0" for c in whole) and any(c in "123456789" for c in frac)


def check_model_plugin(m: dict, data: bytes) -> list:
    errors = []
    if len(data) == 0:
        errors.append("model.gguf: file is empty")
    elif len(data) < 4 or data[:4] != b"GGUF":
        errors.append("model.gguf: invalid GGUF magic header (must start with ASCII 'GGUF')")
    if "arch" in m:
        arch = m["arch"] if isinstance(m["arch"], str) else ""
        if arch not in ("gpt2", "llama", "qwen2", "qwen3", "qwen35"):
            errors.append(f"arch: must be one of 'gpt2', 'llama', 'qwen2', 'qwen3', 'qwen35', got '{arch}'")
    if "tokenizer" in m:
        tok = m["tokenizer"] if isinstance(m["tokenizer"], str) else ""
        listed = m.get("files")
        if not tok or not FILE_RE.match(tok):
            errors.append(f"tokenizer: must be a relative filename inside the plugin, got '{tok}'")
        elif not isinstance(listed, dict) or tok not in listed:
            errors.append(f"tokenizer: '{tok}' is not listed in manifest 'files'")
    if "context" in m:
        ctx = m["context"] if isinstance(m["context"], str) else ""
        if not re.fullmatch(r"\d+", ctx) or not any(c in "123456789" for c in ctx):
            errors.append(f"context: must be a positive integer, got '{ctx}'")
    for key in ("tau", "repick_tau"):
        if key in m:
            val = m[key] if isinstance(m[key], str) else ""
            if not is_unit_open_float(val):
                errors.append(f"{key}: must be a float strictly between 0 and 1, got '{val}'")
    return errors


def validate_plugin(plugin_dir: Path, fix_hashes: bool = False):
    errors = []
    warnings = []
    if not plugin_dir.is_dir():
        return None, [f"Not a directory: {plugin_dir}"], []

    manifest_path = plugin_dir / "manifest.yaml"
    if not manifest_path.is_file():
        return None, [f"Missing manifest.yaml in {plugin_dir}"], []

    files, collect_errs = collect_plugin_files(plugin_dir)
    errors.extend(collect_errs)

    if fix_hashes and not collect_errs:
        fix_manifest_hashes(plugin_dir, files)

    manifest_text = manifest_path.read_text(encoding="utf-8")
    m, parse_errs = parse_manifest(manifest_text)
    errors.extend(parse_errs)

    for key in REQUIRED_MANIFEST_KEYS:
        if key not in m or (m[key] in ("", {}, []) and key != "files"):
            errors.append(f"manifest.yaml: missing required field '{key}'")

    pid = m.get("id", "")
    if isinstance(pid, str) and pid:
        if not ID_RE.match(pid):
            errors.append(f"id '{pid}' must match ^[a-z0-9_-]{{1,64}}$")
        if pid in RESERVED_IDS:
            errors.append(f"id '{pid}' is reserved")
        if plugin_dir.name != pid:
            warnings.append(f"directory name '{plugin_dir.name}' differs from id '{pid}'")

    ptype = m.get("type")
    if ptype not in PLUGIN_TYPES:
        errors.append(f"type '{ptype}' is not one of: {', '.join(PLUGIN_TYPES)}")

    for name, data in files.items():
        if not FILE_RE.match(name):
            errors.append(f"invalid filename '{name}'")
        ext = Path(name).suffix.lower()
        if ext in FORBIDDEN_NON_HOOK_EXTS and not (ptype == "hook" and name == "hook.lua"):
            errors.append(f"{name}: forbidden file extension '{ext}' for type '{ptype}'")
        elif ext in MODEL_ONLY_EXTS and ptype != "model":
            errors.append(f"{name}: extension '{ext}' is only allowed for type 'model'")
        if name == "README.md":
            if len(data) > README_MAX_BYTES:
                errors.append(f"README.md: exceeds max size of 256 KB ({len(data)} bytes)")
            else:
                try:
                    data.decode("utf-8")
                except UnicodeDecodeError:
                    errors.append("README.md: must be valid UTF-8")

    if "settings" in m:
        raw_settings = m.get("settings")
        if not isinstance(raw_settings, dict) or not raw_settings:
            errors.append("settings 应为非空映射")
        else:
            key_re = re.compile(r"^[A-Za-z0-9_]{1,64}$")
            num_re = re.compile(r"^-?\d+(\.\d+)?$")
            for skey, spec in raw_settings.items():
                if not key_re.fullmatch(skey):
                    errors.append(f"settings 的键只能用字母、数字和 _：{skey}")
                    continue
                if not isinstance(spec, dict):
                    errors.append(f"settings.{skey} 应为 {{...}} 映射")
                    continue
                stype = spec.get("type", "")
                if stype not in ("bool", "slider", "select"):
                    errors.append(f"settings.{skey} 的 type 只能是 bool、slider 或 select，现在是 {stype}")
                    continue
                if not spec.get("label", ""):
                    errors.append(f"settings.{skey} 缺少 label")
                if stype == "bool":
                    dval = spec.get("default", "")
                    if dval not in ("true", "false"):
                        errors.append(f"settings.{skey} 的 default 只能是 true 或 false，现在是 {dval}")
                elif stype == "slider":
                    smin, smax, sdef = spec.get("min"), spec.get("max"), spec.get("default")
                    vmin = float(smin) if isinstance(smin, str) and num_re.fullmatch(smin) else None
                    vmax = float(smax) if isinstance(smax, str) and num_re.fullmatch(smax) else None
                    vdef = float(sdef) if isinstance(sdef, str) and num_re.fullmatch(sdef) else None
                    if vmin is None or vmax is None or vdef is None or not (vmin < vmax) or vdef < vmin or vdef > vmax:
                        errors.append(f"settings.{skey} 的 min、max、default 应为有效数字且满足 min <= default <= max")
                    step_raw = spec.get("step", "")
                    if step_raw != "":
                        vstep = float(step_raw) if isinstance(step_raw, str) and num_re.fullmatch(step_raw) else None
                        if vstep is None or vstep <= 0:
                            errors.append(f"settings.{skey} 的 step 应为正数，现在是 {step_raw}")
                elif stype == "select":
                    opts_raw = spec.get("options", "")
                    seen_vals = set()
                    ok = bool(opts_raw)
                    for item in opts_raw.split("|") if opts_raw else []:
                        ov, sep, ot = item.partition(":")
                        ov, ot = ov.strip(), ot.strip()
                        if not sep or not ov or not ot or ov in seen_vals:
                            ok = False
                            break
                        seen_vals.add(ov)
                    if not ok:
                        errors.append(f"settings.{skey} 的 options 应为「值:名称|值:名称」")
                    elif spec.get("default", "") not in seen_vals:
                        errors.append(f"settings.{skey} 的 default 不在 options 里：{spec.get('default', '')}")

    if "hook.lua" in files:
        errors.extend(check_hook_lua(files["hook.lua"]))

    if ptype == "algebra" and "rules.tsv" in files:
        errors.extend(check_algebra_rules(files["rules.tsv"]))

    if ptype == "model" and "model.gguf" in files:
        errors.extend(check_model_plugin(m, files["model.gguf"]))

    if ptype in PLUGIN_TYPES:
        for req in PLUGIN_TYPES[ptype]["required_files"]:
            if req not in files:
                errors.append(f"type '{ptype}' requires file '{req}'")

    listed = m.get("files")
    if not isinstance(listed, dict):
        errors.append("manifest.yaml: 'files' must be a mapping of filename -> sha256")
    else:
        for name, data in files.items():
            digest = sha256_bytes(data)
            if name not in listed:
                errors.append(f"{name}: missing from manifest 'files'")
            elif not isinstance(listed[name], str) or listed[name].lower() != digest:
                errors.append(f"{name}: SHA-256 mismatch (expected {listed[name]}, got {digest})")
        for name in listed:
            if name not in files:
                errors.append(f"manifest 'files' lists '{name}' which does not exist in directory")

    return m, errors, warnings


def cmd_schema(_args) -> int:
    spec = {
        "schema_version": 2,
        "nova_version": NOVA_VERSION,
        "manifest_format": "YAML subset (top-level scalars, flow lists/maps, 2-space indented maps/lists)",
        "required_fields": list(REQUIRED_MANIFEST_KEYS),
        "optional_fields": ["description", "homepage", "source", "min_nova", "settings"],
        "settings_types": {
            "bool": "{type: bool, label: \"...\", default: true|false, hint: \"...\"}",
            "slider": "{type: slider, label: \"...\", min: 0, max: 5, step: 0.5, default: 2.0, unit: \"秒\", hint: \"...\"}",
            "select": "{type: select, label: \"...\", options: \"val1:标题1|val2:标题2\", default: \"val1\", hint: \"...\"}",
        },
        "hook_sandbox_v2": [
            "nova.id", "nova.dir", "nova.read_file(rel)",
            "nova.settings", "nova.get_setting(key, fallback)",
            "nova.storage.{get,set,all}",
            "nova.lookup(zrm_code, limit)", "nova.lookup_pinyin(py, limit)",
            "nova.layout(ctx)", "nova.sp_to_zrm(str, lid)", "nova.sp_initial(ch, lid)", "nova.sp_keys(lid)",
            "nova.commit_text(text)",
            "nova.request_idle(ctx, delay_ms)", "nova.is_idle(ctx)", "on_idle(ctx)",
            "nova.tree.{blocks,add_alts}",
            "nova.now_ms()", "nova.random(m, n)",
        ],
        "optional_files": ["README.md"],
        "readme_max_bytes": README_MAX_BYTES,
        "id_pattern": ID_RE.pattern,
        "reserved_ids": sorted(RESERVED_IDS),
        "banned_hook_apis": [name for name, _ in BANNED_LUA_APIS],
        "types": PLUGIN_TYPES,
    }
    print(json.dumps(spec, indent=2, ensure_ascii=False))
    return 0


def cmd_validate(args) -> int:
    plugin_dir = Path(args.plugin_dir).resolve()
    m, errors, warnings = validate_plugin(plugin_dir, fix_hashes=args.fix_hashes)
    result = {
        "ok": len(errors) == 0,
        "plugin_dir": str(plugin_dir),
        "id": m.get("id") if m else None,
        "type": m.get("type") if m else None,
        "hashes_fixed": bool(args.fix_hashes),
        "errors": errors,
        "warnings": warnings,
    }
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0 if not errors else 1


def cmd_bench(args) -> int:
    plugin_dir = Path(args.plugin_dir).resolve()
    hook_path = plugin_dir / "hook.lua"
    if not hook_path.is_file():
        print(json.dumps({"ok": True, "skipped": True, "reason": "No hook.lua found"}, indent=2))
        return 0

    if shutil.which("lua") is None:
        print(json.dumps({"ok": False, "error": "'lua' executable not found in PATH"}, indent=2))
        return 1

    # Measure sandboxed load + dry-run invocation inside Lua using captured clock
    # so process startup time does not distort the per-call budget (<5ms).
    lua_harness = r"""
local hook_path = arg[1]
local iters = tonumber(arg[2]) or 100
local hook_source = io.read("*a")
local clock = os.clock
os, io, require, loadfile, dofile, debug = nil, nil, nil, nil, nil, nil

local f, err = load(hook_source, "@" .. hook_path)
if not f then
    error("compile error: " .. tostring(err))
end

local mod = f()
local fn = nil
if type(mod) == "table" and type(mod.func) == "function" then
    fn = mod.func
elseif type(mod) == "function" then
    fn = mod
end

local mock_ctx = {
    input = "nihao",
    get_property = function() return "" end,
    set_property = function() end,
    get_option = function() return false end,
}
local mock_env = { engine = { context = mock_ctx } }
local mock_input = { iter = function() return function() return nil end end }

if type(mod) == "table" and type(mod.init) == "function" then
    mod.init(mock_env)
end

local t0 = clock()
for _ = 1, iters do
    if fn then
        fn(mock_input, mock_env)
    else
        f()
    end
end
local elapsed_ms = (clock() - t0) * 1000.0
local avg_ms = elapsed_ms / iters
print(string.format("%.4f", avg_ms))
"""
    hook_source = hook_path.read_text(encoding="utf-8")
    proc = subprocess.run(
        ["lua", "-e", lua_harness, str(hook_path), str(args.iterations)],
        input=hook_source,
        capture_output=True,
        text=True,
        timeout=10,
    )
    if proc.returncode != 0:
        print(json.dumps({
            "ok": False,
            "plugin_dir": str(plugin_dir),
            "error": proc.stderr.strip() or proc.stdout.strip(),
        }, indent=2))
        return 1

    try:
        avg_ms = float(proc.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        print(json.dumps({"ok": False, "error": f"Unexpected bench output: {proc.stdout!r}"}, indent=2))
        return 1

    ok = avg_ms < BENCH_BUDGET_MS
    print(json.dumps({
        "ok": ok,
        "plugin_dir": str(plugin_dir),
        "iterations": args.iterations,
        "avg_ms": avg_ms,
        "budget_ms": BENCH_BUDGET_MS,
    }, indent=2))
    return 0 if ok else 1


def _set_defaults_enabled(pid: str, enabled: bool) -> None:
    if sys.platform != "darwin" or shutil.which("defaults") is None:
        return
    val = "true" if enabled else "false"
    subprocess.run(
        ["defaults", "write", DEFAULTS_DOMAIN, DEFAULTS_ENABLED_KEY, "-dict-add", pid, "-bool", val],
        check=False,
        capture_output=True,
        text=True,
    )


def _remove_defaults_enabled(pid: str) -> None:
    if sys.platform != "darwin" or shutil.which("defaults") is None:
        return
    # Read current plist dict via plutil/defaults or python plistlib if needed
    proc = subprocess.run(
        ["defaults", "export", DEFAULTS_DOMAIN, "-"],
        capture_output=True,
    )
    if proc.returncode != 0 or not proc.stdout:
        return
    import plistlib
    try:
        data = plistlib.loads(proc.stdout)
    except Exception:
        return
    enabled_map = data.get(DEFAULTS_ENABLED_KEY)
    if isinstance(enabled_map, dict) and pid in enabled_map:
        del enabled_map[pid]
        data[DEFAULTS_ENABLED_KEY] = enabled_map
        subprocess.run(
            ["defaults", "import", DEFAULTS_DOMAIN, "-"],
            input=plistlib.dumps(data),
            check=False,
            capture_output=True,
        )


def cmd_install(args) -> int:
    plugin_dir = Path(args.plugin_dir).resolve()
    m, errors, warnings = validate_plugin(plugin_dir, fix_hashes=False)
    if errors:
        print(json.dumps({
            "ok": False,
            "plugin_dir": str(plugin_dir),
            "errors": errors,
            "warnings": warnings,
        }, indent=2, ensure_ascii=False))
        return 1

    pid = m["id"]
    user_dir = Path(args.user_dir).expanduser().resolve()
    dest = user_dir / pid
    user_dir.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        shutil.rmtree(dest)
    shutil.copytree(
        plugin_dir,
        dest,
        ignore=shutil.ignore_patterns(*IGNORED_FILES),
    )

    if args.enable:
        _set_defaults_enabled(pid, True)

    print(json.dumps({
        "ok": True,
        "id": pid,
        "type": m["type"],
        "installed_to": str(dest),
        "enabled": bool(args.enable),
        "warnings": warnings,
    }, indent=2, ensure_ascii=False))
    return 0


def cmd_rollback(args) -> int:
    pid = args.id
    if not ID_RE.match(pid):
        print(json.dumps({"ok": False, "error": f"Invalid plugin id: {pid}"}, indent=2))
        return 1

    user_dir = Path(args.user_dir).expanduser().resolve()
    dest = user_dir / pid
    removed = False

    if args.disable_only:
        _set_defaults_enabled(pid, False)
    else:
        if dest.exists():
            shutil.rmtree(dest)
            removed = True
        _remove_defaults_enabled(pid)

    print(json.dumps({
        "ok": True,
        "id": pid,
        "action": "disabled" if args.disable_only else "removed",
        "removed_dir": str(dest) if removed else None,
    }, indent=2, ensure_ascii=False))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        prog="nova_plugin_cli.py",
        description="Nova Agent Harness CLI for plugin validation, benchmarking, install, and rollback.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_schema = sub.add_parser("schema", help="Print JSON schema/spec summary of supported plugin types.")
    p_schema.set_defaults(func=cmd_schema)

    p_val = sub.add_parser("validate", help="Validate manifest.yaml, SHA-256 hashes, and hook.lua banned APIs.")
    p_val.add_argument("plugin_dir", help="Path to plugin directory")
    p_val.add_argument("--fix-hashes", action="store_true", help="Auto-update files: SHA-256 hashes in manifest.yaml")
    p_val.set_defaults(func=cmd_validate)

    p_bench = sub.add_parser("bench", help="Benchmark hook.lua execution time in a sandboxed Lua dry-run.")
    p_bench.add_argument("plugin_dir", help="Path to plugin directory")
    p_bench.add_argument("--iterations", type=int, default=100, help="Dry-run iterations (default: 100)")
    p_bench.set_defaults(func=cmd_bench)

    p_inst = sub.add_parser("install", help="Validate and install plugin into user plugins directory.")
    p_inst.add_argument("plugin_dir", help="Path to plugin directory")
    p_inst.add_argument("--enable", action="store_true", help="Enable plugin in macOS defaults")
    p_inst.add_argument("--user-dir", default=str(DEFAULT_USER_DIR), help="Override user plugins directory")
    p_inst.set_defaults(func=cmd_install)

    p_rb = sub.add_parser("rollback", help="Disable or remove plugin from user plugins directory.")
    p_rb.add_argument("id", help="Plugin id")
    p_rb.add_argument("--user-dir", default=str(DEFAULT_USER_DIR), help="Override user plugins directory")
    p_rb.add_argument("--disable-only", action="store_true", help="Only disable in defaults without deleting files")
    p_rb.set_defaults(func=cmd_rollback)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
