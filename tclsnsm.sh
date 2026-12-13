#!/bin/bash
# =============================================================================
# tclsnsm — Tencent Cloud Lighthouse Server Network Speed Monitoring
#            腾讯云轻量应用服务器 网速监控 / 限速检测工具
#
# 功能:
#   1. 一键测速: 腾讯镜像(内网基线) / 国内公共镜像 / Cloudflare 境外 / 推特-Fastly / 上传
#   2. 自动判定是否被腾讯云官方限速(公网限速 ≠ 内网限速)
#   3. 判定到推特(Fastly)的实际下行能力, 预判"刷推/看视频会不会卡"
#   4. 按分钟间隔自动测速(cron), 默认 60 分钟
#   5. 历史记录留存与查看
#   6. 全菜单交互, 新手友好
#
# 用法:
#   tclsnsm              进入菜单
#   tclsnsm test         静默测速一次(供 cron 调用)
#   tclsnsm diag         限速诊断
#   tclsnsm history [N]  查看最近 N 条记录(默认 20)
#   tclsnsm status       查看当前配置与定时任务
#   tclsnsm --help       帮助
#
# 依赖: bash 4+, curl, awk, date, cron
# 兼容: Debian 12 / Ubuntu 22.04+ / CentOS 7+
# 版本: 1.1.1
# =============================================================================

VERSION="1.1.1"
CONF_DIR="/etc/tclsnsm"
CONF="$CONF_DIR/config"
LOG_DIR="/var/log/tclsnsm"
HIST="$LOG_DIR/history.tsv"
BIN="/usr/local/bin/tclsnsm"
WORK="/var/tmp/tclsnsm"

# ---- 测速目标(可用环境变量覆盖) ----
T_TX="${T_TX:-https://mirrors.cloud.tencent.com/ubuntu/ls-lR.gz}"          # 腾讯镜像(内网基线)
T_CN="${T_CN:-https://mirrors.tuna.tsinghua.edu.cn/debian/ls-lR.gz}"       # 国内公共镜像
T_OS="${T_OS:-https://speed.cloudflare.com/__down?bytes=50000000}"         # 境外 CF
T_FASTLY="${T_FASTLY:-https://cdn.jsdelivr.net/npm/monaco-editor@0.45.0/min/vs/editor/editor.main.js}"  # 推特同网(Fastly)
T_FASTLY2="${T_FASTLY2:-https://cdn.jsdelivr.net/gh/mrdoob/three.js@r160/build/three.module.js}"        # Fastly 备用
T_UP="${T_UP:-https://speed.cloudflare.com/__up}"                          # 上传

UA="Mozilla/5.0 (X11; Linux x86_64) tclsnsm/$VERSION"
# 单个目标最少收字节数, 低于此值视为失败(避免 0/1 字节假数据)
MIN_BYTES=80000

if [ -t 1 ]; then
  R=$'\033[0m'; B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; E=$'\033[31m'; C=$'\033[36m'
else
  R=""; B=""; G=""; Y=""; E=""; C=""
fi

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
  if [ ! -f "$HIST" ]; then
    hist_header > "$HIST"
  else
    migrate_hist
  fi
}

hist_header() {
  printf '%s\n' "#时间	模式	腾讯镜像(Mbps)	国内镜像(Mbps)	境外(Mbps)	推特(Fastly)	上传(Mbps)	判定"
}

# 兼容 1.0.x 的 7 列历史
migrate_hist() {
  local hdr
  hdr=$(head -1 "$HIST" 2>/dev/null)
  case "$hdr" in
    *推特*) return 0 ;;
  esac
  awk -F'\t' -v OFS='\t' '
    /^#/ {print "#时间","模式","腾讯镜像(Mbps)","国内镜像(Mbps)","境外(Mbps)","推特(Fastly)","上传(Mbps)","判定"; next}
    NF>=7 {print $1,$2,$3,$4,$5,"-",$6,$7}
    NF<7  {next}
  ' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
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

# ---------------- 测速核心 ----------------
# dl_speed <url> [最大秒数] -> 输出 Mbps；失败输出空并返回 1
# 判定成功条件: HTTP 200/206 且 收到字节 >= MIN_BYTES
dl_speed() {
  local url=$1 tmo=${2:-20} out bps size http mbps
  out=$(curl -A "$UA" -o /dev/null -s --connect-timeout 8 --max-time "$tmo" \
        -w '%{speed_download} %{size_download} %{http_code}' "$url" 2>/dev/null) || true
  [ -z "$out" ] && return 1
  bps=$(printf '%s' "$out" | awk '{print $1}')
  size=$(printf '%s' "$out" | awk '{print $2}')
  http=$(printf '%s' "$out" | awk '{print $3}')
  case "${http:-000}" in 200|206) : ;; *) return 1 ;; esac
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$size" -lt "$MIN_BYTES" ] && return 1
  case "$bps" in ''|*[!0-9.]*) return 1 ;; esac
  mbps=$(awk -v b="$bps" 'BEGIN{printf "%.2f", b*8/1000000}')
  printf '%s' "$mbps"
}

# 带一次重试
dl_retry() {
  local url=$1 tmo=${2:-20} v
  v=$(dl_speed "$url" "$tmo") && { printf '%s' "$v"; return 0; }
  sleep 1
  v=$(dl_speed "$url" "$tmo") && { printf '%s' "$v"; return 0; }
  return 1
}

# 推特(Fastly): 主目标失败自动换备用目标
fastly_speed() {
  local v
  v=$(dl_retry "$T_FASTLY" 25) && { printf '%s' "$v"; return 0; }
  v=$(dl_retry "$T_FASTLY2" 25) && { printf '%s' "$v"; return 0; }
  return 1
}

up_speed() {
  local f="$WORK/up.bin" bps
  if [ ! -f "$f" ]; then
    dd if=/dev/urandom of="$f" bs=1M count=10 status=none 2>/dev/null || return 1
  fi
  [ -f "$f" ] || return 1
  bps=$(curl -A "$UA" -o /dev/null -s --connect-timeout 8 --max-time 40 -X POST \
        --data-binary "@$f" -H 'Content-Type: application/octet-stream' \
        -w '%{speed_upload}' "$T_UP" 2>/dev/null) || true
  case "$bps" in ''|*[!0-9.]*) return 1 ;; esac
  awk -v b="$bps" 'BEGIN{ if (b+0 <= 0) exit 1; printf "%.2f", b*8/1000000 }'
}

num() { case "$1" in ''|-|*[!0-9.]*) echo 0 ;; *) echo "$1" ;; esac; }

# verdict <腾讯> <国内> <境外> <推特>
verdict() {
  local tx cn os fs pub
  tx=$(num "$1"); cn=$(num "$2"); os=$(num "$3"); fs=$(num "$4")
  pub=$(awk -v a="$cn" -v b="$os" 'BEGIN{print (a>b?a:b)}')

  if [ "$(awk -v a="$tx" 'BEGIN{print (a>=100)}')" = "1" ] \
     && [ "$(awk -v p="$pub" 'BEGIN{print (p<2)}')" = "1" ]; then
    printf '公网被限速(疑似腾讯云超额限速)'; return
  fi
  if [ "$fs" != "0" ] && [ "$(awk -v f="$fs" 'BEGIN{print (f<5)}')" = "1" ]; then
    printf '到推特CDN很慢(刷推/视频会卡)'; return
  fi
  if [ "$(awk -v p="$pub" 'BEGIN{print (p<2)}')" = "1" ]; then
    printf '整体低速(链路异常)'; return
  fi
  if [ "$(awk -v p="$pub" 'BEGIN{print (p<20)}')" = "1" ]; then
    printf '轻度受限'; return
  fi
  printf '正常'
}

# ---------------- 一次完整测速 ----------------
run_once() {
  load_conf
  local quiet=${1:-0} withup=${2:-$ENABLE_UPLOAD}
  local tx cn os fs up v now

  if [ "$quiet" = "0" ]; then
    title "开始测速（模式: $([ "$MODE" = cn ] && echo 境内 || echo 境外)）"
  fi

  [ "$quiet" = "0" ] && say "1/5 腾讯镜像（内网基线）..."
  tx=$(dl_retry "$T_TX" 25); [ "$quiet" = "0" ] && { [ -n "$tx" ] && ok "腾讯镜像: ${tx} Mbps" || warn "腾讯镜像: 失败"; }

  [ "$quiet" = "0" ] && say "2/5 国内公共镜像..."
  cn=$(dl_retry "$T_CN" 25); [ "$quiet" = "0" ] && { [ -n "$cn" ] && ok "国内镜像: ${cn} Mbps" || warn "国内镜像: 失败"; }

  [ "$quiet" = "0" ] && say "3/5 境外（Cloudflare）..."
  os=$(dl_retry "$T_OS" 20); [ "$quiet" = "0" ] && { [ -n "$os" ] && ok "境外: ${os} Mbps" || warn "境外: 失败"; }

  [ "$quiet" = "0" ] && say "4/5 推特（Fastly CDN）..."
  fs=$(fastly_speed)
  if [ "$quiet" = "0" ]; then
    if [ -n "$fs" ]; then
      ok "推特CDN: ${fs} Mbps"
      awk -v f="$fs" 'BEGIN{if (f<5) exit 1}' || warn "推特CDN 偏慢，刷推/看视频可能卡顿"
    else
      warn "推特CDN: 失败（可能被墙/目标不可达）"
    fi
  fi

  up="-"
  if [ "$withup" = "1" ]; then
    [ "$quiet" = "0" ] && say "5/5 上传测试（10MB）..."
    up=$(up_speed) || up="-"
    if [ "$quiet" = "0" ]; then
      [ "$up" = "-" ] && warn "上传: 不可用（记为 -，不参与统计）" || ok "上传: ${up} Mbps"
    fi
  fi

  [ -z "$tx" ] && tx="-"
  [ -z "$cn" ] && cn="-"
  [ -z "$os" ] && os="-"
  [ -z "$fs" ] && fs="-"
  v=$(verdict "$tx" "$cn" "$os" "$fs")
  now=$(date '+%Y-%m-%d %H:%M:%S')

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$MODE" "$tx" "$cn" "$os" "$fs" "$up" "$v" >> "$HIST"

  if [ "$quiet" = "0" ]; then
    printf '\n%s\n' "${B}结论: ${v}${R}"
    case "$v" in
      *限速*) warn "腾讯镜像很快但公网很慢 → 典型“无限流量超额限速”，请到控制台确认流量包/带宽状态" ;;
      *推特*) warn "链路整体正常，但到推特 CDN 很慢 → 视频会缓冲，检查落地机到 Fastly 的线路" ;;
    esac
    ok "已记录到 $HIST"
  fi
}

# ---------------- 历史 ----------------
hist_count() { grep -vc '^#' "$HIST" 2>/dev/null | head -1 || true; }

show_history() {
  local n=${1:-20}
  load_conf
  title "最近 $n 条测速记录"
  if [ "$(hist_count)" = "0" ]; then
    warn "暂无记录，先执行一次测速（菜单 1 或 2）"
    return
  fi
  printf '%s\n' "${B}时间                 模式      腾讯    国内    境外    推特    上传    判定${R}"
  grep -v '^#' "$HIST" | tail -n "$n" | awk -F'\t' '{
    for(i=1;i<=8;i++) if($i=="") $i="-";
    printf "%-20s %-8s %-7s %-7s %-7s %-7s %-7s %s\n", $1,$2,$3,$4,$5,$6,$7,$8
  }'
  say ""
  grep -v '^#' "$HIST" | tail -n "$n" | awk -F'\t' '
    function isnum(x){return x ~ /^[0-9.]+$/}
    {if(isnum($3)){t++;ts+=$3} if(isnum($4)){c++;cs+=$4}
     if(isnum($5)){o++;os+=$5} if(isnum($6)){f++;fs+=$6}}
    END{printf "均值: 腾讯 %s | 国内 %s | 境外 %s | 推特 %s Mbps\n",
      (t?sprintf("%.2f",ts/t):"-"), (c?sprintf("%.2f",cs/c):"-"),
      (o?sprintf("%.2f",os/o):"-"), (f?sprintf("%.2f",fs/f):"-")}'
}

clear_history() {
  load_conf
  printf '%s' "确认清空全部历史记录? (y/N) "; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  hist_header > "$HIST"
  ok "历史记录已清空"
}

# ---------------- 定时任务 ----------------
# 注意: cron 的分钟字段范围是 0-59，直接写 "*/60" 会被 crontab 拒绝(bad minute)，
#       表现为"开启了却一直是关闭"。这里改为【每分钟唤醒 + 脚本自己判断是否到期】，
#       任何 5~1440 分钟的间隔都能可靠工作。
LAST_DIR="/var/lib/tclsnsm"
LASTFILE="$LAST_DIR/lastrun"

cron_line() { printf '* * * * * %s tick >/dev/null 2>&1' "$BIN"; }

install_cron() {
  need_root || return 1
  if ! command -v crontab >/dev/null 2>&1; then
    err "未安装 cron，请先安装：apt-get install -y cron"
    return 1
  fi
  if [ ! -x "$BIN" ]; then
    err "请先安装到 $BIN（运行: sudo ./tclsnsm.sh install）"
    return 1
  fi
  local tmp out
  tmp=$(mktemp) || { err "创建临时文件失败"; return 1; }
  crontab -l 2>/dev/null | grep -v 'tclsnsm' > "$tmp"
  cron_line >> "$tmp"
  # crontab 要求文件以换行结尾，否则报 "missing newline before EOF"
  printf '\n' >> "$tmp"
  if ! out=$(crontab "$tmp" 2>&1); then
    err "写入 crontab 失败：${out:-未知错误}"
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"

  if cron_enabled; then
    mkdir -p "$LAST_DIR" 2>/dev/null
    date +%s > "$LASTFILE" 2>/dev/null
    ok "已开启自动测速：每 ${INTERVAL} 分钟一次"
  else
    err "crontab 写入后校验失败，请执行 crontab -l 检查"
    return 1
  fi
}

remove_cron() {
  need_root || return 1
  command -v crontab >/dev/null 2>&1 || { warn "本机无 crontab，无需关闭"; return 0; }
  local tmp; tmp=$(mktemp) || return 1
  crontab -l 2>/dev/null | grep -v 'tclsnsm' > "$tmp"
  printf '\n' >> "$tmp"
  crontab "$tmp" 2>/dev/null
  rm -f "$tmp"
  ok "已关闭自动测速"
}

cron_enabled() { crontab -l 2>/dev/null | grep -q 'tclsnsm'; }

# 由 cron 每分钟唤醒，到期(INTERVAL 分钟)才真正测速
tick() {
  load_conf
  local now last due
  mkdir -p "$LAST_DIR" 2>/dev/null
  now=$(date +%s)
  last=$(cat "$LASTFILE" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  due=$((INTERVAL * 60))
  [ "$due" -lt 60 ] && due=60
  [ $((now - last)) -lt "$due" ] && return 0
  echo "$now" > "$LASTFILE" 2>/dev/null
  need_curl || return 1
  run_once 1 "$ENABLE_UPLOAD"
}

# ---------------- 诊断 ----------------
diag() {
  need_curl || return 1
  load_conf
  title "限速诊断"
  say "原理：腾讯云“无限流量”套餐超额后只限制【公网带宽】，【腾讯内网】不受影响。"
  say "      内网快 + 公网慢 = 官方限速；公网正常但推特慢 = 落地到 Fastly 的线路问题。"
  say ""
  local tx cn os fs up v
  say "1/4 腾讯镜像（基线）..."; tx=$(dl_retry "$T_TX" 25)
  say "2/4 国内公共镜像...";     cn=$(dl_retry "$T_CN" 25)
  say "3/4 境外 Cloudflare...";  os=$(dl_retry "$T_OS" 20)
  say "4/4 推特 Fastly...";      fs=$(fastly_speed)
  up=$(up_speed); [ -z "$up" ] && up="-"
  say ""
  printf '%s\n' "${B}测速结果${R}"
  printf '  %-14s %s Mbps\n' "腾讯镜像:" "${tx:--}"
  printf '  %-14s %s Mbps\n' "国内镜像:" "${cn:--}"
  printf '  %-14s %s Mbps\n' "境外:"     "${os:--}"
  printf '  %-14s %s Mbps\n' "推特CDN:" "${fs:--}"
  printf '  %-14s %s Mbps\n' "上传:"     "$up"
  v=$(verdict "${tx:--}" "${cn:--}" "${os:--}" "${fs:--}")
  say ""
  case "$v" in
    *限速*) err "判定: $v"; say "  → 请到腾讯云控制台查看该实例的“流量包/带宽”，确认是否超额/被限速。";;
    *推特*) warn "判定: $v"; say "  → 链路本身正常，但到 Fastly 的线路差，视频会缓冲。";;
    *低速*) warn "判定: $v";;
    *)      ok   "判定: $v";;
  esac
  say ""
  say "参考阈值：内网 ≥100Mbps 为正常；公网 <2Mbps 视为被限速；推特 <5Mbps 视为视频会卡。"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$MODE" \
    "${tx:--}" "${cn:--}" "${os:--}" "${fs:--}" "$up" "$v" >> "$HIST"
}

# ---------------- 菜单动作 ----------------
set_interval() {
  load_conf
  printf '请输入自动测速间隔(分钟, 5-1440, 默认 60): '
  read -r n
  [ -z "$n" ] && n=60
  case "$n" in *[!0-9]*) err "请输入数字"; return;; esac
  if [ "$n" -lt 5 ] || [ "$n" -gt 1440 ]; then err "范围 5-1440"; return; fi
  INTERVAL=$n; save_conf
  ok "间隔已设为 ${INTERVAL} 分钟"
  if cron_enabled; then
    install_cron >/dev/null 2>&1 && ok "定时任务已同步更新"
  fi
}

set_mode() {
  load_conf
  say "请选择本机所在位置："
  say "  1) 境内（中国大陆）"
  say "  2) 境外（香港/新加坡/东京等）"
  printf '请输入 [1-2]: '; read -r m
  case "$m" in
    1) MODE=cn ;;
    2) MODE=overseas ;;
    *) err "无效选择"; return ;;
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

# 上次自动测速距今多久
last_run_desc() {
  local last now diff
  last=$(cat "$LASTFILE" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) echo "无记录"; return ;; esac
  now=$(date +%s); diff=$((now - last))
  [ "$diff" -lt 0 ] && diff=0
  if [ "$diff" -lt 60 ]; then
    echo "${diff} 秒前"
  elif [ "$diff" -lt 3600 ]; then
    echo "$((diff / 60)) 分钟前"
  else
    echo "$((diff / 3600)) 小时 $(((diff % 3600) / 60)) 分钟前"
  fi
}

status() {
  load_conf
  title "当前状态"
  printf '  %-16s %s\n' "服务器位置:" "$([ "$MODE" = cn ] && echo 境内 || echo 境外)"
  printf '  %-16s %s 分钟\n' "测速间隔:" "$INTERVAL"
  printf '  %-16s %s\n' "上传测试:" "$([ "$ENABLE_UPLOAD" = "1" ] && echo 开启 || echo 关闭)"
  printf '  %-16s %s\n' "自动测速:" "$(cron_enabled && echo "已开启（每 ${INTERVAL} 分钟）" || echo 未开启)"
  printf '  %-16s %s\n' "上次自动测速:" "$(last_run_desc)"
  printf '  %-16s %s\n' "配置:" "$CONF"
  printf '  %-16s %s\n' "历史:" "$HIST ($(hist_count) 条)"
  printf '  %-16s %s\n' "版本:" "v$VERSION"
}

do_install() {
  need_root || return 1
  local src; src=$(readlink -f "$0" 2>/dev/null || echo "$0")
  if [ ! -f "$src" ]; then err "找不到源文件: $src"; return 1; fi
  install -m755 "$src" "$BIN" || { err "安装失败"; return 1; }
  init_dirs
  ok "已安装到 $BIN"
  say "现在可以直接运行: sudo tclsnsm"
}

do_uninstall() {
  need_root || return 1
  printf '%s' "确认卸载(删除脚本/配置/历史)? (y/N) "; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  remove_cron >/dev/null 2>&1
  rm -f "$BIN"; rm -rf "$CONF_DIR" "$LOG_DIR" "$WORK" "$LAST_DIR"
  ok "已卸载"
}

menu() {
  need_curl || { say ""; return 1; }
  while true; do
    load_conf
    printf '\n%s\n' "${C}${B}┌──────────────────────────────────────────────┐${R}"
    printf '%s\n'   "${C}${B}│  腾讯云轻量服务器 网速监控 / 限速检测 v$VERSION │${R}"
    printf '%s\n'   "${C}${B}└──────────────────────────────────────────────┘${R}"
    printf '  %s\n' "服务器: $([ "$MODE" = cn ] && echo 境内 || echo 境外)   自动测速: $(cron_enabled && echo "每 ${INTERVAL} 分钟" || echo 关闭)"
    say ""
    say "  1) 立即测速（下载，含推特 CDN）"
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
    read -r c || { say ""; exit 0; }
    case "$c" in
      1) run_once 0 0 ;;
      2) run_once 0 1 ;;
      3) diag ;;
      4) printf '查看最近几条? (默认 20): '; read -r n; show_history "${n:-20}" ;;
      5) set_interval ;;
      6) if cron_enabled; then remove_cron; else install_cron; fi ;;
      7) set_mode ;;
      8) toggle_upload ;;
      9) clear_history ;;
      s|S) status ;;
      u|U) do_uninstall ;;
      0|q|Q) say "再见"; exit 0 ;;
      *) err "无效选项" ;;
    esac
  done
}

usage() {
  cat <<EOF
tclsnsm v$VERSION — 腾讯云轻量服务器网速监控 / 限速检测

用法:
  tclsnsm                 进入交互菜单
  tclsnsm test            静默测速一次（供 cron 调用）
  tclsnsm diag            限速诊断（对比内网 / 公网 / 推特 CDN）
  tclsnsm history [N]     查看最近 N 条记录（默认 20）
  tclsnsm status          查看配置与定时任务
  tclsnsm install         安装到 $BIN
  tclsnsm uninstall       卸载
  tclsnsm --help          显示本帮助

测速目标:
  腾讯镜像   $T_TX
  国内镜像   $T_CN
  境外 CF    $T_OS
  推特 CDN   $T_FASTLY
  备用 CDN   $T_FASTLY2
  上传       $T_UP

判定规则:
  内网 ≥100Mbps 且 公网 <2Mbps        → 公网被限速
  推特 CDN <5Mbps                     → 刷推/视频会卡
  公网 <2Mbps                         → 整体低速
  公网 <20Mbps                        → 轻度受限
  其它                                → 正常

配置文件: $CONF
历史记录: $HIST
EOF
}

main() {
  case "${1:-}" in
    ""|menu)          menu ;;
    test)             need_curl || exit 1; run_once "${2:-1}" "$ENABLE_UPLOAD" ;;
    tick)             tick ;;
    enable)           load_conf; install_cron ;;
    disable)          load_conf; remove_cron ;;
    diag)             diag ;;
    history)          load_conf; show_history "${2:-20}" ;;
    status)           status ;;
    install|--install) do_install ;;
    uninstall)        do_uninstall ;;
    -h|--help|help)   usage ;;
    -v|--version)     echo "tclsnsm v$VERSION" ;;
    *)                err "未知参数: $1"; usage; exit 1 ;;
  esac
}

main "$@"
