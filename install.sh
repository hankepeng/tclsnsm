#!/bin/bash
# tclsnsm 一键安装器
# 用法: curl -fsSL https://raw.githubusercontent.com/hankepeng/tclsnsm/main/install.sh | sudo bash
# 作用: 下载主脚本 -> 安装到 /usr/local/bin/tclsnsm -> 启动菜单
set -u

REPO_RAW="https://raw.githubusercontent.com/hankepeng/tclsnsm/main"
MIRRORS=("" "https://ghfast.top/" "https://gh-proxy.com/" "https://ghproxy.net/")
TMP="/tmp/tclsnsm.sh"
BIN="/usr/local/bin/tclsnsm"

echo "== tclsnsm 一键安装 =="

if [ "$(id -u)" -ne 0 ]; then
  echo "✘ 需要 root 权限，请用:"
  echo "  curl -fsSL https://raw.githubusercontent.com/hankepeng/tclsnsm/main/install.sh | sudo bash"
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "-- 未找到 curl，正在安装 ..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y curl
  elif command -v yum >/dev/null 2>&1; then
    yum install -y curl
  else
    echo "✘ 请先手动安装 curl"; exit 1
  fi
fi

OK=0
for M in "${MIRRORS[@]}"; do
  echo "-- 下载主脚本: ${M}${REPO_RAW}/tclsnsm.sh"
  if curl -fsSL --connect-timeout 10 --max-time 60 -o "$TMP" "${M}${REPO_RAW}/tclsnsm.sh" \
     && [ "$(stat -c%s "$TMP" 2>/dev/null || echo 0)" -gt 5000 ]; then
    OK=1; break
  fi
done

if [ "$OK" != "1" ]; then
  echo "✘ 下载失败，请检查网络，或改用镜像："
  echo "  curl -fsSL https://ghfast.top/${REPO_RAW}/install.sh | sudo bash"
  exit 1
fi

bash -n "$TMP" || { echo "✘ 脚本校验失败"; exit 1; }
install -m755 "$TMP" "$BIN" || { echo "✘ 安装失败"; exit 1; }
rm -f "$TMP"

echo "✔ 已安装: $BIN"
echo ""

# 有终端就直接进菜单，否则给出后续命令
if [ -c /dev/tty ]; then
  exec "$BIN" </dev/tty
else
  echo "后续直接运行: sudo tclsnsm"
fi
