#!/bin/bash
# 编译独立插件中心 NovaPlugins.app（源码 sources/NovaPlugins.swift + NovaPluginsApp/*.swift），放进 Nova 的 app：
#   scripts/build-plugins-app.sh <Squirrel.app>
# 放在 <Squirrel.app>/Contents/Helpers/NovaPlugins.app。架构跟主程序一致，最低 macOS 13，版本号跟 Nova 一致。
# 只做 ad-hoc 签名；有 Developer ID 证书时 build-nova.sh 再统一重签（由内到外）。
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:?用法：scripts/build-plugins-app.sh <Squirrel.app>}"
OUT="$APP/Contents/Helpers/NovaPlugins.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")
ARCHS=$(lipo -archs "$APP/Contents/MacOS/Squirrel")
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SRC=(sources/NovaPlugins.swift NovaPluginsApp/*.swift)
CACHE_ARGS=()
if [ -n "${CLANG_MODULE_CACHE_PATH:-}" ]; then
  CACHE_ARGS=(-module-cache-path "$CLANG_MODULE_CACHE_PATH")
fi
BINS=()
for arch in $ARCHS; do
  swiftc -O -parse-as-library -swift-version 5 -target "${arch}-apple-macos13.0" \
    ${CACHE_ARGS[@]+"${CACHE_ARGS[@]}"} -o "$TMP/NovaPlugins-${arch}" "${SRC[@]}"
  BINS+=("$TMP/NovaPlugins-${arch}")
done
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
lipo -create "${BINS[@]}" -output "$OUT/Contents/MacOS/NovaPlugins"
sed "s/@VERSION@/${VERSION}/g" NovaPluginsApp/Info.plist > "$OUT/Contents/Info.plist"
[ -f "$APP/Contents/Resources/Rime.icns" ] && cp "$APP/Contents/Resources/Rime.icns" "$OUT/Contents/Resources/"
plutil -lint "$OUT/Contents/Info.plist" > /dev/null
codesign --force --sign - "$OUT"
echo "已放入插件中心：${OUT}（${ARCHS}，${VERSION}）"
