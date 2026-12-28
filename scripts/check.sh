#!/bin/bash
# 交付前的检查：测试、翻译、本机画面实测、两个安装包的安全设置。任何一项不过就以 1 退出。
# 用法：scripts/check.sh [--skip-bench]
# 实测约 7 分钟，机器要比较空闲；太忙时会写「未测」，既不算过也不算不过。
# 画面测试和实测会用硬件视频编码器。它的系统驱动崩过一次，整台 Mac 重启，所以跑之前先把手头的东西存好。
set -uo pipefail
cd "$(dirname "$0")/.."

export PEACEDESK_SCRATCH="${PEACEDESK_SCRATCH:-$HOME/Library/Caches/PeaceDesk-build.noindex}"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT
# 不等的话，正在跑的测试会留在后台接着用编码器，马上重跑就又有两个进程同时在用。
# 后面接着 tee 时，它先被 Ctrl-C 结束，再往外写就会收到 SIGPIPE。不忽略的话，等不到测试跑完自己就没了。
trap 'trap "" INT PIPE; touch "$WORK/stop"; echo "正在等手上这组跑完" >&2; wait; exit 130' INT
failed=0
pass() { echo "通过    $1"; }
fail() { echo "不通过  $1"; failed=1; }
# xctest 出错时会把环境变量整个打印出来，里面可能有密钥，所以只给它最少的几个。
clean() { env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" LANG=zh_CN.UTF-8 "$@"; }

echo "== 测试"
if swift build --build-tests --scratch-path "$PEACEDESK_SCRATCH" > "$WORK/build" 2>&1; then
  BIN="$(swift build --show-bin-path --scratch-path "$PEACEDESK_SCRATCH")"
  run() { [ -e "$WORK/stop" ] && return; clean xcrun xctest "$BIN/$1.xctest" > "$WORK/$1" 2>&1; echo $? > "$WORK/$1.code"; }
  # 各组互不相干，同时跑。用硬件编码器的两组排成一队：驱动崩的那次，正有好几个进程同时在用它。
  { run PeaceDeskMediaTests; run PeaceDeskControlKitTests; } &
  for bundle in "$BIN"/PeaceDesk*Tests.xctest; do
    name="$(basename "$bundle" .xctest)"
    case "$name" in PeaceDeskMediaTests | PeaceDeskControlKitTests) ;; *) run "$name" & ;; esac
  done
  wait
  for bundle in "$BIN"/PeaceDesk*Tests.xctest; do
    name="$(basename "$bundle" .xctest)"
    if [ "$(cat "$WORK/$name.code")" = 0 ]; then
      pass "${name}：$(grep -aoE 'Executed [0-9]+ tests, with .*failures' "$WORK/$name" | tail -1)"
    else
      fail "$name"
      grep -aE 'error:|Fatal|failed \(' "$WORK/$name" | sort -u | cut -c1-300 | head -20
    fi
  done
else
  fail "编译"
  grep -E 'error: ' "$WORK/build" | sort -u | head -20
fi

echo "== 翻译"
if scripts/check-translations > "$WORK/translations" 2>&1; then
  pass "$(tail -1 "$WORK/translations")"
else
  fail "翻译"
  cat "$WORK/translations"
fi

if [ "${1:-}" != "--skip-bench" ]; then
  echo "== 本机画面实测"
  if swift build -c release --product peacedesk-bench --scratch-path "$PEACEDESK_SCRATCH" > "$WORK/build" 2>&1; then
    clean "$(swift build -c release --show-bin-path --scratch-path "$PEACEDESK_SCRATCH")/peacedesk-bench" || failed=1
  else
    fail "编译 peacedesk-bench"
    grep -E 'error: ' "$WORK/build" | sort -u | head -20
  fi
fi

echo "== 安装包"
for role in controller host; do
  if ! scripts/build-app.sh "$role" "$WORK" > "$WORK/build" 2>&1; then
    fail "构建 $role"
    tail -5 "$WORK/build"
  fi
done
for app in PeaceDesk PeaceDeskHost; do
  [ -d "$WORK/$app.app" ] || continue
  codesign -dv "$WORK/$app.app" 2>&1 | grep 'flags=.*(runtime)' > /dev/null && pass "$app 开着加固运行时" || fail "$app 没有加固运行时"
  [ -z "$(codesign -d --entitlements - --xml "$WORK/$app.app" 2>/dev/null)" ] && pass "$app 没有放宽任何权限" || fail "$app 带着权限声明"
  codesign -d -r- "$WORK/$app.app" 2>&1 | grep 'certificate leaf' > /dev/null && pass "$app 用固定证书签名" || fail "$app 不是用固定证书签名，重装后要重新授权"
  clean "$WORK/$app.app/Contents/MacOS/$app" --version > /dev/null && pass "$app 能启动" || fail "$app 启动失败"
  [ "$(strings -a - "$WORK/$app.app/Contents/MacOS/$app" | grep -cF "$HOME/")" = 0 ] && pass "$app 里没有这台电脑上的路径" || fail "$app 里带着这台电脑上的路径"
  [ -f "$WORK/$app.app/Contents/Resources/LICENSE" ] && [ -f "$WORK/$app.app/Contents/Resources/THIRD_PARTY_NOTICES.md" ] && pass "$app 带着许可证" || fail "$app 没带许可证"
  # 少一张表，用那种语言的人就会看到别的语言。
  missing="$(for language in en zh-Hans zh-Hant; do for table in Localizable.strings Localizable.stringsdict InfoPlist.strings; do [ -f "$WORK/$app.app/Contents/Resources/$language.lproj/$table" ] || echo "$language/$table"; done; done | tr '\n' ' ')"
  [ -z "$missing" ] && pass "$app 带着三种语言" || fail "$app 里少了 $missing"
done
if [ -d "$WORK/PeaceDesk.app" ]; then
  controller="$WORK/PeaceDesk.app/Contents/MacOS/PeaceDesk"
  # 主控端装在人面前的那台上：不能录屏、不能接受网络连接、不能替人操作这台 Mac。
  # 里面剩下的 bind/listen/accept 是给终端用的本机套接字文件，不走网络。
  found="$( { otool -L "$controller"; nm -u "$controller"; strings - "$controller"; } | grep -oE 'ScreenCaptureKit|SCStream|NWListener|CGEventPost|CGVirtualDisplay|SACLockScreen' | sort -u | tr '\n' ' ')"
  [ -z "$found" ] && pass "PeaceDesk 里没有录屏、监听、注入的代码" || fail "PeaceDesk 里有不该有的代码：$found"
fi

[ $failed -eq 0 ] && echo "全部通过" || echo "有没通过的"
exit $failed
