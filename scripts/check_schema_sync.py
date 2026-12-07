#!/usr/bin/env python3
"""Verify plugin_schema.json stays 100% synchronized with Python, Swift, C++, and CLI."""
import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCHEMA_PATH = ROOT / "scripts/plugin_schema.json"
SWIFT_PATH = ROOT / "sources/NovaPlugins.swift"
CLI_PATH = ROOT / "scripts/nova_plugin_cli.py"
CPP_PATH = ROOT.parent / "nova-windows/include/NovaPlugins.h"
MACOS_PY_PATH = ROOT / "scripts/novaplugin.py"
PLUGINS_PY_PATH = ROOT.parent / "nova-plugins/scripts/novaplugin.py"
DEFAULT_REQUIRED_MANIFEST_KEYS = [
    "id",
    "type",
    "name",
    "version",
    "author",
    "license",
    "files",
]
_UNSET = object()


def _extract_balanced(text, anchor_pattern, open_ch, close_ch):
    m = re.search(anchor_pattern, text, re.S)
    if not m:
        return None
    i = m.end()
    n = len(text)
    while i < n and text[i] != open_ch:
        i += 1
    if i >= n:
        return None
    start = i + 1
    depth = 0
    in_str = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == open_ch:
                depth += 1
            elif ch == close_ch:
                depth -= 1
                if depth == 0:
                    return text[start:i]
        i += 1
    return None


def _extract_strings(text, anchor_pattern, open_ch, close_ch):
    body = _extract_balanced(text, anchor_pattern, open_ch, close_ch)
    if body is None:
        return None
    return set(re.findall(r'"([^"]+)"', body))


def _extract_string_list(text, anchor_pattern, open_ch, close_ch):
    body = _extract_balanced(text, anchor_pattern, open_ch, close_ch)
    if body is None:
        return None
    return re.findall(r'"([^"]+)"', body)


def _extract_swift_str_map(text, anchor_pattern):
    body = _extract_balanced(text, anchor_pattern, "[", "]")
    if body is None:
        return None
    pairs = re.findall(r'"([^"]+)"\s*:\s*"([^"]+)"', body)
    return dict(pairs)


def _extract_swift_set_map(text, anchor_pattern):
    body = _extract_balanced(text, anchor_pattern, "[", "]")
    if body is None:
        return None
    out = {}
    for k, vals in re.findall(r'"([^"]+)"\s*:\s*\[([^\]]*)\]', body, re.S):
        out[k] = set(re.findall(r'"([^"]+)"', vals))
    return out


def _extract_cpp_set_map(text, anchor_pattern):
    body = _extract_balanced(text, anchor_pattern, "{", "}")
    if body is None:
        return None
    out = {}
    for k, vals in re.findall(r'\{\s*"([^"]+)"\s*,\s*\{([^}]*)\}\s*\}', body, re.S):
        out[k] = set(re.findall(r'"([^"]+)"', vals))
    return out


def _extract_cpp_need_chain(text):
    m = re.search(r"const\s+char\s*\*\s*need\s*=(.*?):\s*nullptr\s*;", text, re.S)
    if not m:
        return None
    pairs = re.findall(r'type\s*==\s*"([^"]+)"\s*\?\s*"([^"]+)"', m.group(1))
    return dict(pairs)


def _extract_single_string(text, pattern):
    m = re.search(pattern, text)
    return m.group(1) if m else None


def check_all(
    schema,
    swift_src,
    cpp_src,
    cli_src,
    py_mod,
    macos_py_bytes=_UNSET,
    plugins_py_bytes=_UNSET,
):
    errors = []

    if macos_py_bytes is _UNSET:
        macos_py_bytes = MACOS_PY_PATH.read_bytes() if MACOS_PY_PATH.is_file() else None
    if plugins_py_bytes is _UNSET:
        plugins_py_bytes = PLUGINS_PY_PATH.read_bytes() if PLUGINS_PY_PATH.is_file() else None

    def expect_eq(label, actual, expected):
        if actual != expected:
            fmt_actual = sorted(actual) if isinstance(actual, set) else actual
            fmt_expected = sorted(expected) if isinstance(expected, set) else expected
            errors.append(
                f"{label} drift:\n  actual:   {fmt_actual}\n  expected: {fmt_expected}"
            )

    expected_required = schema.get("required_manifest_keys", DEFAULT_REQUIRED_MANIFEST_KEYS)
    expect_eq("schema.required_manifest_keys", expected_required, DEFAULT_REQUIRED_MANIFEST_KEYS)
    expected_types = set(schema["types"].keys())
    expected_needs = {k: v["required_file"] for k, v in schema["types"].items()}
    expected_common = set(schema["common_manifest_keys"])
    expected_type_keys = {k: set(v["extra_manifest_keys"]) for k, v in schema["types"].items()}
    expected_caps = set(schema["allowed_capabilities"])
    expected_points = set(schema["allowed_hook_points"])
    expected_theme_top = set(schema["theme_fields"]["top"])
    expected_theme_sections = {
        k: set(v) for k, v in schema["theme_fields"].items() if k != "top"
    }
    expected_version = schema["nova_version"]

    # 1. Python novaplugin.py
    expect_eq("novaplugin.REQUIRED", list(py_mod.REQUIRED), expected_required)
    expect_eq("novaplugin.TYPES", set(py_mod.TYPES), expected_types)
    expect_eq("novaplugin.NEEDS", py_mod.NEEDS, expected_needs)
    expect_eq("novaplugin.COMMON_MANIFEST_KEYS", set(py_mod.COMMON_MANIFEST_KEYS), expected_common)
    expect_eq(
        "novaplugin.TYPE_MANIFEST_KEYS",
        {k: set(v) for k, v in py_mod.TYPE_MANIFEST_KEYS.items()},
        expected_type_keys,
    )
    expect_eq("novaplugin.ALLOWED_CAPABILITIES", set(py_mod.ALLOWED_CAPABILITIES), expected_caps)
    expect_eq("novaplugin.ALLOWED_HOOK_POINTS", set(py_mod.ALLOWED_HOOK_POINTS), expected_points)
    expect_eq("novaplugin.THEME_TOP_KEYS", set(py_mod.THEME_TOP_KEYS), expected_theme_top)
    expect_eq(
        "novaplugin.THEME_SECTION_KEYS",
        {k: set(v) for k, v in py_mod.THEME_SECTION_KEYS.items()},
        expected_theme_sections,
    )
    expect_eq("novaplugin.NOVA_VERSION", py_mod.NOVA_VERSION, expected_version)

    # 2. Swift NovaPlugins.swift
    expect_eq(
        "swift.required",
        _extract_string_list(swift_src, r"static let required\s*=", "[", "]"),
        expected_required,
    )
    expect_eq(
        "swift.types",
        _extract_strings(swift_src, r"static let types\s*=", "[", "]"),
        expected_types,
    )
    expect_eq(
        "swift.needs",
        _extract_swift_str_map(swift_src, r"static let needs\s*="),
        expected_needs,
    )
    expect_eq(
        "swift.commonManifestKeys",
        _extract_strings(swift_src, r"static let commonManifestKeys:\s*Set<String>\s*=", "[", "]"),
        expected_common,
    )
    expect_eq(
        "swift.typeManifestKeys",
        _extract_swift_set_map(swift_src, r"static let typeManifestKeys:\s*\[String:\s*Set<String>\]\s*="),
        expected_type_keys,
    )
    expect_eq(
        "swift.allowedCapabilities",
        _extract_strings(swift_src, r"static let allowedCapabilities:\s*Set<String>\s*=", "[", "]"),
        expected_caps,
    )
    expect_eq(
        "swift.allowedHookPoints",
        _extract_strings(swift_src, r"static let allowedHookPoints:\s*Set<String>\s*=", "[", "]"),
        expected_points,
    )
    expect_eq(
        "swift.themeTopKeys",
        _extract_strings(swift_src, r"static let themeTopKeys:\s*Set<String>\s*=", "[", "]"),
        expected_theme_top,
    )
    expect_eq(
        "swift.themeSectionKeys",
        _extract_swift_set_map(swift_src, r"static let themeSectionKeys:\s*\[String:\s*Set<String>\]\s*="),
        expected_theme_sections,
    )
    expect_eq(
        "swift.novaVersion",
        _extract_single_string(swift_src, r'static let novaVersion\s*=\s*"([^"]+)"'),
        expected_version,
    )

    # 3. C++ NovaPlugins.h (required sibling repo)
    if cpp_src is None:
        errors.append(f"cpp.NovaPlugins.h missing: {CPP_PATH}")
    else:
        expect_eq(
            "cpp.required_keys",
            _extract_string_list(cpp_src, r"required_keys\s*\(\s*\)\s*\{[^=]*=", "{", "}"),
            expected_required,
        )
        expect_eq(
            "cpp.kTypes",
            _extract_strings(cpp_src, r"kTypes\s*=", "{", "}"),
            expected_types,
        )
        expect_eq(
            "cpp.need_chain",
            _extract_cpp_need_chain(cpp_src),
            expected_needs,
        )
        expect_eq(
            "cpp.kCommonKeys",
            _extract_strings(cpp_src, r"kCommonKeys\s*=", "{", "}"),
            expected_common,
        )
        expect_eq(
            "cpp.kTypeKeys",
            _extract_cpp_set_map(cpp_src, r"kTypeKeys\s*="),
            expected_type_keys,
        )
        expect_eq(
            "cpp.kCaps",
            _extract_strings(cpp_src, r"kCaps\s*=", "{", "}"),
            expected_caps,
        )
        expect_eq(
            "cpp.kPoints",
            _extract_strings(cpp_src, r"kPoints\s*=", "{", "}"),
            expected_points,
        )
        expect_eq(
            "cpp.kTop",
            _extract_strings(cpp_src, r"kTop\s*=", "{", "}"),
            expected_theme_top,
        )
        expect_eq(
            "cpp.kSec",
            _extract_cpp_set_map(cpp_src, r"kSec\s*="),
            expected_theme_sections,
        )
        expect_eq(
            "cpp.kFallbackNovaVersion",
            _extract_single_string(cpp_src, r'kFallbackNovaVersion\s*=\s*"([^"]+)"'),
            expected_version,
        )

    # 4. CLI nova_plugin_cli.py (hand-written cmd_schema optional_fields)
    cmd_schema_m = re.search(r"def cmd_schema\b.*?(?=\ndef |\Z)", cli_src, re.S)
    cli_opt_fields = (
        _extract_strings(cmd_schema_m.group(0), r'"optional_fields"\s*:', "[", "]")
        if cmd_schema_m
        else None
    )
    expected_cli_opt_fields = (expected_common - set(py_mod.REQUIRED)) | expected_type_keys["hook"]
    expect_eq("cli.cmd_schema.optional_fields", cli_opt_fields, expected_cli_opt_fields)

    # 5. Cross-repo novaplugin.py byte-for-byte equality
    if macos_py_bytes is None:
        errors.append(f"macos.novaplugin.py missing: {MACOS_PY_PATH}")
    if plugins_py_bytes is None:
        errors.append(f"plugins.novaplugin.py missing: {PLUGINS_PY_PATH}")
    elif macos_py_bytes is not None and macos_py_bytes != plugins_py_bytes:
        errors.append(
            f"novaplugin.py byte drift: {MACOS_PY_PATH} ({len(macos_py_bytes)}B) != "
            f"{PLUGINS_PY_PATH} ({len(plugins_py_bytes)}B)"
        )

    return errors


def run_self_test(schema, swift_src, cpp_src, cli_src, py_mod, macos_py_bytes, plugins_py_bytes):
    baseline = check_all(
        schema,
        swift_src,
        cpp_src,
        cli_src,
        py_mod,
        macos_py_bytes=macos_py_bytes,
        plugins_py_bytes=plugins_py_bytes,
    )
    if baseline:
        print("SELF-TEST FAILED: baseline check_all has errors:", file=sys.stderr)
        for e in baseline:
            print("  -", e, file=sys.stderr)
        return 1

    mutations = [
        (
            "swift.typeManifestKeys (semicolon -> semicolon_mut)",
            swift_src.replace('"shuangpin": ["semicolon"', '"shuangpin": ["semicolon_mut"', 1),
            cpp_src,
            cli_src,
            plugins_py_bytes,
        ),
        (
            "swift.needs (keys.tsv -> keys_mut.tsv)",
            swift_src.replace('"shuangpin": "keys.tsv"', '"shuangpin": "keys_mut.tsv"', 1),
            cpp_src,
            cli_src,
            plugins_py_bytes,
        ),
        (
            "swift.themeSectionKeys (remove card_radius)",
            swift_src.replace('"card_radius", ', "", 1),
            cpp_src,
            cli_src,
            plugins_py_bytes,
        ),
        (
            "cpp.kTypeKeys (remove priority from hook)",
            swift_src,
            cpp_src.replace('{"hook", {"priority", ', '{"hook", {', 1),
            cli_src,
            plugins_py_bytes,
        ),
        (
            "cpp.need_chain (keys.tsv -> keys_mut.tsv)",
            swift_src,
            cpp_src.replace('type == "shuangpin" ? "keys.tsv"', 'type == "shuangpin" ? "keys_mut.tsv"', 1),
            cli_src,
            plugins_py_bytes,
        ),
        (
            "swift.required (id -> id_mut)",
            swift_src.replace('static let required = ["id"', 'static let required = ["id_mut"', 1),
            cpp_src,
            cli_src,
            plugins_py_bytes,
        ),
        (
            "cpp.required_keys (id -> id_mut)",
            swift_src,
            cpp_src.replace('{"id", "type", "name"', '{"id_mut", "type", "name"', 1),
            cli_src,
            plugins_py_bytes,
        ),
        (
            "plugins.novaplugin.py byte drift",
            swift_src,
            cpp_src,
            cli_src,
            plugins_py_bytes + b"\n",
        ),
        (
            "plugins.novaplugin.py missing",
            swift_src,
            cpp_src,
            cli_src,
            None,
        ),
    ]

    failed = []
    for name, m_swift, m_cpp, m_cli, m_plugins_py in mutations:
        if (
            m_swift == swift_src
            and m_cpp == cpp_src
            and m_cli == cli_src
            and m_plugins_py == plugins_py_bytes
        ):
            failed.append(f"{name}: mutation was a no-op")
            continue
        errs = check_all(
            schema,
            m_swift,
            m_cpp,
            m_cli,
            py_mod,
            macos_py_bytes=macos_py_bytes,
            plugins_py_bytes=m_plugins_py,
        )
        if not errs:
            failed.append(f"{name}: NOT caught by check_all()")

    if failed:
        print("SELF-TEST FAILED:", file=sys.stderr)
        for f in failed:
            print("  -", f, file=sys.stderr)
        return 1

    print(f"PASS check_schema_sync --self-test ({len(mutations)}/{len(mutations)} mutations caught)")
    return 0


def main():
    parser = argparse.ArgumentParser(description="Verify plugin_schema.json sync across Python/Swift/C++/CLI.")
    parser.add_argument("--self-test", action="store_true", help="Run in-memory drift mutation tests.")
    args = parser.parse_args()

    sys.path.insert(0, str(ROOT / "scripts"))
    import novaplugin  # noqa: E402

    schema = json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))
    swift_src = SWIFT_PATH.read_text(encoding="utf-8")
    cli_src = CLI_PATH.read_text(encoding="utf-8")
    if not CPP_PATH.is_file():
        print(f"SCHEMA SYNC FAILED: required sibling file missing: {CPP_PATH}", file=sys.stderr)
        sys.exit(1)
    cpp_src = CPP_PATH.read_text(encoding="utf-8")
    macos_py_bytes = MACOS_PY_PATH.read_bytes() if MACOS_PY_PATH.is_file() else None
    plugins_py_bytes = PLUGINS_PY_PATH.read_bytes() if PLUGINS_PY_PATH.is_file() else None

    if args.self_test:
        sys.exit(
            run_self_test(
                schema,
                swift_src,
                cpp_src,
                cli_src,
                novaplugin,
                macos_py_bytes,
                plugins_py_bytes,
            )
        )

    errors = check_all(
        schema,
        swift_src,
        cpp_src,
        cli_src,
        novaplugin,
        macos_py_bytes=macos_py_bytes,
        plugins_py_bytes=plugins_py_bytes,
    )
    if errors:
        print("SCHEMA SYNC FAILED:", file=sys.stderr)
        for e in errors:
            print("  -", e, file=sys.stderr)
        sys.exit(1)

    print("PASS plugin_schema.json synced across Python / Swift / C++ / CLI")


if __name__ == "__main__":
    main()
