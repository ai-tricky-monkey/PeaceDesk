#!/bin/bash
# 构建并签名一个应用：scripts/build-app.sh controller|host|demo [输出目录]
# demo 是给只有一台 Mac 的人先试的：主控端是真的，那台 Mac 是假的。
# 用哪张证书签名由你定：PEACEDESK_SIGN_IDENTITY=<证书名>。一直用同一张，系统授权才不会在每次重新构建后失效。
# 没有证书：钥匙串访问 → 证书助理 → 创建证书…，类型选「代码签名」。只想看看能不能编过，就写 PEACEDESK_SIGN_IDENTITY=-，用临时签名。
set -euo pipefail
cd "$(dirname "$0")/.."

ROLE="${1:-}"
OUT="${2:-build}"
IDENTITY="${PEACEDESK_SIGN_IDENTITY:-}"
SCRATCH="${PEACEDESK_SCRATCH:-$HOME/Library/Caches/PeaceDesk-build.noindex}"
CONFIG="${PEACEDESK_CONFIG:-release}"

case "$ROLE" in
  controller) PRODUCT=PeaceDesk; BUNDLE_ID=io.peacedesk.controller ;;
  host) PRODUCT=PeaceDeskHost; BUNDLE_ID=io.peacedesk.host ;;
  demo) PRODUCT=PeaceDeskDemo; BUNDLE_ID=io.peacedesk.demo ;;
  *) echo "用法：scripts/build-app.sh controller|host|demo [输出目录]" >&2; exit 2 ;;
esac

# 不能用 grep -q：它一找到就退出，前一个命令写不进管道，pipefail 会当成没找到。
if [ -z "$IDENTITY" ]; then
  echo "先写明用哪张证书签名：PEACEDESK_SIGN_IDENTITY=<证书名> scripts/build-app.sh …。怎么建证书见这个脚本开头。" >&2
  exit 1
elif [ "$IDENTITY" = - ]; then
  echo "用临时签名：每次重新构建以后，系统授权都要重新给一遍。" >&2
# 自己建的证书没有被系统标成「信任」时，带 -v 就查不到它，可是照样能签。
elif ! security find-identity -p codesigning | grep -F "\"$IDENTITY\"" > /dev/null; then
  echo "钥匙串里没有签名证书「${IDENTITY}」，已停止。" >&2
  exit 1
fi

BUILD=(swift build -c "$CONFIG" --scratch-path "$SCRATCH") BINARY="$PRODUCT"
# 假的那台 Mac 在测试用的模块里，要开着调试开关才编得进去。开关不一样，编译目录就得分开。
[ "$ROLE" = demo ] && BUILD=(swift build -c "$CONFIG" --scratch-path "$SCRATCH-demo" -Xswiftc -enable-testing -Xswiftc -DDEBUG) BINARY=peacedesk-demo
"${BUILD[@]}" --product "$BINARY"
BIN="$("${BUILD[@]}" --show-bin-path)"

APP="$OUT/$PRODUCT.app"
if [ -e "$APP" ]; then
  # 只清掉自己上次生成的包
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null)" = "$BUNDLE_ID" ] || { echo "$APP 不是本脚本生成的，不覆盖。" >&2; exit 1; }
  rm -r "$APP"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/$BINARY" "$APP/Contents/MacOS/$PRODUCT"
if [ "$ROLE" = demo ]; then
  cp Resources/PeaceDesk.icns "$APP/Contents/Resources/"
  cp Resources/PeaceDesk-Info.plist "$APP/Contents/Info.plist"
  # 演示不在局域网里找别的 Mac，也不接快捷网址，那几条就不带了。
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName PeaceDesk Demo" -c "Set :CFBundleName PeaceDesk Demo" -c "Set :CFBundleExecutable $PRODUCT" -c "Set :CFBundleIdentifier $BUNDLE_ID" \
    -c "Delete :NSBonjourServices" -c "Delete :NSLocalNetworkUsageDescription" -c "Delete :CFBundleURLTypes" "$APP/Contents/Info.plist"
else
  cp "Resources/$PRODUCT.icns" "$APP/Contents/Resources/"
  cp "Resources/$PRODUCT-Info.plist" "$APP/Contents/Info.plist"
fi
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
# 每种语言一个文件夹。两个应用要的授权不一样，InfoPlist.strings 各拿各的；演示和 Info.plist 一样照 PeaceDesk 的来，也不带「本地网络」那一句。
for language in Resources/*.lproj; do
  folder="$APP/Contents/Resources/$(basename "$language")"
  mkdir "$folder"
  cp "$language/Localizable.strings" "$language/Localizable.stringsdict" "$language/Credits.html" "$folder/"
  if [ "$ROLE" = demo ]; then
    sed '/^"NSLocalNetworkUsageDescription"/d' "$language/PeaceDesk-InfoPlist.strings" > "$folder/InfoPlist.strings"
  else
    cp "$language/$PRODUCT-InfoPlist.strings" "$folder/InfoPlist.strings"
  fi
done
for bundle in "$BIN"/*.bundle; do
  [ -e "$bundle" ] && cp -R "$bundle" "$APP/Contents/Resources/"
done
strip -Sx "$APP/Contents/MacOS/$PRODUCT"

# 公证要求签名带苹果的时间戳；自己建的证书用不着，也省得每次联网。
case "$IDENTITY" in "Developer ID Application: "*) STAMP=--timestamp ;; *) STAMP=--timestamp=none ;; esac
# 首次使用证书时钥匙串可能弹窗等人点，无人值守时不能一直卡着
perl -e 'alarm shift; exec @ARGV' 60 \
  codesign --force --options runtime "$STAMP" --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP" \
  || { echo "签名失败或等待超过 60 秒（钥匙串可能在等你点「允许」）。" >&2; exit 1; }
codesign --verify --strict "$APP"
echo "$APP"
