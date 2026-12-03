#!/bin/bash
#
# SwapFix 构建脚本（在 macOS + Xcode 上运行）
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/out"
STAGE="$ROOT/build/stage"
OBJ="$ROOT/build/obj"

rm -rf "$OUT" "$STAGE" "$OBJ"
mkdir -p "$OUT" "$STAGE" "$OBJ"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "SDK: $SDK"
clang --version | head -1

# arm64e 优先，失败则退回 arm64
ARCH="arm64e"
TARGET="${ARCH}-apple-ios16.0"
if ! echo 'int main(void){return 0;}' | clang -target "$TARGET" -isysroot "$SDK" -x c - -o "$OBJ/t.bin" 2>/dev/null; then
  echo "arm64e 不可用，改用 arm64"
  ARCH="arm64"
  TARGET="${ARCH}-apple-ios16.0"
fi
echo "TARGET: $TARGET"

CFLAGS=(-target "$TARGET" -isysroot "$SDK" -fobjc-arc -O2 -Wall -Wno-unused-function -Wno-deprecated-declarations)
LDFLAGS=(-Wl,-undefined,dynamic_lookup)

echo "== 编译守护进程 =="
clang "${CFLAGS[@]}" -o "$OBJ/swapfixd" \
  "$ROOT/daemon/main.m" \
  "$ROOT/daemon/sf_kernel.m" \
  "$ROOT/daemon/sf_locate.m" \
  "$ROOT/daemon/sf_apply.m" \
  "$ROOT/daemon/sf_protect.m" \
  -framework Foundation "${LDFLAGS[@]}"

echo "== 编译设置面板 =="
clang "${CFLAGS[@]}" -bundle -o "$OBJ/SwapFix" \
  "$ROOT/prefs/SwapFixRoot.m" \
  "$ROOT/prefs/SwapFixAppPicker.m" \
  -framework UIKit -framework Foundation "${LDFLAGS[@]}"

echo "== 签名 =="
ldid -S"$ROOT/build/ent.plist" "$OBJ/swapfixd"
ldid -S "$OBJ/SwapFix"
codesign -dv "$OBJ/swapfixd" 2>&1 | head -5 || true

echo "== 组织安装树 =="
BUNDLE="$STAGE/var/jb/Library/PreferenceBundles/SwapFix.bundle"
mkdir -p "$BUNDLE"
mkdir -p "$STAGE/var/jb/Library/PreferenceLoader/Preferences"
mkdir -p "$STAGE/var/jb/Library/LaunchDaemons"
mkdir -p "$STAGE/var/jb/usr/local/bin"
mkdir -p "$STAGE/var/jb/usr/share/swapfix"

install -m 0755 "$OBJ/swapfixd" "$STAGE/var/jb/usr/local/bin/swapfixd"
install -m 0755 "$OBJ/SwapFix" "$BUNDLE/SwapFix"
install -m 0644 "$ROOT/prefs/Info.plist" "$BUNDLE/Info.plist"
install -m 0644 "$ROOT/prefs/Root.plist" "$BUNDLE/Root.plist"
install -m 0644 "$ROOT/layout/Library/PreferenceLoader/Preferences/SwapFix.plist" \
  "$STAGE/var/jb/Library/PreferenceLoader/Preferences/SwapFix.plist"
install -m 0644 "$ROOT/layout/Library/LaunchDaemons/com.weishi.swapfixd.plist" \
  "$STAGE/var/jb/Library/LaunchDaemons/com.weishi.swapfixd.plist"
install -m 0644 "$ROOT/docs/README-device.txt" "$STAGE/var/jb/usr/share/swapfix/README.txt"

echo "== 打包 =="
python3 "$ROOT/build/make_deb.py" --stage "$STAGE" --out "$OUT" \
  --version "${SF_VERSION:-1.0.2}" \
  --exec "var/jb/usr/local/bin/swapfixd,var/jb/Library/PreferenceBundles/SwapFix.bundle/SwapFix"

ls -la "$OUT"
shasum -a 256 "$OUT"/*.deb
