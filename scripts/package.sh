#!/bin/bash
# 构建两个应用和演示，各做成一个 dmg，再写一份校验值：scripts/package.sh [输出目录]
# 发布页上的文件就是这样做出来的。文件名不带版本号，「最新版」的下载地址才能一直不变。
# 要公证：签名用「Developer ID Application」证书，再加 PEACEDESK_NOTARY_PROFILE=<名字>，名字是 xcrun notarytool store-credentials 存凭据时起的。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${1:-build}"
NOTARY="${PEACEDESK_NOTARY_PROFILE:-}"
case "$NOTARY:${PEACEDESK_SIGN_IDENTITY:-}" in
  :*) ;;
  *":Developer ID Application: "*) ;;
  *) echo "公证只收「Developer ID Application」证书签的，已停止。" >&2; exit 1 ;;
esac
WORK="$(mktemp -d)"
trap 'hdiutil detach -quiet -force "$WORK/mounted" 2>/dev/null || true; rm -r "$WORK"' EXIT
mkdir "$WORK/mounted"
# 中途停下的话，别留着上一次的校验值，看上去像是做完了。
rm -f "$OUT/SHA256SUMS.txt"
# 映像里的创建时间照本地时间写，别把时区带出去。
export TZ=UTC
# 电脑忙的时候，它偶尔会说 Resource busy，等一下再来就好。
disk_tool() { local left; for left in 4 3 2 1 0; do hdiutil "$@" > /dev/null && return; [ "$left" = 0 ] || sleep 3; done; return 1; }
# 忙的时候，它说做好了，映像却可能还挂着。
eject() { hdiutil info | awk -v image="$1" '/^image-path/ { mine = index($0, image) } mine && /GUID_partition_scheme/ { print $1 }' | while read -r device; do hdiutil detach -quiet "$device"; done; }
for app in PeaceDesk:controller PeaceDeskHost:host PeaceDeskDemo:demo; do
  name="${app%:*}" disk="$WORK/${app%:*}"
  scripts/build-app.sh "${app#*:}" "$OUT"
  mkdir "$disk"
  ditto --norsrc --noextattr "$OUT/$name.app" "$disk/$name.app"
  # 演示双击就能试，不用装。
  [ "$name" = PeaceDeskDemo ] || ln -s /Applications "$disk/Applications"
  volume="$(swift scripts/dmg-window.swift "$name" "$disk")"
  # 带着这台电脑上的路径，就是带着你的用户名，不能发出去。
  if find "$disk" -type f -exec strings -a - {} + | grep -F "$HOME/" >&2; then
    echo "$name 里带着上面这些路径，已停止。" >&2
    exit 1
  fi
  disk_tool create -ov -srcfolder "$disk" -volname "$volume" -fs HFS+ -format UDTO "$disk.cdr"
  eject "$disk.cdr"
  # 终端要是下载来的应用，系统会给它写出的每个文件记一个编号，这台电脑上一直是同一个。拿你做的两个包一比，就知道出自同一台电脑。
  # 删不掉，只能在映像里抹成零。HFS+ 没有校验值，可以直接改。
  mark="$(xattr -px com.apple.provenance "$disk" 2>/dev/null | tr -d ' \n' || true)"
  [ -z "$mark" ] || perl -0777 -pi -e 'BEGIN { $mark = pack "H*", shift } s/\Q$mark\E/substr($mark, 0, 3) . "\0" x 8/ge' "$mark" "$disk.cdr"
  disk_tool convert -ov -format ULMO -o "$OUT/$name.dmg" "$disk.cdr"
  # 映像只在要公证时才签：签了又没公证的，连打开都可能被拦。一次公证连里面的应用一起算。
  if [ -n "$NOTARY" ]; then
    codesign --force --timestamp --sign "$PEACEDESK_SIGN_IDENTITY" "$OUT/$name.dmg"
    xcrun notarytool submit "$OUT/$name.dmg" --keychain-profile "$NOTARY" --wait --timeout 30m | tee "$WORK/notary.txt" || true
    # 没通过时它也可能正常退出，要看结果那一行。
    grep -q '^ *status: Accepted' "$WORK/notary.txt" || { echo "$name 没通过公证，原因用 xcrun notarytool log <上面的 id> --keychain-profile $NOTARY 看。" >&2; exit 1; }
    xcrun stapler staple -q "$OUT/$name.dmg"
  fi
  # 像别人那样打开看一遍。
  disk_tool attach -readonly -nobrowse -noautoopen -mountpoint "$WORK/mounted" "$OUT/$name.dmg"
  codesign --verify --strict "$WORK/mounted/$name.app"
  [ -z "$NOTARY" ] || spctl --assess --type execute "$WORK/mounted/$name.app"
  disk_tool detach "$WORK/mounted"
done
(cd "$OUT" && shasum -a 256 PeaceDesk.dmg PeaceDeskHost.dmg PeaceDeskDemo.dmg | tee SHA256SUMS.txt)
