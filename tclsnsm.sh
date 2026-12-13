#!/bin/bash
# =============================================================================
# tclsnsm — Tencent Cloud Lighthouse Server Network Speed Monitoring
#            腾讯云轻量应用服务器 网速监控 / 限速检测工具
#
# 功能:
#   1. 一键测速: 腾讯镜像(基线) / 国内公共镜像 / Cloudflare 境外 / 上传
#   2. 自动判定是否被腾讯云官方限速(公网限速 ≠ 内网限速)
#   3. 按分钟间隔自动测速(cron), 默认 60 分钟
#   4. 历史记录留存与查看
#   5. 全菜单交互, 新手友好
#
# 用法:
#   tclsnsm              进入菜单
#   tclsnsm test         静默测速一次(供 cron 调用)
#   tclsnsm diag         限速诊断
#   tclsnsm history [N]  查看最近 N 条记录(默认 20)
#   tclsnsm status       查看当前配置与定时任务
#   tclsnsm --help       帮助
#
# 依赖:
#   bash 4+, curl, awk, date, cron(cronie/anacron 任选其一)
#   无需 root 也能测速, 但安装定时任务/写入 /etc 需 root
#
# 兼容: Debian 12 / Ubuntu 22.04+ / CentOS 7+(需有 curl)
# 版本: 1.0.0
# =============================================================================

VERSION="1.0.0"
CONF_DIR="/etc/tclsnsm"
CONF="$CONF_DIR/config"
LOG_DIR="/var/log/tclsnsm"
HIST="$LOG_DIR/history.tsv"
BIN="/usr/local/bin/tclsnsm"
WORK="/var/tmp/tclsnsm"

# 测速目标(可用环境变量覆盖)
T_TX="${T_TX:-https://mirrors.cloud.tencent.com/ubuntu/ls-lR.gz}"        # 腾讯镜像(基线)
T_CN="${T_CN:-https://mirrors.tuna.tsinghua.edu.cn/debian/ls-lR.gz}"     # 国内公共镜像
T_OS="${T_OS:-https://speed.cloudflare.com/__down?bytes=50000000}"       # 境外
T_UP="${T_UP:-https://speed.cloudflare.com/__up}"                        # 上传

# 颜色
if [ -t 1 ]; then
  R=$'\033[0m'; B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; E=$'\033[31m'; C=$'\033[36m'
else
  R=""; B=""; G=""; Y=""; E=""; C=""
fi

# ---------- 基础 ----------
say()  { printf '%s\n' "$*"; }
ok()   { printf '%s\n' "${G}✔ $*${R}"; }
warn() { printf '%s\n' "${Y}⚠ $*${R}"; }
err()  { printf '%s\n' "${E}✘ $*${R}"; }
title(){ printf '\n%s\n' "${C}${B}=== $* ===${R}"; }

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    err "该操作需要 root 权限，请用 sudo 运行：sudo tclsnsm"
    return 1
  fi
}

need_curl() {
  command -v curl >/dev/null 2>&1 && return 0
  err "未找到 curl，请先安装："
  if command -v apt-get >/dev/null 2>&1; then
    say "   sudo apt-get update && sudo apt-get install -y curl"
  elif command -v yum >/dev/null 2>&1; then
    say "   sudo yum install -y curl"
  fi
  return 1
}

init_dirs() {
  mkdir -p "$CONF_DIR" "$LOG_DIR" "$WORK" 2>/dev/null
  if [ ! -f "$CONF" ]; then
    cat > "$CONF" <<'EOF'
# tclsnsm 配置文件
# MODE: cn=境内服务器, overseas=境外服务器
MODE=cn
# 自动测速间隔(分钟)
INTERVAL=60
# 是否包含上传测试(1=包含, 0=不包含)
ENABLE_UPLOAD=0
EOF
  fi
  [ -f "$HIST" ] || printf '%s\n' "#时间\t模式\t腾讯镜像(Mbps)\t国内镜像(Mbps)\t境外(Mbps)\t上传(Mbps)\t判定" > "$HIST"
}

load_conf() {
  init_dirs
  # shellcheck disable=SC1090
  . "$CONF" 2>/dev/null
  MODE="${MODE:-cn}"
  INTERVAL="${INTERVAL:-60}"
  ENABLE_UPLOAD="${ENABLE_UPLOAD:-0}"
}

save_conf() {
  cat > "$CONF" <<EOF
# tclsnsm 配置文件
MODE=$MODE
INTERVAL=$INTERVAL
ENABLE_UPLOAD=$ENABLE_UPLOAD
EOF
}

# ---------- 测速核心 ----------
# 返回 Mbps(保留两位), 失败返回空
dl_speed() {  # $1=url  $2=标签  $3=最大秒数
  local url=$1 label=$2 tmo=${3:-20} out bps mbps
  out=$(curl -o /dev/null -s --connect-timeout 8 --max-time "$tmo" \
        -w '%{speed_download} %{size_download} %{http_code}' "$url" 2>/dev/null) || true
  bps=$(echo "$out" | awk '{print $1}')
  local size http
  size=$(echo "$out" | awk '{print $2}'); http=$(echo "$out" | awk '{print $3}')
  if [ -z "$bps" ] || [ -z "$size" ] || [ "$size" -lt 100000 ] 2>/dev/null; then
    printf ''; return 1
  fi
  mbps=$(awk -v b="$bps" 'BEGIN{printf "%.2f", b*8/1000000}')
  printf '%s' "$mbps"
  return 0
}

up_speed() {  # 上传 10MB 随机数据, 返回 Mbps
  local f="$WORK/up.bin" mbps bps
  [ -f "$f" ] || dd if=/dev/urandom of="$f" bs=1M count=10 status=none 2>/dev/null
  [ -f "$f" ] || return 1
  bps=$(curl -o /dev/null -s --connect-timeout 8 --max-time 40 -X POST \
        --data-binary "@$f" -H 'Content-Type: application/octet-stream' \
        -w '%{speed_upload}' "$T_UP" 2>/dev/null) || true
  awk -v b="$bps" 'BEGIN{ if (b+0 <= 0) exit 1; printf "%.2f", b*8/1000000 }'
}

verdict() {  # $1=腾讯  $2=国内镜像  $3=境外
  local tx=${1:-0} cn=${2:-0} os=${3:-0} pub=0
  # 取公网两个目标里较大的一个作为"公网能力"
  pub=$(awk -v a="$cn" -v b="$os" 'BEGIN{print (a>b?a:b)}')
  if [ "$(awk -v a="$tx" 'BEGIN{print (a>=100)}')" = "1" ]; then
    if [ "$(awk -v p="$pub" 'BEGIN{print (p<2)}')" = "1" ]; then
      printf '公网被限速(疑似腾讯云超额限速)'
    elif [ "$(awk -v p="$pub" 'BEGIN{print (p<20)}')" = "1" ]; then
      printf '公网轻度受限'
    else
      printf '正常'
    fi
  else
    if [ "$(awk -v p="$pub" 'BEGIN{print (p<2)}')" = "1" ]; then
      printf '整体低速(非内网优势/或链路异常)'
    else
      printf '正常(未观察到内网优势)'
    fi
  fi
}

# 执行一次完整测速并写历史
run_once() {  # $1=quiet(1/0)  $2=是否含上传(1/0)
  load_conf
  local quiet=${1:-0} withup=${2:-$ENABLE_UPLOAD}
  local tx cn os up verdict_str now

  [ "$quiet" = "0" ] && title "开始测速（模式: $([ "$MODE" = cn ] && echo 境内 || echo 境外)）"

  [ "$quiet" = "0" ] && say "1/4 腾讯镜像(内网基线) ... "
  tx=$(dl_speed "$T_TX" "腾讯镜像" 25)
  [ "$quiet" = "0" ] && { [ -n "$tx" ] && ok "腾讯镜像: ${tx} Mbps" || warn "腾讯镜像: 失败"; }

  [ "$quiet" = "0" ] && say "2/4 国内公共镜像 ... "
  cn=$(dl_speed "$T_CN" "国内镜像" 25)
  [ "$quiet" = "0" ] && { [ -n "$cn" ] && ok "国内镜像: ${cn} Mbps" || warn "国内镜像: 失败"; }

  [ "$quiet" = "0" ] && say "3/4 境外(Cloudflare) ... "
  os=$(dl_speed "$T_OS" "境外" 20)
  [ "$quiet" = "0" ] && { [ -n "$os" ] && ok "境外: ${os} Mbps" || warn "境外: 失败"; }

  up="-"
  if [ "$withup" = "1" ]; then
    [ "$quiet" = "0" ] && say "4/4 上传测试(10MB) ... "
    up=$(up_speed); [ -z "$up" ] && up="-"
    if [ "$quiet" = "0" ]; then
      [ "$up" = "-" ] && warn "上传: 不可用(不记录)" || ok "上传: ${up} Mbps"
    fi
  fi

  [ -z "$tx" ] && tx="-"; [ -z "$cn" ] && cn="-"; [ -z "$os" ] && os="-"
  verdict_str=$(verdict "${tx/-/0}" "${cn/-/0}" "${os/-/0}")
  now=$(date '+%Y-%m-%d %H:%M:%S')

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$MODE" "$tx" "$cn" "$os" "$up" "$verdict_str" >> "$HIST"

  if [ "$quiet" = "0" ]; then
    printf '\n%s\n' "${B}结论: ${verdict_str}${R}"
    case "$verdict_str" in
      *限速*) warn "腾讯镜像很快但公网很慢 → 典型“无限流量超额限速”，请到控制台确认流量包/带宽状态" ;;
    esac
    ok "已记录到 $HIST"
  fi
}

# ---------- 历史 ----------
hist_count() { grep -vc '^#' "$HIST" 2>/dev/null | head -1 || true; }

show_history() {
  local n=${1:-20}
  load_conf
  title "最近 $n 条测速记录"
  if [ ! -s "$HIST" ] || [ "$(grep -vc '^#' "$HIST" 2>/dev/null)" = "0" ]; then
    warn "暂无记录，先执行一次测速（菜单 1 或 2）"
    return
  fi
  printf '%s\n' "${B}时间                 模式      腾讯    国内    境外    上传    判定${R}"
  grep -v '^#' "$HIST" | tail -n "$n" | awk -F'\t' '{
    printf "%-20s %-8s %-7s %-7s %-7s %-7s %s\n", $1, $2, $3, $4, $5, $6, $7
  }'
  say ""
  grep -v '^#' "$HIST" | tail -n "$n" | awk -F'\t' '
    $3!="-"{t++;ts+=$3; if(tm==""||$3<tm)tm=$3}
    $4!="-"{c++;cs+=$4}
    $5!="-"{o++;os+=$5}
    END{
      printf "均值: 腾讯 %s | 国内 %s | 境外 %s Mbps\n",
        (t?sprintf("%.2f",ts/t):"-"), (c?sprintf("%.2f",cs/c):"-"), (o?sprintf("%.2f",os/o):"-")
    }'
}

clear_history() {  load_conf
  printf '%s' "确认清空全部历史记录? (y/N) "; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  printf '%s\n' "#时间\t模式\t腾讯镜像(Mbps)\t国内镜像(Mbps)\t境外(Mbps)\t上传(Mbps)\t判定" > "$HIST"
  ok "历史记录已清空"
}

# ---------- 定时任务 ----------
cron_line() { printf '*/%s * * * * %s test >/dev/null 2>&1' "$INTERVAL" "$BIN"; }

install_cron() {
  need_root || return 1
  command -v crontab >/dev/null 2>&1 || { err "未安装 cron，请先: apt-get install -y cron"; return 1; }
  [ -x "$BIN" ] || { err "请先把脚本安装到 $BIN（运行: sudo ./tclsnsm.sh --install）"; return 1; }
  local tmp; tmp=$(mktemp)
  crontab -l 2>/dev/null | grep -v 'tclsnsm' > "$tmp"
  cron_line >> "$tmp"
  crontab "$tmp" && rm -f "$tmp"
  ok "已开启自动测速：每 ${INTERVAL} 分钟一次"
}

remove_cron() {
  need_root || return 1
  command -v crontab >/dev/null 2>&1 || return 0
  local tmp; tmp=$(mktemp)
  crontab -l 2>/dev/null | grep -v 'tclsnsm' > "$tmp"
  crontab "$tmp" 2>/dev/null; rm -f "$tmp"
  ok "已关闭自动测速"
}

cron_enabled() {
  crontab -l 2>/dev/null | grep -q 'tclsnsm'
}

# ---------- 诊断 ----------
diag() {
  load_conf
  title "限速诊断"
  say "原理：腾讯云“无限流量”套餐超额后，只限制【公网带宽】，而【腾讯内网/自有链路】不受影响。"
  say "      因此若“腾讯镜像极快 + 公网极慢”，基本可判定为官方限速。"
  say ""
  local tx cn os up v
  say "正在测试腾讯镜像(基线) ..."; tx=$(dl_speed "$T_TX" "tx" 25)
  say "正在测试国内公共镜像 ...";   cn=$(dl_speed "$T_CN" "cn" 25)
  say "正在测试境外 Cloudflare ..."; os=$(dl_speed "$T_OS" "os" 20)
  up=$(up_speed); [ -z "$up" ] && up="-"
  say ""
  printf '%s\n' "${B}测速结果${R}"
  printf '  %-14s %s Mbps\n' "腾讯镜像:" "${tx:--}"
  printf '  %-14s %s Mbps\n' "国内镜像:" "${cn:--}"
  printf '  %-14s %s Mbps\n' "境外:"     "${os:--}"
  printf '  %-14s %s Mbps\n' "上传:"     "$up"
  v=$(verdict "${tx:-0}" "${cn:-0}" "${os:-0}")
  say ""
  case "$v" in
    *限速*) err "判定: $v"; say "  → 请到腾讯云控制台查看该实例的“流量包/带宽”页，确认是否超额/被限速。";;
    *轻度*) warn "判定: $v";;
    *)      ok   "判定: $v";;
  esac
  say ""
  say "参考阈值：腾讯镜像 ≥100Mbps 视为内网正常；公网 <2Mbps 视为被限速。"
  local now; now=$(date '+%Y-%m-%d %H:%M:%S')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$MODE" "${tx:--}" "${cn:--}" "${os:--}" "$up" "$v" >> "$HIST"
}

# ---------- 菜单 ----------
set_interval() {
  load_conf
  printf '请输入自动测速间隔(分钟, 5-1440, 默认 60): '
  read -r n
  [ -z "$n" ] && n=60
  case "$n" in
    ''|*[!0-9]*) err "请输入数字"; return;;
  esac
  if [ "$n" -lt 5 ] || [ "$n" -gt 1440 ]; then err "范围 5-1440"; return; fi
  INTERVAL=$n; save_conf
  ok "间隔已设为 $INTERVAL 分钟"
  if cron_enabled; then install_cron >/dev/null && ok "定时任务已同步更新"; fi
}

set_mode() {
  load_conf
  say "请选择本机所在位置："
  say "  1) 境内（中国大陆）"
  say "  2) 境外（香港/新加坡/东京等）"
  printf '请输入 [1-2]: '; read -r m
  case "$m" in
    1) MODE=cn;;
    2) MODE=overseas;;
    *) err "无效选择"; return;;
  esac
  save_conf
  ok "已设置为: $([ "$MODE" = cn ] && echo 境内 || echo 境外)"
}

toggle_upload() {
  load_conf
  if [ "$ENABLE_UPLOAD" = "1" ]; then ENABLE_UPLOAD=0; else ENABLE_UPLOAD=1; fi
  save_conf
  ok "上传测试: $([ "$ENABLE_UPLOAD" = "1" ] && echo 已开启 || echo 已关闭)"
}

status() {
  load_conf
  title "当前状态"
  printf '  %-16s %s\n' "服务器位置:" "$([ "$MODE" = cn ] && echo 境内 || echo 境外)"
  printf '  %-16s %s 分钟\n' "测速间隔:" "$INTERVAL"
  printf '  %-16s %s\n' "上传测试:" "$([ "$ENABLE_UPLOAD" = "1" ] && echo 开启 || echo 关闭)"
  printf '  %-16s %s\n' "自动测速:" "$(cron_enabled && echo 已开启 || echo 未开启)"
  printf '  %-16s %s\n' "配置:" "$CONF"
  printf '  %-16s %s\n' "历史:" "$HIST ($(hist_count) 条)"
  printf '  %-16s %s\n' "版本:" "v$VERSION"
}

do_install() {
  need_root || return 1
  local src; src=$(readlink -f "$0")
  install -m755 "$src" "$BIN"
  init_dirs
  ok "已安装到 $BIN"
  say "现在可以直接运行: sudo tclsnsm"
}

do_uninstall() {
  need_root || return 1
  printf '%s' "确认卸载(删除脚本/配置/历史)? (y/N) "; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  remove_cron >/dev/null 2>&1
  rm -f "$BIN"; rm -rf "$CONF_DIR" "$LOG_DIR" "$WORK"
  ok "已卸载"
}

menu() {
  while true; do
    load_conf
    printf '\n%s\n' "${C}${B}┌──────────────────────────────────────────────┐${R}"
    printf '%s\n'   "${C}${B}│  腾讯云轻量服务器 网速监控 / 限速检测 v$VERSION  │${R}"
    printf '%s\n'   "${C}${B}└──────────────────────────────────────────────┘${R}"
    printf '  %s\n' "服务器: $([ "$MODE" = cn ] && echo 境内 || echo 境外)   自动测速: $(cron_enabled && echo "每 ${INTERVAL} 分钟" || echo 关闭)"
    say ""
    say "  1) 立即测速（下载）"
    say "  2) 立即测速（下载 + 上传）"
    say "  3) 限速诊断（推荐，判断是否被官方限速）"
    say "  4) 查看历史记录"
    say "  5) 设置自动测速间隔（当前 ${INTERVAL} 分钟）"
    say "  6) 开启 / 关闭 自动测速"
    say "  7) 设置服务器位置（境内 / 境外）"
    say "  8) 开启 / 关闭 上传测试"
    say "  9) 清空历史记录"
    say "  s) 查看当前状态"
    say "  u) 卸载"
    say "  0) 退出"
    printf '\n请输入选项: '
    read -r c
    case "$c" in
      1) run_once 0 0;;
      2) run_once 0 1;;
      3) diag;;
      4) printf '查看最近几条? (默认 20): '; read -r n; show_history "${n:-20}";;
      5) set_interval;;
      6) if cron_enabled; then remove_cron; else install_cron; fi;;
      7) set_mode;;
      8) toggle_upload;;
      9) clear_history;;
      s|S) status;;
      u|U) do_uninstall;;
      0|q|Q) say "再见"; exit 0;;
      *) err "无效选项";;
    esac
  done
}

usage() {
  cat <<EOF
tclsnsm v$VERSION — 腾讯云轻量服务器网速监控 / 限速检测

用法:
  tclsnsm                 进入交互菜单
  tclsnsm test            静默测速一次（供 cron 调用）
  tclsnsm diag            限速诊断（对比内网与公网）
  tclsnsm history [N]     查看最近 N 条记录（默认 20）
  tclsnsm status          查看配置与定时任务
  tclsnsm install         安装到 $BIN
  tclsnsm uninstall       卸载
  tclsnsm --help          显示本帮助

说明:
  · 判定依据：腾讯镜像(内网基线) ≥100Mbps 而公网 <2Mbps → 判定被限速
  · 自动测速使用 cron，间隔可设 5~1440 分钟，默认 60
  · 上传测试不可用时不会记录该列（显示 "-"）

配置文件: $CONF
历史记录: $HIST
EOF
}

main() {
  case "${1:-}" in
    ""|menu)   menu ;;
    test)      run_once "${2:-1}" "$ENABLE_UPLOAD" ;;
    diag)      diag ;;
    history)   load_conf; show_history "${2:-20}" ;;
    status)    status ;;
    install|--install) do_install ;;
    uninstall) do_uninstall ;;
    -h|--help|help) usage ;;
    -v|--version) echo "tclsnsm v$VERSION" ;;
    *) err "未知参数: $1"; usage; exit 1 ;;
  esac
}

main "$@"
