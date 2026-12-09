#!/bin/bash
# 使用引导的单元测试：文案和数据（guide.json）、按打法换算按键、练习判断、打开时机、练习框接字。
# 不碰输入法，不发按键，不读写 ~/Library 下 Nova 的任何东西。
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -O -swift-version 5 -o "$OUT/guide-tests" \
  NovaGuide/GuideCore.swift NovaGuide/PracticeTextView.swift NovaGuide/Tests/main.swift
"$OUT/guide-tests" "$PWD"
