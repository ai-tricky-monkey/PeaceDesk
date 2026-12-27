#!/bin/bash
# 下载最新版 PeaceDesk，核对过再装进「应用程序」。
# Downloads the latest PeaceDesk, checks it, and puts it into Applications.
#
#   curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash              你拿来控制的那台 / the Mac you control from
#   curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash -s -- host   要被控制的那台 / the Mac to be controlled
#   curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | bash -s -- demo   只有一台 Mac，先试试 / one Mac only, just to try it
#
# 下载、核对、复制，装好就打开它。不要管理员密码，不改系统设置，不留后台程序。
# It downloads, checks and copies the app, then opens it. No administrator password, no system settings, nothing left running in the background.
set -euo pipefail

stop() { printf '✗ %s\n  %s\n' "$1" "$2" >&2; exit 1; }

# 整段放进函数里：万一只下载到半个脚本，就一行也不会执行。
main() {
  local role=controller accepts_new_certificate=0 name id argument
  for argument in "$@"; do
    case "$argument" in
      controller | host | demo) role="$argument" ;;
      --new-certificate) accepts_new_certificate=1 ;;
      *) stop "不认识「${argument}」。" "Usage: install.sh [controller|host|demo] [--new-certificate]" ;;
    esac
  done
  case "$role" in
    controller) name=PeaceDesk id=io.peacedesk.controller ;;
    host) name=PeaceDeskHost id=io.peacedesk.host ;;
    demo) name=PeaceDeskDemo id=io.peacedesk.demo ;;
  esac

  [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] || stop "只支持 Apple 芯片的 Mac。" "PeaceDesk needs a Mac with Apple silicon."
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ] || stop "要 macOS 26 或更新的系统。" "PeaceDesk needs macOS 26 or later."
  local folder="${PEACEDESK_APPLICATIONS:-/Applications}" from="${PEACEDESK_DOWNLOADS:-https://github.com/ai-tricky-monkey/PeaceDesk/releases/latest/download}"
  [ "$role" != host ] || [ "$folder" = /Applications ] || stop "PeaceDeskHost 只能装进「应用程序」。去掉 PEACEDESK_APPLICATIONS 再装。" "PeaceDeskHost has to be in /Applications. Run again without PEACEDESK_APPLICATIONS."
  [ -w "$folder" ] || stop "写不进 ${folder}。换成管理员账号再装。只装 PeaceDesk 的话，也可以先建好 ~/Applications，再在 bash 前面加上 PEACEDESK_APPLICATIONS=\"\$HOME/Applications\"。" \
    "Cannot write to $folder. Use an administrator account. For PeaceDesk only, you can also create ~/Applications and put PEACEDESK_APPLICATIONS=\"\$HOME/Applications\" before bash."
  if pgrep -xq "$name"; then stop "${name} 正开着，先退出再装。" "$name is running. Quit it first."; fi

  work="$(mktemp -d)"
  trap 'rm -r "$work"' EXIT
  echo "→ 下载 / Downloading $name.zip"
  curl -fL --progress-bar -o "$work/$name.zip" "$from/$name.zip"
  curl -fsSL -o "$work/SHA256SUMS.txt" "$from/SHA256SUMS.txt"

  (cd "$work" && grep -F "  $name.zip" SHA256SUMS.txt | shasum -a 256 -c --status -) || stop "下载的文件和发布页上的校验值对不上，再下一次。" "The download does not match its checksum. Try again."
  ditto -x -k "$work/$name.zip" "$work/new"
  local new="$work/new/$name.app" old="$folder/$name.app"
  codesign --verify --strict "$new" 2>/dev/null || stop "签名验不过，没有安装。" "The signature is not valid. Nothing was installed."
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$new/Contents/Info.plist")" = "$id" ] || stop "下载到的不是 ${name}，没有安装。" "This is not $name. Nothing was installed."

  if [ -e "$old" ]; then
    # 系统授权跟着签名证书走。换了证书，要么是发布说明里说过的，要么就是有人动了手脚。
    if [ "$accepts_new_certificate" = 0 ] && ! codesign --verify --strict -R="$(codesign -d -r- "$old" 2>/dev/null | sed 's/^designated => //')" "$new" 2>/dev/null; then
      stop "新版的签名证书和你装着的那一份不一样，没有安装。发布说明里写明换了证书，再加上 --new-certificate 装一次。" \
           "The new version is signed with a different certificate. Nothing was installed. If the release notes announce this, run again with --new-certificate."
    fi
    mv "$old" "$work/old.app"
  fi
  # 复制到一半断了，就把旧的放回去。
  if ! ditto "$new" "$old"; then
    [ -e "$old" ] && rm -r "$old"
    [ -e "$work/old.app" ] && mv "$work/old.app" "$old"
    stop "复制到 ${folder} 没有成功，已经还原。" "Copying to $folder failed. Everything is back as it was."
  fi
  echo "✓ $old $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$old/Contents/Info.plist")"
  [ -n "${PEACEDESK_APPLICATIONS:-}" ] || open "$old"
}

main "$@"
