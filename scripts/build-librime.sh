#!/bin/bash
# 编带 Nova 补丁的 librime，替换 lib/librime.1.dylib。
#
# 补丁 nova-lm/librime-nova.patch：全拼、小鹤等双拼方案下，preedit 和未转换上屏里没转换的那段输入
# 按 nova_qp_map 换回用户打的字母（不再露出内部的自然码编码）。自然码下行为不变。
# 补丁 nova-lm/librime-lua-gc.patch：给 librime-lua 启用 Lua 5.4 分代 GC 并将每键全量回收改为限量步进，
# 消除活跃敲键 ~7 ms 全量 GC 卡顿，同时保持内存水位平稳。
#
# 编译配置照官方 1.16.0 发布版：arm64 + x86_64 通用二进制，最低 macOS 13，
# 依赖用官方预编译包 rime-deps-a251145-macOS-universal，boost 只用头文件（Homebrew 的即可）。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
R=librime
PATCH="$ROOT/nova-lm/librime-nova.patch"
LUA_PATCH="$ROOT/nova-lm/librime-lua-gc.patch"
LUA_URL="https://github.com/hchunhui/librime-lua.git"
LUA_SHA="6da5d6cedb853380ed1b5b9b6979cb1a9c028353"
LUA_THIRDPARTY_SHA="9e5bb71db1544913f8005dadc3df8439c00d08b7"
LUA_DIR="$ROOT/.scratch/dl/librime-lua"
DEPS=rime-deps-a251145-macOS-universal.tar.bz2
DEPS_URL=https://github.com/rime/librime/releases/download/1.16.0/$DEPS
BOOST_INC="${BOOST_INCLUDE_DIR:-$(brew --prefix)/include}"

test -f "$BOOST_INC/boost/version.hpp" || { echo "找不到 boost 头文件：$BOOST_INC（brew install boost）"; exit 1; }

# 补丁：没打过才打；已经打过就跳过。
# 子模块里残留着旧版补丁（补丁文件更新过）时，新补丁打不上：先把 librime/src 还原成子模块原样
# （改过的文件 checkout 回去，补丁新加的文件删掉），再打新补丁。
if git -C "$R" apply --reverse --check "$PATCH" 2>/dev/null; then
  echo "补丁已打过"
else
  if ! git -C "$R" apply --check "$PATCH" 2>/dev/null; then
    echo "补丁打不上（librime/src 里可能残留旧版补丁），还原 librime/src："
    git -C "$R" status --short -- src | sed 's/^/  /'
    git -C "$R" checkout -- src
    git -C "$R" clean -fd -- src | sed 's/^/  /'
    git -C "$R" apply --check "$PATCH" || { echo "还原后补丁仍打不上：$PATCH"; exit 1; }
  fi
  git -C "$R" apply "$PATCH"
  echo "已打补丁 $PATCH"
fi

# 官方预编译依赖
if [ ! -f "$R/lib/libmarisa.a" ]; then
  mkdir -p .scratch/dl
  [ -f ".scratch/dl/$DEPS" ] || curl -fsSL -o ".scratch/dl/$DEPS" "$DEPS_URL"
  tar -xjf ".scratch/dl/$DEPS" -C "$R"
fi

# 准备锁版本的 librime-lua（含内建 Lua 5.4.9）并打分代/限量 GC 补丁
if [ ! -d "$LUA_DIR/.git" ]; then
  mkdir -p .scratch/dl
  git clone "$LUA_URL" "$LUA_DIR"
fi
if [ "$(git -C "$LUA_DIR" rev-parse HEAD)" != "$LUA_SHA" ]; then
  git -C "$LUA_DIR" checkout -- src/ 2>/dev/null || true
  git -C "$LUA_DIR" checkout "$LUA_SHA"
fi
if [ ! -f "$LUA_DIR/thirdparty/lua5.4/lua.h" ]; then
  rm -rf "$LUA_DIR/thirdparty"
  git clone "$LUA_DIR" "$LUA_DIR/thirdparty"
  git -C "$LUA_DIR/thirdparty" checkout "$LUA_THIRDPARTY_SHA"
fi
if git -C "$LUA_DIR" apply --reverse --check "$LUA_PATCH" 2>/dev/null; then
  echo "librime-lua 补丁已打过"
else
  git -C "$LUA_DIR" checkout -- src/
  git -C "$LUA_DIR" apply "$LUA_PATCH"
  echo "已打补丁 $LUA_PATCH"
fi

ln -sfn "$LUA_DIR" "$R/plugins/lua"
trap 'rm -f "$R/plugins/lua"' EXIT

# data/minimal 是 tools 编译时要拷的文件，丢了就从 git 恢复
git -C "$R" checkout -- data/minimal

cmake -S "$R" -B "$R/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
  -DBUILD_MERGED_PLUGINS=OFF \
  -DENABLE_EXTERNAL_PLUGINS=ON \
  -DBUILD_TEST=OFF \
  -DBoost_INCLUDE_DIR="$BOOST_INC"
cmake --build "$R/build" --target rime rime-lua -j "$(sysctl -n hw.ncpu)"

cp -L "$R/build/lib/librime.1.dylib" lib/librime.1.dylib
cp -L "$R/build/lib/rime-plugins/librime-lua.dylib" lib/rime-plugins/librime-lua.dylib
install_name_tool -id "@rpath/librime-lua.dylib" lib/rime-plugins/librime-lua.dylib
# 拷出来的 dylib 签名是坏的，加载或读它的进程（lipo、评测工具）会被系统 SIGKILL。补一个临时签名；发布时 build-nova.sh 再用 Developer ID 签 app 里的那份。
codesign -s - -f lib/librime.1.dylib lib/rime-plugins/librime-lua.dylib
xcrun lipo -archs lib/librime.1.dylib
xcrun lipo -archs lib/rime-plugins/librime-lua.dylib
echo "LIBRIME_OK"
