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

  work="$(mktemp -d)" old="$folder/$name.app"
  # 先推出再删：磁盘映像就挂在这个文件夹里。换到一半停下的，把旧的放回去。
  trap 'hdiutil detach -quiet -force "$work/disk" 2>/dev/null || true; [ -e "$old" ] || [ ! -e "$work/old.app" ] || mv "$work/old.app" "$old"; rm -r "$work"' EXIT
  echo "→ 下载 / Downloading $name.dmg"
  curl -fL --progress-bar -o "$work/$name.dmg" "$from/$name.dmg"
  curl -fsSL -o "$work/SHA256SUMS.txt" "$from/SHA256SUMS.txt"

  (cd "$work" && grep -F "  $name.dmg" SHA256SUMS.txt | shasum -a 256 -c --status -) || stop "下载的文件和发布页上的校验值对不上，再下一次。" "The download does not match its checksum. Try again."
  mkdir "$work/disk"
  hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/disk" "$work/$name.dmg" || stop "打不开下载的磁盘映像，没有安装。" "Could not open the disk image. Nothing was installed."
  local new="$work/disk/$name.app" was renewed=0
  codesign --verify --strict "$new" 2>/dev/null || stop "签名验不过，没有安装。" "The signature is not valid. Nothing was installed."
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$new/Contents/Info.plist")" = "$id" ] || stop "下载到的不是 ${name}，没有安装。" "This is not $name. Nothing was installed."

  # 整份复制好了再换。复制到一半断了，装着的那一份还在。
  ditto "$new" "$work/new.app" || stop "复制没有成功，没有安装。" "Copying failed. Nothing was installed."
  if [ -e "$old" ]; then
    # 系统授权跟着签名证书走。换了证书，要么是发布说明里说过的，要么就是有人动了手脚。装着的那一份本来就残缺，就没有证书可比。
    was="$(codesign -d -r- "$old" 2>/dev/null | sed 's/^designated => //')" || was=""
    if [ -n "$was" ] && ! codesign --verify --strict -R="$was" "$new" 2>/dev/null; then renewed=1; fi
    # 0.9.3 起，从自己做的证书换成了苹果开发者证书。只有这一种换法不用问。
    if [ "$renewed" = 1 ] && [ "$accepts_new_certificate" = 0 ] && ! { [[ "$was" == *'certificate leaf = H"4827f867af53ad3b8a9224cf853ce4af6a07f771"'* ]] &&
      codesign --verify --strict -R="identifier \"$id\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = DKKEBGWM7P" "$new" 2>/dev/null; }; then
      stop "新版的签名证书和你装着的那一份不一样，没有安装。发布说明里写明换了证书，再用下面这一行装。" \
           "The new version is signed with a different certificate. Nothing was installed. If the release notes announce this, install it with the line below.
  curl -fsSL https://raw.githubusercontent.com/ai-tricky-monkey/PeaceDesk/main/install.sh | ${PEACEDESK_APPLICATIONS:+PEACEDESK_APPLICATIONS=\"$folder\" }bash -s -- $role --new-certificate"
    fi
    mv "$old" "$work/old.app" || stop "换不掉装着的那一份，没有安装。它可能是另一个账号装的：用那个账号再装，或者先把它移到废纸篓。" \
      "Cannot replace the installed copy. Nothing was installed. It may belong to another account: use that account, or move the app to the Trash first."
  fi
  mv "$work/new.app" "$old" || { rm -rf "$old"; stop "放不进 ${folder}，已经还原。" "Cannot put it into $folder. Everything is back as it was."; }
  echo "✓ $old $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$old/Contents/Info.plist")"
  if [ "$renewed" = 1 ] && [ "$role" != demo ]; then
    printf '! %s\n  %s\n' "换了签名证书，系统把它当成新的应用：以前给过的授权，要到「系统设置 → 隐私与安全性」里关掉再打开。配对还在。" \
      "The signing certificate changed, so macOS treats this as a new app. In System Settings → Privacy & Security, turn each permission it had off and on again. Pairing stays."
  fi
  [ -n "${PEACEDESK_APPLICATIONS:-}" ] || open "$old"
}

main "$@"
