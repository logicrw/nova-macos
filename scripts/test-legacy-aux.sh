#!/bin/bash
# 1.0.5.5 辅助码插件 aux.tsv → 1.0.6 codes.tsv 的升级迁移单测（NovaPlugins.migrateLegacyAux）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cp "$ROOT/scripts/test-legacy-aux.swift" "$T/main.swift"
CLANG_MODULE_CACHE_PATH="$T/clang" SWIFTC_MODULE_CACHE_PATH="$T/swift" TMPDIR="$T" \
  swiftc "$ROOT/sources/NovaPlugins.swift" "$T/main.swift" -o "$T/t"
"$T/t"
