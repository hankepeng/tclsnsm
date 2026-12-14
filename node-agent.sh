#!/bin/bash
# =============================================================================
# node-agent.sh — 为 tclsnsm 节点测试 开启测速环境（iperf3 服务端）
#
# 功能:
#   1. 安装 iperf3（不存在时自动 apt/yum 安装）
#   2. 创建 systemd 服务 tclnode，开机自启，监听指定端口
#   3. 防火墙只放行指定对端 IP（其它来源直接丢弃，避免端口暴露）
#   4. 支持一键卸载
#
# 用法:
#   sudo tclsnsm agent --peer 43.161.228.180 --port 5201     # 对端已装 tclsnsm
#   sudo tclsnsm agent --uninstall
#   curl -fsSL <本脚本URL> | bash -s -- --peer 43.161.228.180 --port 5201
#   curl -fsSL <本脚本URL> | bash -s -- --uninstall
#
# 参数:
#   --peer <IP>      允许连接的对端 IP（必填，除非 --uninstall）
#   --port <PORT>    iperf3 监听端口，默认 5201
#   --uninstall      卸载服务与防火墙规则
#   --help           显示帮助
#
# 依赖: bash, systemd, iperf3, iptables 或 nftables
# 说明: 本脚本只做测速用途，不修改任何现有服务；卸载后完全恢复。
# =============================================================================

PEER=""
PORT=5201
ACTION="install"
SVC="tclnode"

log()  { printf '[tclnode] %s\n' "$*"; }
ok()   { printf '[tclnode] \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '[tclnode] \033[33m!\033[0m %s\n' "$*"; }
err()  { printf '[tclnode] \033[31m✘\033[0m %s\n' "$*"; }

usage() {
  # 用管道执行(curl | bash)时 $0 是 bash 而不是脚本本身，因此不能 sed 读自身
  cat <<'EOF'
node-agent.sh — 为 tclsnsm 节点测试 开启测速环境（iperf3 服务端）

用法:
  # 对端已装 tclsnsm（推荐）
  sudo tclsnsm agent --peer 43.161.228.180 --port 5201
  sudo tclsnsm agent --uninstall

  # 对端没装 tclsnsm：一次性执行，不安装任何东西
  curl -fsSL <脚本URL> | bash -s -- --peer 43.161.228.180 --port 5201
  curl -fsSL <脚本URL> | bash -s -- --uninstall

参数:
  --peer <IP>      允许连接的对端 IP（必填，除非 --uninstall）
  --port <PORT>    iperf3 监听端口，默认 5201
  --uninstall      卸载服务与防火墙规则
  --help           显示帮助

做的事:
  1. 安装 iperf3（apt / yum / dnf）
  2. 创建 systemd 服务 tclnode（开机自启，崩溃自动重启）
  3. 防火墙只放行指定对端 IP，其它来源丢弃
  4. 自检监听端口

卸载: 同一台机器执行 --uninstall 即可，iperf3 本身保留。
EOF
  exit 0
}

# 严格校验 IPv4：4 段且每段 0~255
valid_ipv4() {
  local ip=$1 o
  case "$ip" in ''|*[!0-9.]*|.*|*.|*..*) return 1 ;; esac
  [ "$(printf '%s' "$ip" | awk -F. '{print NF}')" = "4" ] || return 1
  for o in $(printf '%s' "$ip" | tr '.' ' '); do
    case "$o" in ''|*[!0-9]*) return 1 ;; esac
    [ "$o" -le 255 ] 2>/dev/null || return 1
  done
  return 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --peer)      [ -n "$2" ] || { err "--peer 后面缺少 IP"; exit 1; }; PEER="$2"; shift 2 ;;
    --port)      [ -n "$2" ] || { err "--port 后面缺少端口"; exit 1; }; PORT="$2"; shift 2 ;;
    --uninstall) ACTION="uninstall"; shift ;;
    -h|--help)   usage ;;
    *) err "未知参数: $1（用 --help 查看用法）"; exit 1 ;;
  esac
done

[ "$(id -u)" = "0" ] || { err "请用 root 运行（sudo）"; exit 1; }

uninstall_all() {
  log "卸载测速环境..."
  systemctl disable --now "$SVC" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/${SVC}.service"
  systemctl daemon-reload >/dev/null 2>&1 || true
  if command -v nft >/dev/null 2>&1; then
    nft delete table inet tclnode >/dev/null 2>&1 || true
  fi
  if command -v iptables >/dev/null 2>&1; then
    # 卸载时通常不带 --peer，因此按端口清理，不依赖 PEER 是否为空
    iptables -S INPUT 2>/dev/null | grep -F -- "--dport ${PORT}" | sed 's/^-A /-D /' | \
      while read -r rule; do
        # shellcheck disable=SC2086
        iptables $rule >/dev/null 2>&1 || true
      done
  fi
  ok "已卸载（iperf3 本身保留，如不需要可 apt remove iperf3）"
}

if [ "$ACTION" = "uninstall" ]; then
  uninstall_all
  exit 0
fi

[ -n "$PEER" ] || { err "缺少 --peer <对端IP>（用 --help 查看用法）"; exit 1; }
valid_ipv4 "$PEER" || { err "--peer 必须是合法 IPv4（4 段，如 43.161.228.180）"; exit 1; }
case "$PORT" in ''|*[!0-9]*) err "--port 必须是数字"; exit 1 ;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || { err "--port 必须在 1~65535 之间"; exit 1; }

# ---- 1. 安装 iperf3 ----
if ! command -v iperf3 >/dev/null 2>&1; then
  log "安装 iperf3..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1
    apt-get install -y iperf3 >/dev/null 2>&1
  elif command -v yum >/dev/null 2>&1; then
    yum install -y iperf3 >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y iperf3 >/dev/null 2>&1
  fi
fi
command -v iperf3 >/dev/null 2>&1 || { err "iperf3 安装失败，请手动安装后重试"; exit 1; }
ok "iperf3: $(command -v iperf3)"

# ---- 2. systemd 服务 ----
# 常见故障：之前手工跑过 `iperf3 -s -p 5201`，端口一直被占，
# 服务会每 3 秒重启一次并报 "Address already in use"（表现为 activating）。
if command -v ss >/dev/null 2>&1; then
  oldpid=$(ss -lntp 2>/dev/null | awk -v p=":${PORT}" '$4 ~ (p "$")' \
           | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p' | head -1)
  mainpid=$(systemctl show -p MainPID --value "$SVC" 2>/dev/null)
  if [ -n "$oldpid" ] && [ "$oldpid" != "${mainpid:-0}" ]; then
    oldcmd=$(tr '\0' ' ' < "/proc/$oldpid/cmdline" 2>/dev/null)
    case "$oldcmd" in
      *iperf3*)
        warn "端口 ${PORT} 被旧的 iperf3 占用（pid ${oldpid}），先停止它"
        kill "$oldpid" 2>/dev/null || true
        sleep 2 ;;
      *)
        err "端口 ${PORT} 被其它程序占用：${oldcmd:-未知}，请先释放后重试"
        exit 1 ;;
    esac
  fi
fi

log "创建服务 ${SVC}.service（端口 $PORT）..."
cat > "/etc/systemd/system/${SVC}.service" <<EOF
[Unit]
Description=tclsnsm node agent (iperf3 server)
After=network-online.target

[Service]
ExecStart=$(command -v iperf3) -s -p ${PORT}
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now "$SVC" >/dev/null 2>&1
sleep 1
if systemctl is-active --quiet "$SVC"; then
  ok "服务已启动并设为开机自启"
else
  err "服务启动失败，查看: journalctl -u ${SVC} -n 20"
  exit 1
fi

# ---- 3. 防火墙：只放行对端 ----
log "配置防火墙：仅允许 ${PEER} 连接 ${PORT}..."
if command -v nft >/dev/null 2>&1; then
  nft delete table inet tclnode >/dev/null 2>&1 || true
  nft add table inet tclnode
  nft add chain inet tclnode pre '{ type filter hook prerouting priority -150; policy accept; }'
  nft add rule inet tclnode pre tcp dport "$PORT" ip saddr "$PEER" accept
  nft add rule inet tclnode pre tcp dport "$PORT" drop
  ok "nftables 规则已生效（其它来源丢弃）"
elif command -v iptables >/dev/null 2>&1; then
  iptables -C INPUT -p tcp --dport "$PORT" -s "$PEER" -j ACCEPT 2>/dev/null || \
    iptables -I INPUT 1 -p tcp --dport "$PORT" -s "$PEER" -j ACCEPT
  iptables -C INPUT -p tcp --dport "$PORT" -j DROP 2>/dev/null || \
    iptables -I INPUT 2 -p tcp --dport "$PORT" -j DROP
  ok "iptables 规则已生效（其它来源丢弃）"
else
  warn "未找到 nft/iptables，端口对所有人开放，请自行加防火墙"
fi

# ---- 4. 自检 ----
if command -v ss >/dev/null 2>&1; then
  if ss -lntp 2>/dev/null | grep -q ":${PORT}"; then
    ok "监听确认: 0.0.0.0:${PORT}"
  else
    warn "未看到 ${PORT} 监听，请检查 journalctl -u ${SVC}"
  fi
fi

printf '\n'
ok "部署完成。回到 tclsnsm 所在机器，选择菜单 6 → 5 开始测试。"
log "卸载命令: curl -fsSL <本脚本URL> | bash -s -- --uninstall --port ${PORT}"
exit 0
