#!/bin/bash
# 构建两个应用和演示，各打成一个 zip，再写一份校验值：scripts/package.sh [输出目录]
# 发布页上的文件就是这样做出来的。文件名不带版本号，「最新版」的下载地址才能一直不变。
set -euo pipefail
cd "$(dirname "$0")/.."
# 压缩包里记着文件的本地时间，用 UTC，不把所在的时区带出去。
export TZ=UTC

OUT="${1:-build}"
CHECK="$(mktemp -d)"
trap 'rm -r "$CHECK"' EXIT
for app in PeaceDesk:controller PeaceDeskHost:host PeaceDeskDemo:demo; do
  name="${app%:*}"
  scripts/build-app.sh "${app#*:}" "$OUT"
  [ -e "$OUT/$name.zip" ] && rm "$OUT/$name.zip"
  # 不带扩展属性：带着的话，用 unzip 解开会多出一堆 ._ 文件，签名就验不过了。
  ditto -c -k --norsrc --noextattr --keepParent "$OUT/$name.app" "$OUT/$name.zip"
  unzip -q "$OUT/$name.zip" -d "$CHECK"
  codesign --verify --strict "$CHECK/$name.app"
  # 带着这台电脑上的路径，就是带着你的用户名，不能发出去。
  if find "$CHECK/$name.app" -type f -exec strings -a - {} + | grep -F "$HOME/" >&2; then
    echo "$name 里带着上面这些路径，已停止。" >&2
    exit 1
  fi
done
(cd "$OUT" && shasum -a 256 PeaceDesk.zip PeaceDeskHost.zip PeaceDeskDemo.zip | tee SHA256SUMS.txt)
