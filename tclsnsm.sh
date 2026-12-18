#!/bin/bash
# =============================================================================
# tclsnsm — Tencent Cloud Lighthouse Server Network Speed Monitoring
#            腾讯云轻量应用服务器 网速监控 / 限速检测工具
#
# 功能:
#   1. 一键测速: 腾讯镜像(内网基线) / 国内公共镜像 / Cloudflare / YouTube(Google) / 推特-Fastly / 上传
#   2. 自动判定是否被腾讯云官方限速(公网限速 ≠ 内网限速)
#   3. 判定到推特(Fastly)的实际下行能力, 并记录样本大小, 预判"刷推/看视频会不会卡"
#   4. 按分钟间隔自动测速(cron), 默认 60 分钟, 任意 5~1440 分钟可靠
#   5. 历史记录留存与查看
#   6. 全菜单交互, 新手友好
#
# 模式说明:
#   境内 = 服务器在中国大陆(国内镜像可作正常参照)
#   境外 = 服务器在港澳台/海外(国内镜像需跨境, 不作为限速参照)
#
# 用法:
#   tclsnsm              进入菜单
#   tclsnsm test         静默测速一次(供 cron 调用)
#   tclsnsm tick         到期判断后测速(供 cron 每分钟唤醒)
#   tclsnsm diag         限速诊断
#   tclsnsm history [N]  查看最近 N 条记录(默认 60)
#   tclsnsm status       查看当前配置与定时任务
#   tclsnsm enable|disable   开启/关闭自动测速
#   tclsnsm --help       帮助
#
# 依赖: bash 4+, curl, awk, date, cron
# 兼容: Debian 12 / Ubuntu 22.04+ / CentOS 7+
# 版本: 2.4.6
# =============================================================================

VERSION="2.4.6"
CONF_DIR="/etc/tclsnsm"
CONF="$CONF_DIR/config"
LOG_DIR="/var/log/tclsnsm"
HIST="$LOG_DIR/history.tsv"
NODES="$CONF_DIR/nodes.conf"     # 自定义节点(中转机/落地机) 列表
LAST_DIR="/var/lib/tclsnsm"
LASTFILE="$LAST_DIR/lastrun"
LOCKFILE="$LAST_DIR/run.lock"
BIN="/usr/local/bin/tclsnsm"
TCL_BIN="/usr/local/bin/tcl"     # 快捷命令: tcl -> tclsnsm
WORK="/var/tmp/tclsnsm"

# ---- 测速目标(可用环境变量覆盖) ----
T_TX="${T_TX:-https://mirrors.cloud.tencent.com/ubuntu/ls-lR.gz}"
T_CN="${T_CN:-https://mirrors.tuna.tsinghua.edu.cn/debian/ls-lR.gz}"
# 国内公共镜像备用源：单一源会自身拥塞（实测同一时刻清华 61Mbps / 中科大 87Mbps / 华为 89Mbps），
# 只用一个源会把“镜像源慢”误判成“公网慢”。这里多源取优，与 cake 项目探针的做法一致。
T_CN2="${T_CN2:-https://mirrors.ustc.edu.cn/debian/ls-lR.gz}"
T_CN3="${T_CN3:-https://mirrors.huaweicloud.com/debian/ls-lR.gz}"
T_OS="${T_OS:-https://speed.cloudflare.com/__down?bytes=50000000}"
T_YT="${T_YT:-https://dl.google.com/dl/android/studio/ide-zips/2023.3.1.18/android-studio-2023.3.1.18-linux.tar.gz}"
T_YT2="${T_YT2:-https://dl.google.com/go/go1.21.5.linux-amd64.tar.gz}"
T_FASTLY="${T_FASTLY:-https://fastly.jsdelivr.net/npm/monaco-editor@0.45.0/min/vs/editor/editor.main.js}"
T_FASTLY2="${T_FASTLY2:-https://fastly.jsdelivr.net/gh/mrdoob/three.js@r160/build/three.module.js}"
# 分段模拟用的 4 个 YouTube(Google CDN) 目标与 4 个推特(Fastly) 目标
T_GT1="${T_GT1:-https://dl.google.com/dl/android/studio/ide-zips/2023.3.1.18/android-studio-2023.3.1.18-linux.tar.gz}"
T_GT2="${T_GT2:-https://dl.google.com/go/go1.21.5.linux-amd64.tar.gz}"
T_GT3="${T_GT3:-https://dl.google.com/dl/android/studio/ide-zips/2023.3.1.18/android-studio-2023.3.1.18-linux.tar.gz|100000000-160000000}"
T_GT4="${T_GT4:-https://dl.google.com/go/go1.21.5.linux-amd64.tar.gz|30000000-66000000}"
# 并发测速用的 4 个互不相同的目标（同 URL 并发会被 Fastly 合并回源，导致假性极低）
T_FL1="${T_FL1:-https://fastly.jsdelivr.net/npm/monaco-editor@0.45.0/min/vs/editor/editor.main.js}"
T_FL2="${T_FL2:-https://fastly.jsdelivr.net/npm/echarts@5.4.3/dist/echarts.js}"
T_FL3="${T_FL3:-https://fastly.jsdelivr.net/gh/mrdoob/three.js@r160/build/three.module.js}"
T_FL4="${T_FL4:-https://fastly.jsdelivr.net/npm/pdfjs-dist@3.11.174/build/pdf.worker.min.js}"
T_UP="${T_UP:-https://speed.cloudflare.com/__up}"

# 升级源(可用环境变量覆盖)
PROJECT_URL="${PROJECT_URL:-https://github.com/hankepeng/tclsnsm}"
UPGRADE_URL="${UPGRADE_URL:-https://raw.githubusercontent.com/hankepeng/tclsnsm/main/tclsnsm.sh}"
UPGRADE_MIRRORS="${UPGRADE_MIRRORS:- https://ghfast.top/ https://gh-proxy.com/ https://ghproxy.net/}"
# 节点测速环境（在对端机器上执行的一键部署脚本）
NODE_AGENT_URL="${NODE_AGENT_URL:-https://raw.githubusercontent.com/hankepeng/tclsnsm/main/node-agent.sh}"
NODE_IPERF_PORT="${NODE_IPERF_PORT:-5201}"

UA="Mozilla/5.0 (X11; Linux x86_64) tclsnsm/$VERSION"
MIN_BYTES=80000          # 单目标最少字节, 低于视为失败
FASTLY_MIN_SECS=8        # 推特测速最少累计时长(秒)。原为 3 秒太短：实测 Fastly 边缘
                         # connect 0.26s + TTFB 1.4s，3 秒窗口里慢启动还没走完，会严重低估
FASTLY_TMO=25            # 单轮 curl 上限(秒)。跑满即视为被超时截断，历史"耗时"列会带 * 标记

# 时间统一按北京时区记录：部分服务器系统时区是 UTC(如香港/海外机)，
# 不指定的话历史时间会比北京时间慢 8 小时，容易误判"什么时候测的"。
REC_TZ="${REC_TZ:-Asia/Shanghai}"
export TZ="${TZ:-$REC_TZ}"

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
  mkdir -p "$CONF_DIR" "$LOG_DIR" "$WORK" "$LAST_DIR" 2>/dev/null
  if [ ! -f "$CONF" ]; then
    cat > "$CONF" <<'EOF'
# tclsnsm 配置文件
# MODE: 境内 or 境外
MODE=境内
# 自动测速间隔(分钟)
INTERVAL=60
# 上传测试：v2.1 起固定开启，此项仅保留兼容
ENABLE_UPLOAD=1
# 是否创建快捷命令 tcl(1=开启, 0=关闭)
ENABLE_SHORTCUT=1
EOF
  fi
  if [ ! -f "$HIST" ]; then
    hist_header > "$HIST"
  else
    migrate_hist
  fi
}

hist_header() {
  printf '%s\n' "#时间	位置	腾讯镜像(Mbps)	国内镜像(Mbps)	节点去向(Mbps)	节点回向(Mbps)	Cloudflare(Mbps)	YouTube(Mbps)	推特(Fastly)	上传(Mbps)	推特样本(MB)	推特耗时(s)	判定"
}

HIST_HDR_FIELDS='"#时间","位置","腾讯镜像(Mbps)","国内镜像(Mbps)","节点去向(Mbps)","节点回向(Mbps)","Cloudflare(Mbps)","YouTube(Mbps)","推特(Fastly)","上传(Mbps)","推特样本(MB)","推特耗时(s)","判定"'

# 迁移前留一份备份，出错还能捞回来
backup_hist() { [ -s "$HIST" ] && cp -f "$HIST" "$HIST.bak" 2>/dev/null; return 0; }

# 历史格式迁移: 7 / 8 / 10 / 11 / 12 列 -> 13 列(2.4.0+, 节点拆成去向/回向)
#
# 教训（2.4.0 事故）：迁移必须“只做认得的宽度”。
# 之前按表头列数 case，未匹配的宽度落到 7 列分支，把已经是 13 列的数据反复洗成 "-"，
# 且表头被写成带引号的单字段，导致数据不可恢复。现在改为：
#   1) 先看“数据行宽度”，不看表头；
#   2) 数据已是 13 列 → 只补表头，绝不重写数据；
#   3) 未知宽度 → 原样保留，只在缺失表头时补表头；
#   4) 任何改写前先备份到 history.tsv.bak。
migrate_hist() {
  local dcol hdr
  dcol=$(awk -F'\t' '!/^#/ && NF>0 {n=NF} END{print n+0}' "$HIST" 2>/dev/null)
  hdr=$(head -1 "$HIST" 2>/dev/null)

  # 空文件 → 初始化
  if [ ! -s "$HIST" ]; then hist_header > "$HIST"; return 0; fi

  case "${dcol:-0}" in
    13)
      # 已是最新数据格式：只在表头缺失/不对时补一次表头（不重写数据）
      case "$hdr" in
        *节点去向*) ;;
        *)
          backup_hist
          { hist_header; awk -F'\t' '!/^#/' "$HIST"; } > "$HIST.new" && mv "$HIST.new" "$HIST"
          ;;
      esac
      normalize_modes; return 0
      ;;
    12)
      # 2.2.x~2.3.x：旧“节点”值放“节点去向”，回向记 -
      backup_hist
      awk -F'\t' -v OFS='\t' '
        /^#/ {next}
        NF>=12 {print $1,mode($2),$3,$4,$5,"-",$6,$7,$8,$9,$10,$11,$12}
        function mode(v){return (v=="cn"||v=="CN")?"境内":((v=="overseas"||v=="oversea"||v=="Overseas")?"境外":v)}
      ' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
      hist_header > "$HIST.hdr" && cat "$HIST" >> "$HIST.hdr" && mv "$HIST.hdr" "$HIST"
      ;;
    11)
      # 2.0.x~2.1.x：无节点列
      backup_hist
      awk -F'\t' -v OFS='\t' '
        /^#/ {next}
        NF>=11 {print $1,mode($2),$3,$4,"-","-",$5,$6,$7,$8,$9,$10,$11}
        function mode(v){return (v=="cn"||v=="CN")?"境内":((v=="overseas"||v=="oversea"||v=="Overseas")?"境外":v)}
      ' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
      hist_header > "$HIST.hdr" && cat "$HIST" >> "$HIST.hdr" && mv "$HIST.hdr" "$HIST"
      ;;
    10)
      # 1.2.x: 无 YouTube
      backup_hist
      awk -F'\t' -v OFS='\t' '
        /^#/ {next}
        NF>=10 {print $1,mode($2),$3,$4,"-","-",$5,"-",$6,$7,$8,$9,$10}
        function mode(v){return (v=="cn"||v=="CN")?"境内":((v=="overseas"||v=="oversea"||v=="Overseas")?"境外":v)}
      ' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
      hist_header > "$HIST.hdr" && cat "$HIST" >> "$HIST.hdr" && mv "$HIST.hdr" "$HIST"
      ;;
    8)
      # 1.1.x
      backup_hist
      awk -F'\t' -v OFS='\t' '
        /^#/ {next}
        NF>=8 {print $1,mode($2),$3,$4,"-","-",$5,"-",$6,$7,"-","-",$8}
        function mode(v){return (v=="cn"||v=="CN")?"境内":((v=="overseas"||v=="oversea"||v=="Overseas")?"境外":v)}
      ' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
      hist_header > "$HIST.hdr" && cat "$HIST" >> "$HIST.hdr" && mv "$HIST.hdr" "$HIST"
      ;;
    7)
      # 1.0.x (7 列: 时间/位置/腾讯/国内/推特/上传/判定)
      backup_hist
      awk -F'\t' -v OFS='\t' '
        /^#/ {next}
        NF>=7 {print $1,mode($2),$3,$4,"-","-","-","-",$5,$6,"-","-",$7}
        function mode(v){return (v=="cn"||v=="CN")?"境内":((v=="overseas"||v=="oversea"||v=="Overseas")?"境外":v)}
      ' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
      hist_header > "$HIST.hdr" && cat "$HIST" >> "$HIST.hdr" && mv "$HIST.hdr" "$HIST"
      ;;
    *)
      # 认不出的宽度：宁可不动数据，也不要瞎迁移（只在表头缺失时补表头）
      case "$hdr" in
        \#*节点去向*) : ;;
        *)
          backup_hist
          { hist_header; awk -F'\t' '!/^#/' "$HIST"; } > "$HIST.new" && mv "$HIST.new" "$HIST"
          ;;
      esac
      ;;
  esac
  normalize_modes
}

# 把历史中的 cn / overseas 统一改成中文
normalize_modes() {
  awk -F'\t' 'NF>=2 && ($2=="cn" || $2=="CN" || $2=="overseas" || $2=="oversea" || $2=="Overseas") {found=1; exit} END{exit !found}' "$HIST" 2>/dev/null || return 0
  awk -F'\t' -v OFS='\t' '{
    if (NF>=2) {
      if ($2=="cn" || $2=="CN") $2="境内";
      else if ($2=="overseas" || $2=="oversea" || $2=="Overseas") $2="境外";
    }
    print
  }' "$HIST" > "$HIST.new" 2>/dev/null && mv "$HIST.new" "$HIST"
}

load_conf() {
  init_dirs
  # shellcheck disable=SC1090
  . "$CONF" 2>/dev/null
  case "${MODE:-}" in
    cn|CN|"" ) MODE="境内" ;;
    overseas|Overseas|oversea ) MODE="境外" ;;
    境内|境外 ) : ;;
    * ) MODE="境内" ;;
  esac
  INTERVAL="${INTERVAL:-60}"
  ENABLE_UPLOAD=1          # v2.1 起上传固定开启，不再提供开关（保留键仅为兼容旧配置）
  ENABLE_SHORTCUT="${ENABLE_SHORTCUT:-1}"   # 老配置无此项时默认开启
  # ROLE：本机在“用户→中转→落地→境外”里的位置
  #   landing = 境外落地/出口机（香港节点180）
  #   relay   = 境内前置中转机（广州中转247）
  #   留空则由位置推断：境外→landing，境内→relay；可在 config 里覆盖
  case "${ROLE:-}" in landing|relay) : ;; *) ROLE="" ;; esac
  # SELF_NAME：给本机起个名字（如 香港节点180），只用于展示，
  # 与 nodes.conf 里的“对端名称”区分开，避免把两台机器的名字看混
  SELF_NAME="${SELF_NAME:-}"
  ensure_shortcut
}

# 本机角色（landing/relay）
my_role() {
  case "${ROLE:-}" in
    landing|relay) printf '%s' "$ROLE" ;;
    *) if is_overseas; then printf 'landing'; else printf 'relay'; fi ;;
  esac
}

role_name() { [ "$(my_role)" = "landing" ] && printf '落地/出口机' || printf '前置中转机'; }

# 维护快捷命令 tcl -> tclsnsm 的符号链接（幂等，非 root 或无主程序时静默跳过）
ensure_shortcut() {
  [ "$(id -u)" -eq 0 ] 2>/dev/null || return 0
  [ -x "$BIN" ] || return 0
  if [ "${ENABLE_SHORTCUT:-1}" = "1" ]; then
    # 已经指向本程序就不用动
    if [ -L "$TCL_BIN" ] && [ "$(readlink -f "$TCL_BIN" 2>/dev/null)" = "$(readlink -f "$BIN" 2>/dev/null)" ]; then
      return 0
    fi
    # 已存在同名真实文件（非软链）则不覆盖，避免破坏别人的命令
    if [ -e "$TCL_BIN" ] && [ ! -L "$TCL_BIN" ]; then
      return 0
    fi
    ln -sfn "$BIN" "$TCL_BIN" 2>/dev/null
  else
    [ -L "$TCL_BIN" ] && rm -f "$TCL_BIN" 2>/dev/null
  fi
  return 0
}

shortcut_state() { [ "${ENABLE_SHORTCUT:-1}" = "1" ] && echo 开启 || echo 关闭; }

toggle_shortcut() {
  load_conf
  if [ "$ENABLE_SHORTCUT" = "1" ]; then ENABLE_SHORTCUT=0; else ENABLE_SHORTCUT=1; fi
  save_conf
  ensure_shortcut
  if [ "$ENABLE_SHORTCUT" = "1" ]; then
    if [ -L "$TCL_BIN" ]; then
      ok "快捷命令已开启：以后直接输入 tcl 即可"
    else
      warn "已开启，但创建 $TCL_BIN 失败（需 root 且已安装到 $BIN）"
    fi
  else
    ok "快捷命令已关闭（$TCL_BIN 已移除）"
  fi
}

save_conf() {
  cat > "$CONF" <<EOF
# tclsnsm 配置文件
MODE=$MODE
INTERVAL=$INTERVAL
ENABLE_UPLOAD=$ENABLE_UPLOAD
ENABLE_SHORTCUT=$ENABLE_SHORTCUT
# ROLE: landing(境外落地/出口机) 或 relay(境内前置中转机)，留空=按位置推断
ROLE=$ROLE
# SELF_NAME: 本机名称（如 香港节点180），仅用于展示
SELF_NAME=$SELF_NAME
EOF
}

is_overseas() { [ "$MODE" = "境外" ]; }

# ---------------- 测速核心 ----------------
# dl_speed <url> [秒] -> 输出 Mbps（单字段），失败返回 1
# 成功条件: HTTP 200/206 且 收到字节 >= MIN_BYTES
dl_speed() {
  local url=$1 tmo=${2:-20} out bps size http mbps
  out=$(curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 8 --max-time "$tmo" \
        -w '%{speed_download} %{size_download} %{http_code}' "$url" 2>/dev/null) || true
  [ -z "$out" ] && return 1
  bps=$(printf '%s' "$out" | awk '{print $1}')
  size=$(printf '%s' "$out" | awk '{print $2}')
  http=$(printf '%s' "$out" | awk '{print $3}')
  case "${http:-000}" in 200|206) : ;; *) return 1 ;; esac
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$size" -lt "$MIN_BYTES" ] && return 1
  case "$bps" in ''|*[!0-9.]*) return 1 ;; esac
  awk -v b="$bps" 'BEGIN{printf "%.2f", b*8/1000000}'
}

# dl_speed3 <url> [秒] -> 输出 "Mbps 字节 秒"，失败返回 1（供推特多轮累计用）
dl_speed3() {
  local url=$1 tmo=${2:-25} out bps size http tsec mbps
  out=$(curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 8 --max-time "$tmo" \
        -w '%{speed_download} %{size_download} %{http_code} %{time_total}' "$url" 2>/dev/null) || true
  [ -z "$out" ] && return 1
  bps=$(printf '%s' "$out" | awk '{print $1}')
  size=$(printf '%s' "$out" | awk '{print $2}')
  http=$(printf '%s' "$out" | awk '{print $3}')
  tsec=$(printf '%s' "$out" | awk '{print $4}')
  case "${http:-000}" in 200|206) : ;; *) return 1 ;; esac
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$size" -lt "$MIN_BYTES" ] && return 1
  case "$bps" in ''|*[!0-9.]*) return 1 ;; esac
  case "$tsec" in ''|*[!0-9.]*) tsec=0 ;; esac
  mbps=$(awk -v b="$bps" 'BEGIN{printf "%.2f", b*8/1000000}')
  printf '%s %s %s' "$mbps" "$size" "$tsec"
}

dl_retry() {
  local url=$1 tmo=${2:-20} v
  v=$(dl_speed "$url" "$tmo") && { printf '%s' "$v"; return 0; }
  sleep 1
  v=$(dl_speed "$url" "$tmo") && { printf '%s' "$v"; return 0; }
  return 1
}

# 多源取优：依次下载多个镜像，取最快的一次。
# 目的：单一镜像源会自己拥塞（同一时刻清华 61Mbps、中科大 87Mbps、华为 89Mbps），
# 只测一个源会把“源慢”当成“本机公网慢”。与 cake 项目的探针策略保持一致。
dl_best() {  # url...
  local u v best=""
  for u in "$@"; do
    [ -z "$u" ] && continue
    v=$(dl_speed "$u" 20) || continue
    if [ -z "$best" ]; then
      best=$v
    else
      best=$(awk -v a="$best" -v b="$v" 'BEGIN{printf "%.2f", (b+0>a+0)?b:a}')
    fi
  done
  [ -n "$best" ] && { printf '%s' "$best"; return 0; }
  return 1
}

# 推特(Fastly): 多轮累计, 直到累计时长 >= FASTLY_MIN_SECS, 消除 TCP 慢启动误差
# 输出 "Mbps 样本MB 耗时s"，失败返回 1
_fastly_once() {
  local rounds=0 maxrounds=8 url out mb size tsec
  local tot_b=0 tot_t=0 hit_to=0 suffix=""
  while [ "$rounds" -lt "$maxrounds" ]; do
    rounds=$((rounds + 1))
    url=$T_FASTLY
    out=$(dl_speed3 "$url" "$FASTLY_TMO")
    if [ -z "$out" ]; then
      out=$(dl_speed3 "$T_FASTLY2" "$FASTLY_TMO")
    fi
    [ -z "$out" ] && break
    mb=$(printf '%s' "$out" | awk '{print $1}')
    size=$(printf '%s' "$out" | awk '{print $2}')
    tsec=$(printf '%s' "$out" | awk '{print $3}')
    # 单轮跑满 --max-time 说明被超时截断，样本不完整。历史“耗时”列加 * 标记，
    # 否则会和“真实下载耗时”混在一起，看起来像每次都恰好用了 25 秒。
    awk -v t="$tsec" -v m="$FASTLY_TMO" 'BEGIN{exit !(t+0 >= m-0.5)}' && hit_to=1
    tot_b=$((tot_b + size))
    tot_t=$(awk -v a="$tot_t" -v b="$tsec" 'BEGIN{printf "%.3f", a+b}')
    awk -v t="$tot_t" -v need="$FASTLY_MIN_SECS" 'BEGIN{exit !(t+0 >= need+0)}' && break
  done
  [ "$tot_b" -lt "$MIN_BYTES" ] && return 1
  [ "$hit_to" = "1" ] && suffix="*"
  awk -v b="$tot_b" -v t="$tot_t" -v s="$suffix" 'BEGIN{
    if (t+0 <= 0) exit 1;
    printf "%.2f %.2f %.2f%s", b*8/1000000/t, b/1048576, t, s
  }'
}

# 单流偶发会被压到个位数（实测同一台机器同一 URL 可从 4Mbps 跳到 440Mbps），
# 读数 <10Mbps 时自动重测一次取较高值，避免把瞬时抖动记成“链路很慢”。
fastly_speed() {
  local a b va vb
  a=$(_fastly_once) || return 1
  va=$(printf '%s' "$a" | awk '{print $1}')
  if awk -v v="$va" 'BEGIN{exit !(v+0 < 10)}'; then
    if b=$(_fastly_once); then
      vb=$(printf '%s' "$b" | awk '{print $1}')
      [ "$(awk -v x="$va" -v y="$vb" 'BEGIN{print (y+0 > x+0) ? 1 : 0}')" = "1" ] && a=$b
    fi
  fi
  printf '%s' "$a"
}

# 推特(Fastly) 4 路并发：播放器是分段+多连接下载，单连接数值只是下限
# 注意：4 条连接必须用 4 个不同 URL。若同时请求同一个 URL，Fastly 会做
# request collapsing（回源只回一次，其余连接等它），测出的合计会假性极低。
# 输出 "合计Mbps 成功连接数"，失败返回 1
fastly_parallel() {
  local i tmp line
  local -a urls=("$T_FL1" "$T_FL2" "$T_FL3" "$T_FL4")
  tmp=$(mktemp -d 2>/dev/null) || return 1
  for i in 1 2 3 4; do
    ( curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 8 --max-time 20 \
        -w '%{speed_download} %{size_download}\n' "${urls[$((i-1))]}" > "$tmp/$i" 2>/dev/null ) &
  done
  wait
  line=$(cat "$tmp"/* 2>/dev/null | awk '
    { if ($2+0 >= 80000) { s += $1; c++ } }
    END { if (!c) exit 1; printf "%.2f %d", s*8/1000000, c }')
  rm -rf "$tmp"
  [ -z "$line" ] && return 1
  printf '%s' "$line"
}

# ---------------- 体验型测速（v2.0）----------------
# 播放器的真实行为是：多连接 + 分段拉流 + 边下边播。
# 因此“单次峰值”没有意义，要看：可持续速率(sustained)、最低窗口(worst)、起播时间(TTFB)。
# 低点决定会不会卡，均值决定能看多清晰。

# seg_probe <url1> <url2> <url3> <url4>
# 模拟 4 连接并发分段拉流，连续 5 个 2 秒窗口（第 1 个仅用于预热，不计入统计）
# URL 可写成 "地址|起始-结束" 形式，此时按 Range 拉取，保证每个窗口都有足够数据
# 输出: "sustained worst bytes total_secs"（sustained=中位数, worst=最低窗口）
seg_probe() {
  local i w out u rg
  local -a urls=("$1" "$2" "$3" "$4") win=()
  local tot_b=0 tmp
  tmp=$(mktemp -d 2>/dev/null) || return 1
  for w in 1 2 3 4 5; do
    for i in 1 2 3 4; do
      u="${urls[$((i-1))]}"; rg=""
      case "$u" in *"|"*) rg="${u#*|}"; u="${u%%|*}" ;; esac
      if [ -n "$rg" ]; then
        ( curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 4 --max-time 2 \
            -r "$rg" -w '%{speed_download} %{size_download}\n' "$u" > "$tmp/w${w}_$i" 2>/dev/null ) &
      else
        ( curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 4 --max-time 2 \
            -w '%{speed_download} %{size_download}\n' "$u" > "$tmp/w${w}_$i" 2>/dev/null ) &
      fi
    done
    wait
    out=$(cat "$tmp"/w${w}_* 2>/dev/null | awk '
      { if ($2+0 >= 100000) { s += $1; b += $2 } }
      END { if (s+0 <= 0) exit 1; printf "%.2f %d", s*8/1000000, b }')
    [ -z "$out" ] && continue
    # 第 1 窗口是冷启动（TLS 握手 + 慢启动），跳过以免把预热误差当成"卡顿"
    if [ "$w" -gt 1 ]; then
      win+=("${out%% *}")
      tot_b=$((tot_b + ${out##* }))
    fi
  done
  rm -rf "$tmp"
  [ "${#win[@]}" -eq 0 ] && return 1
  printf '%s\n' "${win[@]}" | sort -n | awk -v b="$tot_b" -v n="${#win[@]}" '
    { a[NR] = $1 }
    END {
      m = (NR % 2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1]) / 2
      # 最低窗口取“次低值”：单个窗口偶发抖动（连接受限/边缘切换）不代表持续卡顿，
      # 但连续两个窗口都低就说明确实会卡。
      w = (NR >= 3) ? a[2] : a[1]
      printf "%.2f %.2f %d %.0f", m, w, b, n*2
    }'
}

# seg_probe_best <url1> <url2> <url3> <url4>
# 链路会在分钟级剧烈波动（实测同一台机器推特可从 2.7 跳到 39.9 Mbps），
# 单次采样容易把瞬时低谷写成“视频会卡”。可持续速率 <8Mbps 时自动复测一次取较高值。
# 输出: "sustained worst bytes secs retried"(retried=1 表示做过复测)
seg_probe_best() {
  local a b va vb
  a=$(seg_probe "$1" "$2" "$3" "$4") || return 1
  va=$(printf '%s' "$a" | awk '{print $1}')
  if awk -v v="$va" 'BEGIN{exit !(v+0 < 8)}'; then
    if b=$(seg_probe "$1" "$2" "$3" "$4"); then
      vb=$(printf '%s' "$b" | awk '{print $1}')
      if awk -v x="$va" -v y="$vb" 'BEGIN{exit !(y+0 > x+0)}'; then
        printf '%s 1' "$b"
        return 0
      fi
    fi
    printf '%s 1' "$a"
    return 0
  fi
  printf '%s 0' "$a"
}

# ttfb_probe <url>  输出 "TTFB秒 首MB秒"（首MB = TTFB + 1MB/实测速率）
# 注意：curl 被 --max-time 截断时仍会输出 -w 数据（退出码非 0），不能当失败处理
ttfb_probe() {
  local r u rg
  u="$1"; rg=""
  case "$u" in *"|"*) rg="${u#*|}"; u="${u%%|*}" ;; esac
  if [ -n "$rg" ]; then
    r=$(curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 6 --max-time 8 \
        -r "$rg" -w '%{time_starttransfer} %{speed_download}' "$u" 2>/dev/null)
  else
    r=$(curl -A "$UA" -o /dev/null -s -L --max-redirs 3 --connect-timeout 6 --max-time 8 \
        -w '%{time_starttransfer} %{speed_download}' "$u" 2>/dev/null)
  fi
  printf '%s\n' "$r" | awk 'NF>=2 {
    if ($2+0 <= 0) exit 1
    printf "%.2f %.2f", $1, $1 + 1048576/$2
  }'
}

# quality <sustained> <worst>  按视频码率换算可看清晰度（YouTube/Twitter 经验值）
quality() {
  awk -v s="$1" -v w="$2" 'BEGIN{
    if (s+0 <= 0)      { print "无数据"; exit }
    if (w+0 >= 20)     { print "4K 流畅"; exit }
    if (w+0 >= 7)      { print "1080p 流畅"; exit }
    if (s+0 >= 20)     { print "4K 但会缓冲"; exit }
    if (s+0 >= 7)      { print "1080p 但会缓冲"; exit }
    if (s+0 >= 3.5)    { print "最高 720p"; exit }
    if (s+0 >= 1.8)    { print "最高 480p"; exit }
    print "会频繁转圈";
  }'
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

# verdict <腾讯> <国内> <境外> <推特> [节点去向] [节点回向]
# 境内模式: 公网参照 = max(国内, 境外)
# 境外模式: 公网参照 = 境外(回国镜像跨境慢属正常, 不参与判定)
verdict() {
  local tx cn os fs nf nr pub mid_light nmin
  tx=$(num "$1"); cn=$(num "$2"); os=$(num "$3"); fs=$(num "$4")
  nf=$(num "${5:--}"); nr=$(num "${6:--}")
  if is_overseas; then
    pub=$os; mid_light=10
  else
    pub=$(awk -v a="$cn" -v b="$os" 'BEGIN{print (a>b?a:b)}'); mid_light=20
  fi

  # 参照目标掉速但推特 CDN 很快 → 说明链路正常，只是该参照目标异常，不能判“被限速”
  # （实测 Cloudflare 目标会在分钟级掉到 1Mbps，而同一次推特可持续 700+Mbps）
  if awk -v p="$pub" -v f="$fs" 'BEGIN{exit !(p<2 && f>=50)}'; then
    printf '参照目标异常(其余正常)'; return
  fi
  if awk -v t="$tx" -v p="$pub" 'BEGIN{exit !(t>=100 && p<2)}'; then
    printf '公网被限速(疑似腾讯云超额限速)'; return
  fi
  if [ "$fs" != "0" ] && awk -v f="$fs" 'BEGIN{exit !(f<5)}'; then
    # v2.4.5：推特慢的同时公网参照也低，说明不是推特单点问题，公网整体也在掉，
    # 不能只报“推特慢”把其它异常吞掉（这是旧版历史记录区分度极低的原因）
    if awk -v p="$pub" 'BEGIN{exit !(p+0<40)}'; then
      printf '到推特CDN很慢且公网偏慢(公网%s)', "$pub"
    else
      printf '到推特CDN很慢(刷推/视频会卡)'
    fi
    return
  fi
  # Cloudflare 这个 anycast 目标会分钟级跌到 2~4Mbps（实测），国内镜像正常时单独报出来，
  # 否则会被“推特慢”或“正常”盖住，看不到 Cloudflare 这一段已经坏了
  if [ "$os" != "0" ] && awk -v o="$os" 'BEGIN{exit !(o+0<10)}' \
     && awk -v c="$cn" 'BEGIN{exit !(c+0>=30)}'; then
    printf 'Cloudflare目标异常(其余正常)'; return
  fi
  if awk -v p="$pub" 'BEGIN{exit !(p<2)}'; then
    printf '整体低速(链路异常)'; return
  fi

  # 中转↔落地（节点）：只有配了节点且测得出来才判，避免误报
  if [ "$nf" != "0" ] || [ "$nr" != "0" ]; then
    nmin=$(awk -v a="$nf" -v b="$nr" 'BEGIN{
      if (a<=0) print b; else if (b<=0) print a; else print (a<b?a:b) }')
    # 单向异常：一个方向很快、另一个方向慢 3 倍以上（路由不对称/入向整形）
    if awk -v a="$nf" -v b="$nr" 'BEGIN{
         if (a<=0 || b<=0) exit 1; x=(a>b?a/b:b/a); exit !(x>=3 && (a<b?a:b)<100) }'; then
      if awk -v a="$nf" -v b="$nr" 'BEGIN{exit !(a<b)}'; then
        printf '中转去向异常(去向%s/回向%s)', "$nf", "$nr"
      else
        printf '中转回向异常(去向%s/回向%s)', "$nf", "$nr"
      fi
      return
    fi
    if awk -v m="$nmin" 'BEGIN{exit !(m+0<20)}'; then
      printf '中转链路慢(去%s/回%s)', "$nf", "$nr"; return
    fi
  fi

  if awk -v p="$pub" -v m="$mid_light" 'BEGIN{exit !(p<m)}'; then
    printf '轻度受限'; return
  fi
  printf '正常'
}

# 链路定位：把一次测速拆成“用户→中转→落地→境外”三段，指出最弱的一段。
# 目的：国内用户的实际路径 = 用户 → 广州中转 → 香港节点 → 推特/其他，
#       其中「中转 ↔ 落地」承载全部用户流量，优先关注；其次是落地到境外、
#       中转回国内用户这两段。
link_summary() {
  local cn nf nr nod os fs yt role exp3 bottleneck="" seg1note
  cn=$(num "$1"); nf=$(num "$2"); nr=$(num "$3"); os=$(num "$4"); fs=$(num "$5"); yt=$(num "$6")
  nod=$(awk -v a="$nf" -v b="$nr" 'BEGIN{
    if (a<=0) print b; else if (b<=0) print a; else print (a<b?a:b) }')
  role=$(my_role)

  say ""
  say "${B}链路定位（用户 → 中转 → 落地 → 境外）${R}"
  # ③ 境外：推特/YouTube 看体验，Cloudflare 看容量；三者取最大避免参照目标抖动误判
  exp3=$(awk -v a="$os" -v b="$fs" -v c="$yt" 'BEGIN{m=0; if(a>m)m=a; if(b>m)m=b; if(c>m)m=c; print m}')

  if [ "$role" = "relay" ]; then
    printf '  ① 用户→本机(中转)   国内镜像 %s Mbps  ← 国内入口/用户回程\n' "${cn:-—}"
    seg1note=""
  else
    printf '  ① 用户→中转        国内镜像 %s Mbps（本机跨境回国，仅参考）\n' "${cn:-—}"
    seg1note="skip"
  fi

  # 节点值是小数（1.21），不能用 [ -gt ]，否则会被当成“未配置”
  if awk -v n="$nod" 'BEGIN{exit !(n+0>0)}'; then
    printf '  ② 中转↔落地        去向 %s / 回向 %s Mbps（较小值 %s）← 全部用户必经，最重要\n' \
      "$nf" "$nr" "$nod"
  else
    printf '  ② 中转↔落地        —（未配置节点或对端未开 iperf3）\n'
  fi

  if [ "$role" = "relay" ]; then
    printf '  ③ 落地→境外        Cloudflare %s / YouTube %s / 推特 %s Mbps（本机测的是广州直连出口，仅供参考）\n' \
      "${os:-—}" "${yt:-—}" "${fs:-—}"
  else
    printf '  ③ 落地→境外        Cloudflare %s / YouTube %s / 推特 %s Mbps\n' \
      "${os:-—}" "${yt:-—}" "${fs:-—}"
  fi

  # 归一化打分：值/目标，最小者即瓶颈段（目标：中转链路 100、国内入口 100、境外体验 25）
  bottleneck=$(awk -v s1="$cn" -v s2="$nod" -v s3="$exp3" -v role="$role" -v note="$seg1note" 'BEGIN{
    best = 1e9; who = "";
    if (note != "skip" && s1 > 0) { r = s1 / 100; if (r < best) { best = r; who = "1" } }
    if (s2 > 0) { r = s2 / 100; if (r < best) { best = r; who = "2" } }
    if (role == "landing" && s3 > 0) { r = s3 / 25; if (r < best) { best = r; who = "3" } }
    if (best > 1) who = "";      # 三段都达标就不点名瓶颈
    print who
  }')

  case "$bottleneck" in
    1)
      warn "  → 瓶颈: ① 国内入口（用户→中转）${cn} Mbps"
      say  "     建议: 查中转机带宽包/峰值、国内 ISP 回程；必要时给中转机入向做整形"
      ;;
    2)
      warn "  → 瓶颈: ② 中转↔落地 去向 ${nf} / 回向 ${nr} Mbps（全部用户共同瓶颈）"
      # 单向异常时直接说是哪一边慢，避免只看到“链路差”却不知道从哪查
      if awk -v a="$nf" -v b="$nr" 'BEGIN{if(a<=0||b<=0) exit 1; exit !((a>b?a/b:b/a)>=3)}'; then
        if awk -v a="$nf" -v b="$nr" 'BEGIN{exit !(a<b)}'; then
          say  "     判断: 去向偏慢（本机→对端 / 对端入向），查对端入向整形与云防火墙"
        else
          say  "     判断: 回向偏慢（对端→本机 / 本机入向），查本机入向整形与回程线路"
        fi
      fi
      say  "     建议: 先看两端整形（中转出口 cake、落地到中转的出口限速），"
      say  "           再用菜单 6 → 5 的深入诊断看重传与逐跳，确认是丢包还是限速"
      ;;
    3)
      warn "  → 瓶颈: ③ 落地→境外 ${exp3} Mbps"
      say  "     建议: 换落地线路/出口机房，或对推特/YouTube 方向单独做分流"
      ;;
    *)
      ok "  → 三段均达标（中转↔落地 ≥100、国内入口 ≥100、境外体验 ≥25 Mbps）"
      ;;
  esac
}

# exp_item <名称> <url1> <url2> <url3> <url4>
exp_item() {
  local name=$1 seg ttfb sus worst q
  shift
  local -a u=("$@")
  say ""
  say "${B}$name${R}"
  if ! seg=$(seg_probe_best "${u[0]}" "${u[1]}" "${u[2]}" "${u[3]}"); then
    warn "  分段测速失败（目标不可达或被墙）"
    return 1
  fi
  sus=$(printf '%s' "$seg" | awk '{print $1}')
  worst=$(printf '%s' "$seg" | awk '{print $2}')
  local retry
  retry=$(printf '%s' "$seg" | awk '{print $5}')
  q=$(quality "$sus" "$worst")
  printf '  可持续速率 : %s Mbps%s\n' "$sus" "$([ "$retry" = "1" ] && echo '   [首次偏低，已复测取高值]')"
  printf '  最低窗口   : %s Mbps  ← 决定会不会卡\n' "$worst"
  if ttfb=$(ttfb_probe "${u[0]}"); then
    printf '  起播耗时   : %s 秒（首字节 %s 秒）\n' \
      "$(printf '%s' "$ttfb" | awk '{print $2}')" "$(printf '%s' "$ttfb" | awk '{print $1}')"
  else
    printf '  起播耗时   : 测不出\n'
  fi
  printf '  可看清晰度 : %s\n' "$q"
}

exp_report() {
  need_curl || return 1
  load_conf
  title "体验实测（模拟真实播放：多连接 + 分段 + 起播）"
  say "原理：4 连接并发、每 2 秒一个窗口，共 5 个窗口（第 1 个用于预热不计入）。"
  say "      最低窗口决定会不会卡；可持续速率决定能看多清晰。"
  exp_item "推特 / X（Fastly CDN）" "$T_FL1" "$T_FL2" "$T_FL3" "$T_FL4"
  exp_item "YouTube（Google CDN）" "$T_GT1" "$T_GT2" "$T_GT3" "$T_GT4"
  say ""
  say "码率参考：1080p≈7Mbps  720p≈3.5Mbps  480p≈1.8Mbps（已含余量）"
  say "提示：用户实际速率 ≈ min(落地→CDN, 中转↔落地)，另一段用 linkprobe 观测。"
}

# ---------------- 一次完整测速 ----------------
run_once() {
  load_conf
  local quiet=${1:-0}
  # v2.1：上传固定开启（用户不再需要单独开关），保留旧参数仅为命令兼容
  local withup=1
  local tx cn os yt fs up v now fsline fsmb fss fs_v fsp fs_single fs_agg
  local ytseg yt_worst seg fs_worst yt_retry fs_retry yt_ttfb fs_ttfb nodpair nod_f nod_r

  [ "$quiet" = "0" ] && title "一键测速（位置: $MODE）"

  [ "$quiet" = "0" ] && say "1/7 腾讯镜像（内网基线）..."
  tx=$(dl_retry "$T_TX" 25)
  [ "$quiet" = "0" ] && { [ -n "$tx" ] && ok "腾讯镜像: ${tx} Mbps" || warn "腾讯镜像: 失败"; }

  [ "$quiet" = "0" ] && say "2/7 国内公共镜像（多源取优）..."
  # 主源 + 备用源各测一次取最高值；两个都拉胯再补测第三个源
  cn=$(dl_best "$T_CN" "$T_CN2")
  if [ -z "$cn" ] || awk -v v="$cn" 'BEGIN{exit !(v+0<20)}'; then
    if cn3=$(dl_speed "$T_CN3" 20); then
      cn=$(awk -v a="${cn:-0}" -v b="$cn3" 'BEGIN{printf "%.2f", (b+0>a+0)?b:a}')
    fi
  fi
  [ "$quiet" = "0" ] && {
    if [ -n "$cn" ]; then
      ok "国内镜像: ${cn} Mbps"
      # 境外机访问国内镜像是“跨境回国”，天然很慢，与用户访问推特/油管无关，
      # 因此境外模式下它不参与判定，这里直接标注，避免误读为“链路坏了”
      is_overseas && say "   （境外机跨境回国，仅作参考，不参与判定）"
    else
      warn "国内镜像: 失败"
    fi
  }

  # 3/7 节点：中转↔落地 这一跳承载全部用户流量，是链路定位里最重要的一段
  [ "$quiet" = "0" ] && say "3/7 节点（中转↔落地 链路，分去向/回向）..."
  # 明细走 stderr；静默模式(自动测速)下丢弃，避免 cron 邮件里全是过程行
  if [ "$quiet" = "0" ]; then nodpair=$(nodes_probe_all); else nodpair=$(nodes_probe_all 2>/dev/null); fi
  nod_f=$(printf '%s' "$nodpair" | awk '{print $1}')
  nod_r=$(printf '%s' "$nodpair" | awk '{print $2}')
  [ -z "$nod_f" ] && nod_f="-"
  [ -z "$nod_r" ] && nod_r="-"
  [ "$quiet" = "0" ] && {
    nodes_load
    if [ "${#NODE_NAMES[@]}" -eq 0 ]; then
      say "   未配置节点，已跳过（菜单 6 → 2 可添加，如广州中转机 IP）"
    elif [ "$nod_f" = "-" ] && [ "$nod_r" = "-" ]; then
      warn "   节点吞吐测不出（对端未部署 iperf3，或端口被防火墙拦住）"
    else
      ok "节点: 去向（本机→对端）${nod_f} Mbps | 回向（对端→本机）${nod_r} Mbps"
    fi
  }

  [ "$quiet" = "0" ] && say "4/7 Cloudflare..."
  os=$(dl_retry "$T_OS" 20)
  [ "$quiet" = "0" ] && { [ -n "$os" ] && ok "Cloudflare: ${os} Mbps" || warn "Cloudflare: 失败"; }

  [ "$quiet" = "0" ] && say "5/7 YouTube（Google CDN，分段模拟）..."
  # v2.0：不再取单次峰值，改测“可持续速率 + 最低窗口”，更贴近播放器实际表现
  if ytseg=$(seg_probe_best "$T_GT1" "$T_GT2" "$T_GT3" "$T_GT4"); then
    yt=$(printf '%s' "$ytseg" | awk '{print $1}')
    yt_worst=$(printf '%s' "$ytseg" | awk '{print $2}')
    yt_retry=$(printf '%s' "$ytseg" | awk '{print $5}')
  else
    yt=$(dl_retry "$T_YT" 20)
    [ -z "$yt" ] && yt=$(dl_retry "$T_YT2" 20)
    yt_worst=""; yt_retry=0
  fi
  [ "$quiet" = "0" ] && {
    if [ -n "$yt" ]; then
      ok "YouTube: ${yt} Mbps（可持续）$([ "$yt_retry" = "1" ] && echo '  [已复测]')"
      [ -n "$yt_worst" ] && say "   最低窗口: ${yt_worst} Mbps   可看: $(quality "$yt" "$yt_worst")"
      if yt_ttfb=$(ttfb_probe "$T_GT1"); then
        say "   起播耗时: $(printf '%s' "$yt_ttfb" | awk '{print $2}') 秒（首字节 $(printf '%s' "$yt_ttfb" | awk '{print $1}') 秒）"
      fi
    else
      warn "YouTube: 失败（Google 线路不可达）"
    fi
  }

  [ "$quiet" = "0" ] && say "6/7 推特（Fastly CDN，4 路并发 + 单流参考）..."
  # v2.0：单流仅作“样本/耗时”记录与参考；历史值改用分段模拟的可持续速率，
  # 因为播放器是“多连接 + 边下边播”，峰值再高也可能中途卡。
  fsline=$(fastly_speed)
  if [ -n "$fsline" ]; then
    fs_single=$(printf '%s' "$fsline" | awk '{print $1}')
    fsmb=$(printf '%s' "$fsline" | awk '{print $2}')
    fss=$(printf '%s' "$fsline" | awk '{print $3}')
  else
    fs_single=""; fsmb="-"; fss="-"
  fi
  if seg=$(seg_probe_best "$T_FL1" "$T_FL2" "$T_FL3" "$T_FL4"); then
    fs_v=$(printf '%s' "$seg" | awk '{print $1}')
    fs_worst=$(printf '%s' "$seg" | awk '{print $2}')
    fs_retry=$(printf '%s' "$seg" | awk '{print $5}')
  else
    # 退化方案：分段测速不可用时，回落到“单流 / 4 路并发取高值”
    fsp=$(fastly_parallel)
    fs_agg=$(printf '%s' "$fsp" | awk '{print $1}')
    fs_v=$(awk -v a="$(num "$fs_single")" -v b="$(num "$fs_agg")" 'BEGIN{
      v = (a > b ? a : b); if (v <= 0) exit 1; printf "%.2f", v }') || fs_v=""
    fs_worst=""; fs_retry=0
  fi
  if [ "$quiet" = "0" ]; then
    if [ -n "$fs_v" ]; then
      ok "推特CDN: ${fs_v} Mbps（可持续速率，看视频按此判断）$([ "$fs_retry" = "1" ] && echo '  [已复测]')"
      [ -n "$fs_worst" ] && say "   最低窗口: ${fs_worst} Mbps   可看: $(quality "$fs_v" "$fs_worst")"
      [ -n "$fs_single" ] && say "   单流参考: ${fs_single} Mbps（样本 ${fsmb} MB / ${fss} 秒）"
      if fs_ttfb=$(ttfb_probe "$T_FL1"); then
        say "   起播耗时: $(printf '%s' "$fs_ttfb" | awk '{print $2}') 秒（首字节 $(printf '%s' "$fs_ttfb" | awk '{print $1}') 秒）"
      fi
      if [ -n "$fs_worst" ] && awk -v w="$fs_worst" 'BEGIN{exit !(w<3)}'; then
        warn "最低窗口 <3Mbps → 播放中可能短暂转圈（清晰度会自动降档）"
      fi
    else
      warn "推特CDN: 失败（可能被墙/目标不可达）"
    fi
  fi

  up="-"
  [ "$quiet" = "0" ] && say "7/7 上传测试（10MB）..."
  up=$(up_speed) || up="-"
  if [ "$quiet" = "0" ]; then
    [ "$up" = "-" ] && warn "上传: 不可用（记为 -，不参与统计）" || ok "上传: ${up} Mbps"
  fi

  [ -z "$tx" ] && tx="-"
  [ -z "$cn" ] && cn="-"
  [ -z "$yt" ] && yt="-"
  [ -z "$os" ] && os="-"
  [ -z "$fs_v" ] && fs_v="-"
  [ -z "$nod_f" ] && nod_f="-"
  [ -z "$nod_r" ] && nod_r="-"
  v=$(verdict "$tx" "$cn" "$os" "$fs_v" "$nod_f" "$nod_r")
  now=$(date '+%Y-%m-%d %H:%M:%S')

  # 13 列: 时间 位置 腾讯 国内 节点去向 节点回向 Cloudflare YouTube 推特 上传 样本 耗时 判定
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$now" "$MODE" "$tx" "$cn" "$nod_f" "$nod_r" "$os" "$yt" "$fs_v" "$up" "$fsmb" "$fss" "$v" >> "$HIST"

  if [ "$quiet" = "0" ]; then
    printf '\n%s\n' "${B}结论: ${v}${R}"
    case "$v" in
      *限速*) warn "腾讯镜像很快但公网很慢 → 典型“无限流量超额限速”，请到控制台确认流量包/带宽状态" ;;
      *推特*) warn "链路整体正常，但到推特 CDN 很慢 → 视频会缓冲，检查落地机到 Fastly 的线路" ;;
      *中转去向*) warn "中转→落地方向塌了：本机发不出去（对端入向整形/云防火墙/回程丢包），用户会表现为“能连但很慢”" ;;
      *中转回向*) warn "落地→中转方向塌了：对端发不回来（本机入向整形/回程线路），用户拉取数据会卡" ;;
      *中转链路慢*) warn "中转↔落地 双向都慢：这条链路承载全部用户流量，优先查两端整形与套餐峰值" ;;
    esac
    # 配了节点就再给一段“用户→中转→落地→境外”的定位，直接指出最弱的一段
    nodes_load
    [ "${#NODE_NAMES[@]}" -gt 0 ] && link_summary "$cn" "$nod_f" "$nod_r" "$os" "$fs_v" "$yt"
    ok "已记录到 $HIST"
  fi
}

# ---------------- 自定义节点（中转机 / 落地机 互联质量）----------------
# 目的: 测量本机 ⇄ 任意一台服务器(如广州中转机) 的“延迟分布 + 双向吞吐”，
#       判断这条中转链路稳不稳，并给出优化建议。
# 数据: /etc/tclsnsm/nodes.conf   每行 "名称|IP|延迟探测端口|iperf3端口"
# 说明: 延迟探测只需对端端口可连(如 vless 的 50004、或 SSH 22)，无需部署；
#       吞吐测量需要在对端跑一次 node-agent.sh 开启 iperf3 服务。

my_public_ip() {
  local ip
  ip=$(curl -s --max-time 6 -A "$UA" https://ipv4.icanhazip.com 2>/dev/null | tr -d '\r\n')
  case "$ip" in ''|*[!0-9.]*) ip=$(curl -s --max-time 6 -A "$UA" https://api.ipify.org 2>/dev/null | tr -d '\r\n') ;; esac
  case "$ip" in ''|*[!0-9.]*) ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}') ;; esac
  printf '%s' "${ip:--}"
}

# 严格校验 IPv4（4 段、每段 0~255），避免把 1.2.3 或 1.2.3.4.5 写进节点表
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

nodes_load() {
  NODE_NAMES=(); NODE_IPS=(); NODE_TCP=(); NODE_IPF=()
  [ -f "$NODES" ] || return 0
  local n i t p
  while IFS='|' read -r n i t p; do
    case "$n" in ''|'#'*) continue ;; esac
    [ -z "$i" ] && continue
    NODE_NAMES+=("$n"); NODE_IPS+=("$i")
    NODE_TCP+=("${t:-22}"); NODE_IPF+=("${p:-$NODE_IPERF_PORT}")
  done < "$NODES"
}

# TCP 握手延迟统计（纯 bash /dev/tcp，无第三方依赖）
# 输出: "min avg p95 p99 stdev loss%"（毫秒）
tcp_lat() {
  local ip=$1 port=$2 n=${3:-20} i t0 t1 f
  f=$(mktemp) || return 1
  for i in $(seq 1 "$n"); do
    t0=$(date +%s%N)
    if timeout 2 bash -c "exec 3<>/dev/tcp/${ip}/${port}" 2>/dev/null; then
      t1=$(date +%s%N)
      echo $(( (t1 - t0) / 1000 )) >> "$f"
    else
      echo 0 >> "$f"
    fi
    sleep 0.05
  done
  awk '{ if($1+0>0){ k++; a[k]=$1; s+=$1 } }
    END{
      tot=NR
      if (k+0==0) { print "0 0 0 0 0 100"; exit }
      for(i=1;i<=k;i++) for(j=i+1;j<=k;j++) if(a[j]<a[i]){t=a[i];a[i]=a[j];a[j]=t}
      avg=s/k
      for(i=1;i<=k;i++){ d=a[i]-avg; v+=d*d }
      sd=sqrt(v/k)
      p95=a[int(k*0.95)+(k*0.95>int(k*0.95)?1:0)]
      if (p95+0==0) p95=a[k]
      p99=a[int(k*0.99)+(k*0.99>int(k*0.99)?1:0)]
      if (p99+0==0) p99=a[k]
      printf "%.1f %.1f %.1f %.1f %.1f %.1f", a[1]/1000, avg/1000, p95/1000, p99/1000, sd/1000, (tot-k)*100/tot
    }' "$f"
  rm -f "$f"
}

# 打印“给对端执行”的部署命令
node_deploy_cmd() {
  local name=$1 ip=$2 port=$3 peer
  peer=$(my_public_ip)
  say ""
  if [ "$peer" = "-" ] || ! valid_ipv4 "$peer"; then
    # 探测不到本机公网 IP 时不能静默生成 --peer -（对端会直接报错）
    warn "无法自动识别本机公网 IP，请把下面命令里的 <本机公网IP> 换成本机的公网地址再执行"
    peer="<本机公网IP>"
  fi
  say "${B}在【$name / $ip】上准备测速环境（两种方式，任选其一）：${R}"
  say ""
  say "  A. 对端已装 tclsnsm（推荐：之后它也能反过来测本机、看回程路由）"
  printf '     sudo tclsnsm agent --peer %s --port %s\n' "$peer" "$port"
  say ""
  say "  B. 对端不想装 tclsnsm：直接跑一次性脚本（不安装任何东西）"
  printf '     curl -fsSL %s | bash -s -- --peer %s --port %s\n' "$NODE_AGENT_URL" "$peer" "$port"
  printf '     # 国内下载慢改镜像：curl -fsSL https://ghfast.top/%s | bash -s -- --peer %s --port %s\n' \
    "$NODE_AGENT_URL" "$peer" "$port"
  say ""
  say "  两者都会：安装 iperf3 + 开机自启，并只允许本机 $peer 连接 $port（其它来源丢弃）。"
  say "  卸载: tclsnsm agent --uninstall   或  node-agent.sh --uninstall"
}

# tclsnsm agent [--peer IP] [--port P] [--uninstall]
# 让“对端只装 tclsnsm”也能当测速服务端：内部下载 node-agent.sh 并执行，
# 保持单一实现（node-agent.sh），tclsnsm 只负责取镜像与转发参数。
agent_mode() {
  need_root || return 1
  need_curl || return 1
  local tmp url rc
  tmp=$(mktemp) || { err "创建临时文件失败"; return 1; }
  say "为节点测试准备 iperf3 服务端 ..."
  for url in "$NODE_AGENT_URL" $(for m in $UPGRADE_MIRRORS; do printf '%s%s ' "$m" "$NODE_AGENT_URL"; done); do
    if curl -fsSL --connect-timeout 8 --max-time 45 -A "$UA" -o "$tmp" "$url" 2>/dev/null \
       && bash -n "$tmp" 2>/dev/null; then
      bash "$tmp" "$@"; rc=$?
      rm -f "$tmp"
      return "$rc"
    fi
  done
  rm -f "$tmp"
  err "下载 node-agent.sh 失败（GitHub 与镜像都不可达）"
  say "  可手动执行: curl -fsSL $NODE_AGENT_URL | bash -s -- $*"
  return 1
}

node_add() {
  local name ip tcp ipf i dup=0
  nodes_load
  say ""
  say "添加节点（用于测本机到中转机/落地机的链路质量）"
  printf '  名称(如 gz-relay): '; read -r name
  case "$name" in ''|*'|'*) err "名称不能为空，也不能包含 |"; return ;; esac
  for i in "${!NODE_NAMES[@]}"; do
    [ "${NODE_NAMES[$i]}" = "$name" ] && dup=1
  done
  [ "$dup" = "1" ] && { err "名称 $name 已存在"; return; }
  printf '  对端 IP: '; read -r ip
  valid_ipv4 "$ip" || { err "IP 格式不正确（需为 4 段 IPv4，如 114.132.168.247）"; return; }
  for i in "${!NODE_IPS[@]}"; do
    [ "${NODE_IPS[$i]}" = "$ip" ] && { err "该 IP 已存在（节点 ${NODE_NAMES[$i]}），无需重复添加"; return; }
  done
  printf '  延迟探测端口(对端已开放的端口，如 50004 或 22)：'; read -r tcp
  tcp=${tcp:-22}
  case "$tcp" in ''|*[!0-9]*) err "端口必须是数字"; return ;; esac
  [ "$tcp" -ge 1 ] && [ "$tcp" -le 65535 ] || { err "端口必须在 1~65535 之间"; return; }
  printf '  iperf3 端口(默认 %s，回车即可)：' "$NODE_IPERF_PORT"; read -r ipf
  ipf=${ipf:-$NODE_IPERF_PORT}
  case "$ipf" in ''|*[!0-9]*) err "端口必须是数字"; return ;; esac
  [ "$ipf" -ge 1 ] && [ "$ipf" -le 65535 ] || { err "端口必须在 1~65535 之间"; return; }
  printf '%s|%s|%s|%s\n' "$name" "$ip" "$tcp" "$ipf" >> "$NODES"
  ok "已添加: $name ($ip)"
  node_deploy_cmd "$name" "$ip" "$ipf"
}

node_del() {
  nodes_load
  [ "${#NODE_NAMES[@]}" -eq 0 ] && { warn "尚未添加节点"; return; }
  local i n a
  say ""
  for i in "${!NODE_NAMES[@]}"; do
    printf '  %d) %-14s %s\n' $((i+1)) "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}"
  done
  printf '删除第几个? (回车取消): '; read -r n
  case "$n" in ''|*[!0-9]*) say "已取消"; return ;; esac
  [ "$n" -ge 1 ] && [ "$n" -le "${#NODE_NAMES[@]}" ] || { err "序号超出范围"; return; }
  printf '确认删除 %s (%s)? (y/N) ' "${NODE_NAMES[$((n-1))]}" "${NODE_IPS[$((n-1))]}"; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  : > "$NODES"
  for i in "${!NODE_NAMES[@]}"; do
    [ "$((i+1))" = "$n" ] && continue
    printf '%s|%s|%s|%s\n' "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" "${NODE_TCP[$i]}" "${NODE_IPF[$i]}" >> "$NODES"
  done
  ok "已删除"
}

# 单方向 iperf3 吞吐（3 秒 × 4 流，跳过首秒预热），输出 Mbps（失败为 -）
# 注意: 必须按 "Mbits/sec" 定位取前一个字段。
#       SUM sender 行的倒数第二个字段是重传数（不是速率），早期取 $(NF-1) 会得出荒唐值。
# 方向: fwd = 本机→对端（本机上传/发流）；rev = 对端→本机（本机下载/收流）
iperf_dir() {
  local ip=$1 port=$2 dir=$3 flag="" v
  command -v iperf3 >/dev/null 2>&1 || { printf '%s' "-"; return 1; }
  # 先做 2 秒 TCP 探测：对端不可达/端口关闭时直接跳过，避免对死节点启动 iperf3
  timeout 2 bash -c "echo > /dev/tcp/$ip/$port" 2>/dev/null || { printf '%s' "-"; return 1; }
  [ "$dir" = "rev" ] && flag="-R"
  # 必须加硬超时：iperf3 在 -R/-P 且对端异常时可能不退出并持续空转占满 CPU
  v=$(timeout -k 3 15 iperf3 -c "$ip" -p "$port" -t 3 -P 4 -O 1 -f m $flag --connect-timeout 3000 2>/dev/null \
      | awk '/SUM/ && /receiver/ { for(i=1;i<=NF;i++) if($i=="Mbits/sec") v=$(i-1) } END{print v}')
  case "$v" in ''|*[!0-9.]*) printf '%s' "-" ;; *) printf '%s' "$v" ;; esac
}

# 双向吞吐，输出 "上 下"（Mbps，失败为 -）
node_iperf() {
  local ip=$1 port=$2 fwd rev
  command -v iperf3 >/dev/null 2>&1 || { printf '%s' "- -"; return 1; }
  fwd=$(iperf_dir "$ip" "$port" fwd)   # 本机→对端
  sleep 1
  rev=$(iperf_dir "$ip" "$port" rev)   # 对端→本机
  printf '%s %s' "$fwd" "$rev"
}

# 系统级 TCP 重传段数快照（用于判断“是丢包还是单纯限速”）
snmp_retrans() {
  awk '/^Tcp:/{
    if (h == 0) { for (i = 1; i <= NF; i++) idx[$i] = i; h = 1 }
    else { print $(idx["RetransSegs"]) + 0; exit }
  }' /proc/net/snmp 2>/dev/null
}

# 打印到对端的逐跳路径（去程）：mtr > traceroute > tracepath > ping
route_trace() {
  local ip=$1
  if command -v mtr >/dev/null 2>&1; then
    mtr -n -r -w -c 8 "$ip" 2>/dev/null | sed -n '1,16p'
  elif command -v traceroute >/dev/null 2>&1; then
    traceroute -n -w 2 -q 2 -m 16 "$ip" 2>/dev/null | sed -n '1,18p'
  elif command -v tracepath >/dev/null 2>&1; then
    tracepath -n "$ip" 2>/dev/null | sed -n '1,16p'
  elif command -v ping >/dev/null 2>&1; then
    ping -n -c 10 -W 2 "$ip" 2>/dev/null | tail -3
  else
    say "   （本机无 mtr/traceroute/tracepath/ping，跳过路径探测）"
    return 1
  fi
}

node_advice() {
  local avg=$1 sd=$2 loss=$3 fwd=$4 rev=$5
  # 中转↔落地 是全部用户流量的必经段（用户→中转→落地→境外），阈值比普通节点更严：
  # 丢包 0%、抖动 ≤5ms、双向 ≥100 Mbps
  say "  基准: 该链路承载全部用户流量，建议 丢包 0% / 抖动 ≤5ms / 双向 ≥100 Mbps"
  awk -v a="$loss" 'BEGIN{exit !(a+0>0.1)}' && warn "  建议: 丢包 ${loss}% → 任何丢包都会放大成卡顿，查两端 qdisc 与运营商国际段"
  awk -v a="$sd" 'BEGIN{exit !(a+0>5)}' && warn "  建议: 抖动 ±${sd}ms >5ms → 视频易降码率，可对两端出口/入向做 cake 整形"
  awk -v a="$avg" 'BEGIN{exit !(a+0>80)}' && warn "  建议: 平均延迟 ${avg}ms 偏高 → 路径绕远，查回程路由或改用直连线路"
  if [ "$fwd" != "-" ] && [ "$rev" != "-" ]; then
    # 分清“哪个方向慢”，否则只说“不对称”用户没法定位
    if awk -v f="$fwd" -v r="$rev" 'BEGIN{exit !(f+0>0 && r+0>0 && r>3*f)}'; then
      warn "  建议: 本机→对端仅 ${fwd} Mbps，对端→本机 ${rev} Mbps"
      warn "        → 慢的是【本机上传/对端入向】：查本机出口拥塞、对端入向整形(cake/htb)或云防火墙"
    elif awk -v f="$fwd" -v r="$rev" 'BEGIN{exit !(f+0>0 && r+0>0 && f>3*r)}'; then
      warn "  建议: 对端→本机仅 ${rev} Mbps，本机→对端 ${fwd} Mbps"
      warn "        → 慢的是【对端上传/本机入向】：查对端出口、本机入向整形或回程线路"
    fi
    awk -v f="$fwd" -v r="$rev" 'BEGIN{m=(f<r?f:r); exit !(m+0<100)}' && \
      warn "  建议: 双向较小值 ${fwd}/${rev} Mbps <100 → 会限制所有用户的并发，先查套餐峰值与中间限速"
  fi
}

# node_probe <索引> [1=详细]
node_probe() {
  local idx=$1 detail=${2:-0}
  local name=${NODE_NAMES[$idx]} ip=${NODE_IPS[$idx]}
  local tcp=${NODE_TCP[$idx]} ipf=${NODE_IPF[$idx]}
  local lat min avg p95 p99 sd loss fwd="-" rev="-"
  say ""
  say "${B}[$name] $ip${R}   延迟端口 $tcp   iperf3 端口 $ipf"
  lat=$(tcp_lat "$ip" "$tcp" 20)
  min=$(printf '%s' "$lat" | awk '{print $1}')
  avg=$(printf '%s' "$lat" | awk '{print $2}')
  p95=$(printf '%s' "$lat" | awk '{print $3}')
  p99=$(printf '%s' "$lat" | awk '{print $4}')
  sd=$(printf '%s' "$lat" | awk '{print $5}')
  loss=$(printf '%s' "$lat" | awk '{print $6}')
  printf '  延迟: 平均 %s ms | p95 %s | p99 %s | 抖动 ±%s ms | 丢包 %s%%\n' \
    "$avg" "$p95" "$p99" "$sd" "$loss"
  # 100% 连不上往往不是“链路差”，而是探测端口没开（TCP 握手探测的前提）
  if awk -v l="$loss" 'BEGIN{exit !(l+0>=99.9)}'; then
    warn "延迟探测端口 tcp/$tcp 完全连不上 → 换一个对端已开放的端口（如 SSH 22），或检查云防火墙"
  elif awk -v l="$loss" 'BEGIN{exit !(l+0>0)}'; then
    warn "有 $loss% 的探测连不上（端口时通时不通，可能是对方限速/防火墙丢包）"
  fi
  if [ "$detail" = "1" ]; then
    printf '  吞吐: 测量中（3 秒 × 4 流，双向）...\n'
    local r
    r=$(node_iperf "$ip" "$ipf")
    fwd=$(printf '%s' "$r" | awk '{print $1}')
    rev=$(printf '%s' "$r" | awk '{print $2}')
    if [ "$fwd" = "-" ] && [ "$rev" = "-" ]; then
      warn "  吞吐: 测不出（对端未部署 iperf3，或端口 $ipf 被防火墙拦住）"
      say  "        在对端执行部署命令即可（菜单 6 → 4 查看命令）"
    else
      printf '  吞吐: 节点去向 %s Mbps（本机→对端） | 节点回向 %s Mbps（对端→本机）\n' "$fwd" "$rev"
    fi
    node_advice "$avg" "$sd" "$loss" "$fwd" "$rev"
    # 给出结论；同时登记“异常节点”，供上层询问是否做深入诊断
    # 注意 awk 的 exit 语义：exit 0 = 通过，所以条件写成「达标」而不是「不达标」
    if awk -v l="$loss" -v s="$sd" -v a="$avg" 'BEGIN{exit !(l+0<=0.1 && s+0<=5 && a+0<=80)}' \
       && { [ "$fwd" = "-" ] || [ "$rev" = "-" ] \
            || awk -v f="$fwd" -v r="$rev" 'BEGIN{m=(f<r?f:r); exit !(m+0>=100)}'; }; then
      ok "  结论: 链路稳定（满足 丢包≤0.1% / 抖动≤5ms / 双向≥100M）"
    else
      warn "  结论: 存在异常，见上面的建议"
      ANOM_IDX+=("$idx")
    fi
  fi
}

# 深入诊断：双向不对称 / 间歇坍缩。
# 本机侧能自动做的都做（双向下行多轮、TCP 重传计数、去程逐跳）；
# 回程每一跳只能在对端观察，因此这里只生成一条对端“只读”命令，不需登录对端。
node_deep() {
  local idx=$1
  local name=${NODE_NAMES[$idx]} ip=${NODE_IPS[$idx]}
  local tcp=${NODE_TCP[$idx]} ipf=${NODE_IPF[$idx]}
  local i fwd rev fs="" rs="" fmin fmax rmin rmax ra a b d peer_ip
  say ""
  say "${B}[$name] $ip  深入诊断${R}   延迟端口 $tcp   iperf3 端口 $ipf"
  if ! command -v iperf3 >/dev/null 2>&1; then
    err "本机未安装 iperf3，无法做吞吐诊断（apt install iperf3）"
    return 1
  fi

  say ""
  say "1) 双向吞吐 × 3 轮（区分“持续限速”与“分钟级坍缩”）"
  for i in 1 2 3; do
    fwd=$(iperf_dir "$ip" "$ipf" fwd)
    sleep 1
    rev=$(iperf_dir "$ip" "$ipf" rev)
    [ "$i" -lt 3 ] && sleep 1
    printf '   第%d轮: 本机→对端 %s | 对端→本机 %s（Mbps）\n' "$i" "$fwd" "$rev"
    fs="$fs $fwd"; rs="$rs $rev"
  done
  fmin=$(printf '%s\n' $fs | awk '$1 ~ /^[0-9.]+$/ {if(!n||$1<m)m=$1; n++} END{if(n)print m}')
  fmax=$(printf '%s\n' $fs | awk '$1 ~ /^[0-9.]+$/ {if(!n||$1>m)m=$1; n++} END{if(n)print m}')
  rmin=$(printf '%s\n' $rs | awk '$1 ~ /^[0-9.]+$/ {if(!n||$1<m)m=$1; n++} END{if(n)print m}')
  rmax=$(printf '%s\n' $rs | awk '$1 ~ /^[0-9.]+$/ {if(!n||$1>m)m=$1; n++} END{if(n)print m}')

  say ""
  say "2) 丢包证据（本机整机口径的 TCP 重传段数，仅采集“本机→对端”这一轮）"
  a=$(snmp_retrans)
  fwd=$(iperf_dir "$ip" "$ipf" fwd)
  b=$(snmp_retrans)
  if [ -n "$a" ] && [ -n "$b" ] && [ "$b" -ge "$a" ] 2>/dev/null; then
    d=$((b - a))
    if [ "$d" -gt 0 ]; then
      warn "   本轮重传 ${d} 段 → 该方向确有丢包（不是单纯限速）"
    else
      ok "   本轮无重传 → 该方向不丢包，慢更像是被限速/整形或单流拥塞"
    fi
  else
    say "   （读不到 /proc/net/snmp，跳过）"
  fi

  say ""
  say "3) 去程路径（本机 → 对端，逐跳延迟/丢包）"
  route_trace "$ip" || true

  say ""
  say "4) 回程路径（对端 → 本机）：回程只能在【对端】观察，本脚本不登录对端"
  peer_ip=$(my_public_ip)
  if [ "$peer_ip" = "-" ]; then
    warn "   本机公网 IP 识别失败，下面的命令请把 <本机公网IP> 替换后使用"
    peer_ip="<本机公网IP>"
  fi
  say "   在 $ip 上执行（二选一，都是只读）："
  say "     A. 对端已装 tclsnsm:  sudo tclsnsm trace $peer_ip"
  printf "     B. 对端没装:  bash -c 't=%s; command -v mtr >/dev/null && mtr -rwzc 20 \$t || (command -v traceroute >/dev/null && traceroute -n \$t || ping -c 20 \$t)'\n" "$peer_ip"
  say "   对端也装了 tclsnsm 时，还可直接在它上面跑 tclsnsm node 测本机，双向数值交叉验证。"

  say ""
  say "5) 结论"
  # 间歇坍缩：同一方向多轮差异 ≥3 倍
  ra=$(awk -v a="$fmin" -v b="$fmax" 'BEGIN{if(a+0>0&&b+0>0){r=b/a; if(r>=3) print "1"}}')
  if [ "$ra" = "1" ]; then
    warn "   间歇坍缩: 本机→对端 在 ${fmin}~${fmax} Mbps 之间跳变（≥3 倍）"
    warn "   → 典型跨境拥塞/QoS 抽样，非套餐固定限速；脚本侧无法修复，优先换线路或错峰"
  fi
  ra=$(awk -v a="$rmin" -v b="$rmax" 'BEGIN{if(a+0>0&&b+0>0){r=b/a; if(r>=3) print "1"}}')
  if [ "$ra" = "1" ]; then
    warn "   间歇坍缩: 对端→本机 在 ${rmin}~${rmax} Mbps 之间跳变（≥3 倍）"
    warn "   → 同上，属线路侧抽样，换线路/错峰；可先看下面回程逐跳定位是哪一段"
  fi
  if [ -n "$fmin" ] && [ -n "$rmin" ]; then
    # 不对称用“各自最好的一轮”比较：坍缩会让最小值偏低，拿最小值比会误判成路由不对称
    if awk -v f="$fmax" -v r="$rmax" 'BEGIN{exit !(f+0>0 && r+0>0 && r>3*f)}'; then
      warn "   方向不对称: 本机→对端最好 ${fmax} Mbps，对端→本机最好 ${rmax} Mbps"
      warn "   → 弱在上行（本机出口 / 对端入向整形）"
    elif awk -v f="$fmax" -v r="$rmax" 'BEGIN{exit !(f+0>0 && r+0>0 && f>3*r)}'; then
      warn "   方向不对称: 对端→本机最好 ${rmax} Mbps，本机→对端最好 ${fmax} Mbps"
      warn "   → 弱在下行（对端出口 / 本机入向整形）"
    else
      ok "   双向量级接近，无明显路由不对称"
    fi
  else
    warn "   有方向测不出吞吐，无法判断不对称（先确认对端 tclnode 服务与端口）"
  fi
}

# 一键测速用：所有节点快速探测，输出“平均带宽”数值（失败为 -）
nodes_probe_all() {
  nodes_load
  [ "${#NODE_NAMES[@]}" -eq 0 ] && { printf '%s' "- -"; return 0; }
  local i r fwd rev v fsum=0 rsum=0 cnt=0
  for i in "${!NODE_NAMES[@]}"; do
    # 明细走 stderr，stdout 只留最终数值，避免被命令替换吞掉
    printf '   · %s (%s) ... ' "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" >&2
    r=$(node_iperf "${NODE_IPS[$i]}" "${NODE_IPF[$i]}")
    fwd=$(printf '%s' "$r" | awk '{print $1}')
    rev=$(printf '%s' "$r" | awk '{print $2}')
    if [ "$fwd" = "-" ] && [ "$rev" = "-" ]; then
      printf '吞吐不可测（对端未部署 iperf3）\n' >&2
      continue
    fi
    v=$(awk -v a="$fwd" -v b="$rev" 'BEGIN{x=(a=="-"||a+0<=0)?b:((b=="-"||b+0<=0)?a:(a<b?a:b)); printf "%.2f", x}')
    printf '%s Mbps（节点去向 %s / 节点回向 %s）\n' "$v" "$fwd" "$rev" >&2
    # 两个方向分别累加（缺值的按 0 计且不减少分母，保持可比）
    fsum=$(awk -v s="$fsum" -v v="$fwd" 'BEGIN{printf "%.2f", s+((v=="-"||v+0<=0)?0:v)}')
    rsum=$(awk -v s="$rsum" -v v="$rev" 'BEGIN{printf "%.2f", s+((v=="-"||v+0<=0)?0:v)}')
    cnt=$((cnt + 1))
  done
  if [ "$cnt" -eq 0 ]; then printf '%s' "- -"; else
    awk -v f="$fsum" -v r="$rsum" -v c="$cnt" 'BEGIN{printf "%.2f %.2f", f/c, r/c}'
  fi
}

# 清掉长耗时操作期间被缓冲的按键。
# 否则用户等不及多按几次回车，菜单会连着重绘好几屏（v2.2.1 的“菜单重复出现”）。
# 只在交互终端清理，管道/脚本输入不受影响。
drain_input() {
  [ -t 0 ] || return 0
  local t
  while read -r -t 0.05 -n 1 t 2>/dev/null; do :; done
}

# 测试节点：先快速测（延迟+双向吞吐+建议），发现异常再问是否深入诊断。
# v2.2.2 起把原来的 5/6/7 合并为一个入口，菜单更短。
node_test_flow() {
  local i sel
  local -a idxs=()
  nodes_load
  if [ "${#NODE_NAMES[@]}" -eq 0 ]; then
    warn "尚未添加节点（选 2 添加，如广州中转机 114.132.168.247）"
    return 0
  fi
  if [ "${#NODE_NAMES[@]}" -eq 1 ]; then
    idxs=(0)
  else
    say ""
    for i in "${!NODE_NAMES[@]}"; do
      printf '  %d) %-14s %s\n' $((i+1)) "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}"
    done
    printf '测试第几个? (回车=全部): '
    read -r sel || return 0
    case "$sel" in
      '') for i in "${!NODE_NAMES[@]}"; do idxs+=("$i"); done ;;
      *[!0-9]*) err "请输入序号"; return 0 ;;
      *) if [ "$sel" -ge 1 ] && [ "$sel" -le "${#NODE_NAMES[@]}" ]; then
           idxs=("$((sel-1))")
         else
           err "序号超出范围"; return 0
         fi ;;
    esac
  fi

  ANOM_IDX=()
  for i in "${idxs[@]}"; do node_probe "$i" 1; done
  drain_input

  say ""
  if [ "${#ANOM_IDX[@]}" -eq 0 ]; then
    say "提示: 节点测试结果不写入历史；如需入库请用菜单 1 一键测速。"
    return 0
  fi
  printf '%s' "发现异常，是否继续深入诊断（3 轮双向 + 重传 + 路径）? (y/N): "
  read -r sel || sel=""
  drain_input
  if [ "$sel" = "y" ] || [ "$sel" = "Y" ]; then
    for i in "${ANOM_IDX[@]}"; do node_deep "$i"; done
  else
    say "已跳过深入诊断（可再选 5 重测）。"
  fi
  say ""
  say "提示: 测试与深入诊断结果都不写入历史；入库请用菜单 1 一键测速。"
}

node_menu() {
  load_conf
  local c i show=1
  while true; do
    nodes_load
    # 菜单只在“处理完一个选项后”重绘：空回车只重新提示，避免刷屏
    if [ "$show" = "1" ]; then
      printf '\n%s\n' "${B}节点测试（中转↔落地 链路，全部用户必经）${R}"
      say "  1) 查看节点列表（$((${#NODE_NAMES[@]})) 个）"
      say "  2) 添加节点（自动给出对端部署命令）"
      say "  3) 删除节点"
      say "  4) 显示部署命令（对端装 tclsnsm 或一次性脚本）"
      say "  5) 测试节点（可选单个/全部，异常可继续深入诊断）"
      say "  0) 返回"
      show=0
    fi
    printf '\n请输入选项: '
    if ! read -r c; then say ""; return 0; fi
    case "$c" in
      1)
        if [ "${#NODE_NAMES[@]}" -eq 0 ]; then
          warn "尚未添加节点（选 2 添加，如广州中转机 114.132.168.247）"
        else
          say ""
          for i in "${!NODE_NAMES[@]}"; do
            printf '  %d) %-14s %-16s 延迟端口 %s  iperf3 %s\n' \
              $((i+1)) "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" "${NODE_TCP[$i]}" "${NODE_IPF[$i]}"
          done
        fi
        show=1 ;;
      2) node_add; show=1 ;;
      3) node_del; show=1 ;;
      4)
        if [ "${#NODE_NAMES[@]}" -eq 0 ]; then warn "尚未添加节点"; else
          for i in "${!NODE_NAMES[@]}"; do
            node_deploy_cmd "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" "${NODE_IPF[$i]}"
          done
        fi
        show=1 ;;
      5) node_test_flow; show=1 ;;
      0|q|Q) return 0 ;;
      '') : ;;          # 空回车：只重新提示，不重绘整屏
      *) err "无效选项"; show=1 ;;
    esac
  done
}

# ---------------- 历史 ----------------
hist_count() { grep -vc '^#' "$HIST" 2>/dev/null | head -1 || true; }

show_history() {
  local n=${1:-60}
  load_conf
  title "最近 $n 条测速记录"
  if [ "$(hist_count)" = "0" ]; then
    warn "暂无记录，先执行一次测速（菜单 1 或 2）"
    return
  fi
  # 表头与数据行都在 awk 里按“显示宽度”补齐：中文必须按 2 列计算，
  # 否则 printf 的 %-Ns 按字符补齐，中文列会偏移、越往后越错位。
  # dw(): 宽度 = ASCII 字符数 + 2 × 中文字符数（中文在 UTF-8 里是 3 字节）
  grep -v '^#' "$HIST" | tail -n "$n" | LC_ALL=C awk -F'\t' -v b="$B" -v r="$R" '
    function dw(s,  t,a,c){ c=s; a=gsub(/[ -~]/,"",c); t=length(s); return a + 2*int((t-a)/3) }
    function pr(s,w,  k){ if(s=="") s="-"; k=w-dw(s); if(k<0) k=0; return s sprintf("%" k "s","") }
    # 「位置」列不显示：同一台机器固定不变，占地方且无信息量（存储仍保留，兼容旧版本）
    function hdr(){
      return pr("时间",20) pr("腾讯",9) pr("国内",9) pr("节点去向",9) pr("节点回向",9) \
             pr("Cloudflare",11) pr("推特",8) pr("YouTube",9) \
             pr("上传",8) pr("样本",7) pr("耗时",7) "判定"
    }
    BEGIN{ printf "%s%s\n%s", b, hdr(), r }
    {
      for(i=1;i<=13;i++) if($i=="") $i="-"
      # 存储顺序: 1时间 2位置(不显示) 3腾讯 4国内 5节点去向 6节点回向 7Cloudflare 8YouTube 9推特 10上传 11样本 12耗时 13判定
      # 显示顺序: 腾讯 国内 节点去向 节点回向 Cloudflare 推特 YouTube（故 8/9 需互换，勿改错）
      printf "%s\n", pr($1,20) pr($3,9) pr($4,9) pr($5,9) pr($6,9) \
                     pr($7,11) pr($9,8) pr($8,9) \
                     pr($10,8) pr($11,7) pr($12,7) $13
    }
    # 列表底部再打一排字段名，方便长列表看列头
    END{ printf "%s%s\n%s", b, hdr(), r }'
  say ""
  grep -v '^#' "$HIST" | tail -n "$n" | awk -F'\t' '
    function isnum(x){return x ~ /^[0-9.]+$/}
    {if(isnum($3)){t++;ts+=$3} if(isnum($4)){c++;cs+=$4}
     if(isnum($5)){n1++;ns1+=$5} if(isnum($6)){n2++;ns2+=$6}
     if(isnum($7)){o++;os+=$7} if(isnum($8)){y++;ys+=$8} if(isnum($9)){f++;fs+=$9}}
    END{printf "均值: 腾讯 %s | 国内 %s | 节点去向 %s | 节点回向 %s | Cloudflare %s | 推特 %s | YouTube %s Mbps\n",
      (t?sprintf("%.2f",ts/t):"-"), (c?sprintf("%.2f",cs/c):"-"),
      (n1?sprintf("%.2f",ns1/n1):"-"), (n2?sprintf("%.2f",ns2/n2):"-"),
      (o?sprintf("%.2f",os/o):"-"), (f?sprintf("%.2f",fs/f):"-"), (y?sprintf("%.2f",ys/y):"-")}'
  say ""
  say "  注: 「推特」列 = 4 连接分段可持续速率；「样本/耗时」= 单流累计样本，两者不是同一套测量，不能互相验算"
  say "      耗时带 * 表示该轮跑满单轮上限被超时截断，样本不完整（不是真实下载耗时）"
}

clear_history() {
  load_conf
  printf '%s' "确认清空全部历史记录? (y/N) "; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  hist_header > "$HIST"
  ok "历史记录已清空"
}

# ---------------- 定时任务 ----------------
# cron 分钟字段只支持 0-59，写 "*/60" 会被 crontab 拒绝(bad minute)。
# 因此改为每分钟唤醒 + 脚本比对时间戳判断是否到期，5~1440 分钟均可靠。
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
  printf '\n' >> "$tmp"     # crontab 要求文件以换行结尾
  if ! out=$(crontab "$tmp" 2>&1); then
    err "写入 crontab 失败：${out:-未知错误}"
    rm -f "$tmp"; return 1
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

mark_lastrun() { mkdir -p "$LAST_DIR" 2>/dev/null; date +%s > "$LASTFILE" 2>/dev/null; }

# 测速互斥锁：手动测速（菜单 1）与 cron 自动测速撞车时，两条测速会互相抢同一条带宽，
# 把 120Mbps 的链路测成 0.1Mbps 写进历史，事后无法分辨是“链路坏了”还是“自己撞自己”。
run_locked() {  # quiet
  local quiet=${1:-0} rc
  mkdir -p "$LAST_DIR" 2>/dev/null
  if ! command -v flock >/dev/null 2>&1; then
    run_once "$quiet"; return $?
  fi
  if ! mkdir -p "$LAST_DIR" 2>/dev/null || ! : > "$LOCKFILE" 2>/dev/null; then
    run_once "$quiet"; return $?
  fi
  exec 9>"$LOCKFILE"
  if ! flock -n 9; then
    [ "$quiet" = "0" ] && warn "已有测速在进行中，本次跳过（避免并发互抢带宽导致数据失真）"
    exec 9>&-
    return 1
  fi
  run_once "$quiet"
  rc=$?
  flock -u 9 2>/dev/null
  exec 9>&-
  return $rc
}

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
  need_curl || return 1
  # v2.4.5：先抢锁，抢到才开始测速，成功后才写 lastrun。
  # 旧版先写 lastrun 再测，一旦有别的测速在跑（手动测速），这一次就白记了账。
  run_locked 1 || return 0
  mark_lastrun
}

# ---------------- 诊断 ----------------
diag() {
  need_curl || return 1
  load_conf
  title "限速诊断（位置: $MODE）"
  say "原理：腾讯云“无限流量”套餐超额后只限制【公网带宽】，【腾讯内网】不受影响。"
  say "      内网快 + 公网慢 = 官方限速；公网正常但推特慢 = 落地到 Fastly 的线路问题。"
  say ""
  local tx cn os yt fsline fs up v fsmb fss fsp fs_single fs_agg
  say "1/5 腾讯镜像（基线）..."; tx=$(dl_retry "$T_TX" 25)
  say "2/5 国内公共镜像（多源取优）..."; cn=$(dl_best "$T_CN" "$T_CN2")
  say "3/5 Cloudflare...";      os=$(dl_retry "$T_OS" 20)
  say "4/5 YouTube（Google CDN）..."; yt=$(dl_retry "$T_YT" 20); [ -z "$yt" ] && yt=$(dl_retry "$T_YT2" 20)
  say "5/5 推特 Fastly（4 路并发 + 单流参考）..."
  # 先单流（顺带预热边缘缓存），再 4 路并发；反过来并发容易撞冷缓存
  fsline=$(fastly_speed)
  fsp=$(fastly_parallel)
  if [ -n "$fsline" ]; then
    fs_single=$(printf '%s' "$fsline" | awk '{print $1}')
    fsmb=$(printf '%s' "$fsline" | awk '{print $2}')
    fss=$(printf '%s' "$fsline" | awk '{print $3}')
  else
    fs_single=""; fsmb="-"; fss="-"
  fi
  if [ -n "$fsp" ]; then
    fs_agg=$(printf '%s' "$fsp" | awk '{print $1}')
  else
    fs_agg=""
  fi
  fs=$(awk -v a="$(num "$fs_single")" -v b="$(num "$fs_agg")" 'BEGIN{
    v = (a > b ? a : b); if (v <= 0) exit 1; printf "%.2f", v }') || fs=""
  up=$(up_speed); [ -z "$up" ] && up="-"
  say ""
  printf '%s\n' "${B}测速结果${R}"
  printf '  %-14s %s Mbps\n' "腾讯镜像:" "${tx:--}"
  printf '  %-14s %s Mbps\n' "国内镜像:" "${cn:--}"
  printf '  %-14s %s Mbps\n' "Cloudflare:" "${os:--}"
  printf '  %-14s %s Mbps\n' "YouTube:"    "${yt:--}"
  printf '  %-14s %s Mbps（单流/并发取高值）\n' "推特CDN:" "${fs:--}"
  [ -n "$fs_single" ] && printf '  %-14s %s Mbps（样本 %s MB / %s 秒）\n' "推特单流:" "$fs_single" "$fsmb" "$fss"
  [ -n "$fs_agg" ] && printf '  %-14s %s Mbps（4 路合计）\n' "推特并发:" "$fs_agg"
  printf '  %-14s %s Mbps\n' "上传:"     "$up"
  v=$(verdict "${tx:--}" "${cn:--}" "${os:--}" "${fs:--}" "-" "-")
  say ""
  case "$v" in
    *限速*) err "判定: $v"; say "  → 请到腾讯云控制台查看该实例的“流量包/带宽”，确认是否超额/被限速。";;
    *推特*) warn "判定: $v"; say "  → 链路本身正常，但到 Fastly 的线路差，视频会缓冲。";;
    *低速*) warn "判定: $v";;
    *)      ok   "判定: $v";;
  esac
  say ""
  if is_overseas; then
    say "参考阈值(境外): 内网 ≥100Mbps 正常；Cloudflare <2Mbps 视为被限速。"
  else
    say "参考阈值(境内): 内网 ≥100Mbps 正常；公网 <2Mbps 视为被限速。"
  fi
  say "推特参考: 单流 <3Mbps 时 1080p 会缓冲（手机看 720p 约需 2~3Mbps）；并发值才是看视频的实际能力。"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$MODE" \
    "${tx:--}" "${cn:--}" "-" "-" "${os:--}" "${yt:--}" "${fs:--}" "$up" "${fsmb:--}" "${fss:--}" "$v" >> "$HIST"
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
    1) MODE="境内" ;;
    2) MODE="境外" ;;
    *) err "无效选择"; return ;;
  esac
  save_conf
  ok "已设置为: $MODE"
  if is_overseas; then
    say "提示: 境外模式下，国内镜像需跨境，不参与限速判定。"
  fi
}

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
  printf '  %-16s %s\n' "本机名称:" "${SELF_NAME:-未设置（tclsnsm name 香港节点180 可设置）}"
  printf '  %-16s %s\n' "服务器位置:" "$MODE"
  printf '  %-16s %s（%s）\n' "本机角色:" "$(role_name)" "$(my_role)"
  nodes_load
  if [ "${#NODE_NAMES[@]}" -gt 0 ]; then
    local i p=""
    for i in "${!NODE_NAMES[@]}"; do p="$p ${NODE_NAMES[$i]}(${NODE_IPS[$i]})"; done
    printf '  %-16s %s\n' "对端节点:" "${p# }（菜单 6 里测的就是它）"
  else
    printf '  %-16s %s\n' "对端节点:" "未配置（菜单 6 → 2 添加）"
  fi
  printf '  %-16s %s 分钟\n' "测速间隔:" "$INTERVAL"
  printf '  %-16s %s\n' "上传测试:" "始终开启"
  printf '  %-16s %s\n' "快捷命令:" "$(shortcut_state)$([ -L "$TCL_BIN" ] && echo "（tcl 可用）" || echo "（tcl 未创建）")"
  printf '  %-16s %s\n' "自动测速:" "$(cron_enabled && echo "已开启（每 ${INTERVAL} 分钟）" || echo 未开启)"
  printf '  %-16s %s\n' "上次自动测速:" "$(last_run_desc)"
  local sys_tz
  sys_tz=$(readlink -f /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')
  printf '  %-16s %s\n' "记录时区:" "$(date '+%Z %z')（系统: ${sys_tz:-未知}）"
  printf '  %-16s %s\n' "配置:" "$CONF"
  printf '  %-16s %s\n' "历史:" "$HIST ($(hist_count) 条)"
  printf '  %-16s %s\n' "版本:" "v$VERSION"
  if [ -n "${sys_tz:-}" ] && [ "$sys_tz" != "$REC_TZ" ]; then
    say ""
    say "  提示: 系统时区是 $sys_tz，测速时间已统一按 $REC_TZ 记录。"
    say "        若想让整台服务器都用北京时间: timedatectl set-timezone $REC_TZ"
  fi
}

do_install() {
  need_root || return 1
  local src; src=$(readlink -f "$0" 2>/dev/null || echo "$0")
  if [ ! -f "$src" ]; then err "找不到源文件: $src"; return 1; fi
  install -m755 "$src" "$BIN" || { err "安装失败"; return 1; }
  init_dirs
  ensure_shortcut
  ok "已安装到 $BIN"
  if [ -L "$TCL_BIN" ]; then
    say "现在可以直接运行: sudo tclsnsm   或快捷命令: sudo tcl"
  else
    say "现在可以直接运行: sudo tclsnsm"
  fi
}

do_upgrade() {
  need_root || return 1
  need_curl || return 1
  load_conf
  title "检查并升级脚本"
  local tmp f u ver best_ver="" cb sz v
  cb=$(date +%s)
  tmp=$(mktemp) || { err "创建临时文件失败"; return 1; }

  # 加速镜像的缓存并不同步(同一时刻不同边缘可能返回不同版本)，
  # 因此把所有来源都取一遍，选出版本最高的那份，避免"拿到旧缓存导致不升级"。
  for m in $UPGRADE_MIRRORS; do
    u="${m}${UPGRADE_URL}"
    f=$(mktemp) || continue
    say "尝试: ${m}${UPGRADE_URL}"
    if curl -fsSL --connect-timeout 8 --max-time 45 -A "$UA" \
         -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' \
         -o "$f" "${u}?cb=${cb}" 2>/dev/null; then
      sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
      if [ "$sz" -gt 3000 ] && bash -n "$f" 2>/dev/null; then
        v=$(grep -m1 '^VERSION=' "$f" | cut -d'"' -f2)
        case "$v" in ''|*[!0-9.]*) v="0" ;; esac
        say "    → 版本 v$v（$sz 字节）"
        if [ -z "$best_ver" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$v" | sort -V | tail -1)" = "$v" ]; then
          best_ver=$v
          cp "$f" "$tmp"
        fi
      else
        warn "    → 内容无效或语法校验失败，忽略"
      fi
    fi
    rm -f "$f"
  done

  # 再试一次 GitHub Contents API（缓存策略与 raw 不同，常能拿到最新）
  if [ -z "$best_ver" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$VERSION" | sort -V | tail -1)" != "$best_ver" ]; then
    f=$(mktemp) || true
    if [ -n "${f:-}" ] && curl -fsSL --connect-timeout 8 --max-time 45 -A "$UA" \
         -H 'Accept: application/vnd.github.raw' \
         -o "$f" "https://api.github.com/repos/hankepeng/tclsnsm/contents/tclsnsm.sh?ref=main&cb=${cb}" 2>/dev/null; then
      sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
      if [ "$sz" -gt 3000 ] && bash -n "$f" 2>/dev/null; then
        v=$(grep -m1 '^VERSION=' "$f" | cut -d'"' -f2)
        case "$v" in ''|*[!0-9.]*) v="0" ;; esac
        say "GitHub API → 版本 v$v（$sz 字节）"
        if [ -z "$best_ver" ] || [ "$(printf '%s\n%s\n' "$best_ver" "$v" | sort -V | tail -1)" = "$v" ]; then
          best_ver=$v; cp "$f" "$tmp"
        fi
      fi
    fi
    [ -n "${f:-}" ] && rm -f "$f"
  fi

  if [ -z "$best_ver" ]; then
    err "所有来源均下载失败（GitHub 与镜像不可达），请稍后重试"
    rm -f "$tmp"; return 1
  fi
  ver=$best_ver
  say ""
  # 比较基准取"已安装的版本"，而不是当前运行的脚本版本（防止用临时脚本执行时误判）
  local cur=$VERSION
  if [ -f "$BIN" ]; then
    local bv; bv=$(grep -m1 '^VERSION=' "$BIN" 2>/dev/null | cut -d'"' -f2)
    case "$bv" in ''|*[!0-9.]*) : ;; *) cur=$bv ;; esac
  fi
  say "已安装版本: v$cur    远端最高版本: v$ver"
  say ""
  if [ "$ver" = "$cur" ]; then
    ok "当前已是最新版本 v$cur"
    rm -f "$tmp"; return 0
  fi
  if [ "$(printf '%s\n%s\n' "$cur" "$ver" | sort -V | tail -1)" = "$cur" ]; then
    warn "已取到的最新远端版本为 v$ver，低于已安装的 v$cur，不做降级"
    say "  说明: 通常不是 bug，而是 GitHub raw 或加速镜像仍在返回旧缓存（各边缘不同步）。"
    say "        新版本发布后一般需要 1~5 分钟才能全部刷新，可稍后重试。"
    rm -f "$tmp"; return 0
  fi
  ok "发现新版本: v$ver（已安装 v$cur）"
  install -m755 "$tmp" "$BIN" || { err "替换失败"; rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  UPGRADED=1
  ensure_shortcut
  ok "升级完成，配置与历史记录均已保留"
  if cron_enabled; then
    install_cron >/dev/null 2>&1 && ok "定时任务已同步刷新"
  fi
}

do_uninstall() {
  need_root || return 1
  printf '%s' "确认卸载(删除脚本/配置/历史)? (y/N) "; read -r a
  [ "$a" = "y" ] || { say "已取消"; return; }
  remove_cron >/dev/null 2>&1
  [ -L "$TCL_BIN" ] && rm -f "$TCL_BIN"
  rm -f "$BIN"; rm -rf "$CONF_DIR" "$LOG_DIR" "$WORK" "$LAST_DIR"
  ok "已卸载"
}

menu() {
  need_curl || { say ""; return 1; }
  local bw=48 pad rpad tdisp tleft tright
  while true; do
    load_conf
    # 框中文字按“显示宽度”居中：中文/全角占 2 列，ASCII 占 1 列，否则边框必然错位。
    # 标题固定部分(腾讯云轻量服务器 网速监控 / 限速检测 + 1 个空格)显示宽 37 列，版本号为 ASCII。
    tdisp=$(( 37 + 1 + ${#VERSION} ))
    tleft=$(( (bw - tdisp) / 2 )); [ "$tleft" -lt 1 ] && tleft=1
    tright=$(( bw - tdisp - tleft )); [ "$tright" -lt 1 ] && tright=1
    pad=$(( (bw - ${#PROJECT_URL}) / 2 )); [ "$pad" -lt 0 ] && pad=0
    rpad=$(( bw - pad - ${#PROJECT_URL} )); [ "$rpad" -lt 0 ] && rpad=0
    printf '\n%s\n' "${C}${B}┌────────────────────────────────────────────────┐${R}"
    printf '%s\n'   "${C}${B}│$(printf '%*s' "$tleft" "")腾讯云轻量服务器 网速监控 / 限速检测 v$VERSION$(printf '%*s' "$tright" "")│${R}"
    printf '%s\n'   "${C}${B}│$(printf '%*s' "$pad" "")${PROJECT_URL}$(printf '%*s' "$rpad" "")│${R}"
    printf '%s\n'   "${C}${B}└────────────────────────────────────────────────┘${R}"
    printf '  %s\n' "位置: $MODE   自动测速: $(cron_enabled && echo "每 ${INTERVAL} 分钟" || echo 关闭)"
    say ""
    say "   1) 一键测速"
    say "   2) 查看历史记录"
    say "   3) 设置自动测速间隔"
    say "   4) 自动测速"
    say "   5) 位置设置"
    say "   6) 节点测试"
    say "   7) 清空历史记录"
    say "   8) 查看当前状态"
    say "   9) 快捷命令tcl"
    say "  10) 脚本更新"
    say "  11) 卸载"
    say "   0) 退出"
    printf '\n请输入选项: '
    read -r c || { say ""; exit 0; }
    case "$c" in
      1) if run_locked 0; then mark_lastrun; fi ;;
      2) printf '查看最近几条? (默认 60): '; read -r n; show_history "${n:-60}" ;;
      3) set_interval ;;
      4) if cron_enabled; then remove_cron; else install_cron; fi ;;
      5) set_mode ;;
      6) node_menu ;;
      7) clear_history ;;
      8) status ;;
      9) toggle_shortcut ;;
      10) do_upgrade
          # 只要“正在运行的版本”与“已安装的版本”不一致，就立即重启到新版本，
          # 否则菜单会继续显示旧进程内存里的旧文案（曾出现升级后菜单没变的错觉）。
          local inst
          inst=$(grep -m1 '^VERSION=' "$BIN" 2>/dev/null | cut -d'"' -f2)
          if [ -x "$BIN" ] && [ -n "$inst" ] && [ "$inst" != "$VERSION" ]; then
            say ""
            ok "重启到 v${inst}（原运行 v${VERSION}）..."
            sleep 1
            exec "$BIN"
          fi ;;
      11) do_uninstall ;;
      0|q|Q) say "再见"; exit 0 ;;
      '') : ;;          # 直接回车：只刷新菜单，不报“无效选项”
      *) err "无效选项" ;;
    esac
  done
}

usage() {
  cat <<EOF
tclsnsm v$VERSION — 腾讯云轻量服务器网速监控 / 限速检测

用法:
  tclsnsm                 进入交互菜单（菜单 1 = 一键测速）
  tcl                     快捷命令（等价 tclsnsm，菜单 9 可关闭）
  tclsnsm test            一键测速一次（下载 + 上传 + 体验 + 节点，写入历史）
  tclsnsm tick            到期判断后测速（cron 每分钟调用）
  tclsnsm diag            限速诊断（内网 / 公网 / 推特 CDN 对比）
  tclsnsm exp             体验实测详版（推特/油管：卡不卡、能看多清晰）
  tclsnsm node            节点测试（中转机/落地机 链路质量，不写入历史）
  tclsnsm agent --peer IP 本机当测速服务端（供对端测你，等价 node-agent.sh）
  tclsnsm agent --uninstall  卸载服务端与防火墙规则
  tclsnsm trace <IP>      打印到目标 IP 的逐跳路径（看回程时在对端跑）
  tclsnsm name <名称>     给本机起名（如 香港节点180），仅用于展示
  tclsnsm history [N]     查看最近 N 条记录（默认 60）
  tclsnsm status          查看配置与定时任务
  tclsnsm enable          开启自动测速
  tclsnsm disable         关闭自动测速
  tclsnsm upgrade         检查并升级到最新版
  tclsnsm install         安装到 /usr/local/bin/tclsnsm
  tclsnsm uninstall       卸载
  tclsnsm --help          显示本帮助

说明:
  · 上传测试已固定开启，无需单独开关
  · 菜单 1 与自动测速的结果都会写入历史记录（同一份文件）

自定义节点（菜单 6）:
  典型拓扑: 国内用户 → 广州中转(relay) → 香港节点(landing) → 推特/其他，
  其中「中转 ↔ 落地」承载全部用户流量，是最重要的一段。
  可以在任意一台机器上添加对端服务器，测量本机到它的延迟与双向吞吐：
    - 中转↔落地：双向 ≥100 Mbps、抖动 ≤5ms、丢包 0% 为达标
    - 延迟探测只需对端端口可连；吞吐测量需在对端准备 iperf3 服务端：
      A. 对端已装 tclsnsm: sudo tclsnsm agent --peer <本机IP> --port 5201
      B. 对端没装: curl -fsSL $NODE_AGENT_URL | bash -s -- --peer <本机IP>
  节点测试结果不写入历史；一键测速会把「节点去向 / 节点回向」两列写入历史，
  并按「用户→中转→落地→境外」给出三段定位，直接指出瓶颈在哪一段。
  节点去向 = 本机→对端（本机发流）；节点回向 = 对端→本机（本机收流）。
  两个方向分别记录，便于发现“一边 160M、另一边 2M”的单向塌陷。
  本机角色(landing/relay)默认按位置推断，可在 /etc/tclsnsm/config 的 ROLE 覆盖。

位置模式:
  境内  公网参照 = max(国内镜像, Cloudflare)；轻度受限阈值 20Mbps
  境外  公网参照 = Cloudflare（回国镜像跨境慢不参与判定）；轻度受限阈值 10Mbps

测速目标:
  腾讯镜像   $T_TX
  国内镜像   $T_CN
  节点       $NODES 中配置的对端（iperf3 端口默认 $NODE_IPERF_PORT）
  Cloudflare $T_OS
  YouTube    $T_GT1 ~ $T_GT4（4 个 Google CDN 目标，分段模拟）
  推特 CDN   $T_FL1 ~ $T_FL4（4 个 Fastly 目标，分段模拟）
  上传       $T_UP

体验型测速（v2.0 起的历史记录值）:
  真实播放是“多连接 + 分段拉流 + 边下边播”，因此不再记录单次峰值，改为：
    · 可持续速率：4 连接并发 × 4 个 2 秒窗口，取中位数
    · 最低窗口  ：同上 4 个窗口里的最低值（决定会不会卡）
    · 起播耗时  ：TTFB 与“首 1MB 耗时”（决定点开等多久）
  历史表“推特”“YouTube”两列现在都是【可持续速率】。
  想看完整指标用菜单 4（tclsnsm exp）。

YouTube 测速说明:
  YouTube 视频地址(googlevideo.com)带签名, 无法直接固定 URL 下载,
  因此改用 Google 官方下载 CDN(dl.google.com) 的 4 个大文件做分段模拟,
  衡量“到 Google 的线路质量”，可近似代表油管视频缓冲能力。
  注意：真实播放可能命中 Google 本地缓存(GGC)，实测偏慢时实际体验可能更好。

推特测速说明:
  目标固定为 fastly.jsdelivr.net（与 video.twimg.com 同属 Fastly 的
  2a04:4e42::/32 anycast 网络，避免 jsDelivr 多 CDN 漂移）。
  4 条连接必须用 4 个不同 URL，否则 Fastly 会合并回源(request collapsing)
  导致合计假性极低。
  单流测量仍保留，仅用于“样本/耗时”两列，判断读数是否可靠。

清晰度换算（按最低窗口优先）:
  ≥20Mbps 4K 流畅 | ≥7Mbps 1080p 流畅 | ≥3.5Mbps 最高720p
  ≥1.8Mbps 最高480p | 更低 会频繁转圈

判定规则:
  腾讯镜像 ≥100Mbps 且 公网 <2Mbps   → 公网被限速
  推特 CDN <5Mbps                    → 到推特CDN很慢(视频会卡)
  公网 <2Mbps                        → 整体低速
  公网 <20Mbps(境内) / <10Mbps(境外) → 轻度受限
  其它                               → 正常

配置文件: $CONF
历史记录: $HIST
时间基准: 北京时间（$REC_TZ，与系统时区无关；可用 REC_TZ=UTC 覆盖）
EOF
}

main() {
  case "${1:-}" in
    ""|menu)          menu ;;
    test)             need_curl || exit 1; if run_locked "${2:-1}"; then mark_lastrun; fi ;;
    tick)             tick ;;
    enable)           load_conf; install_cron ;;
    disable)          load_conf; remove_cron ;;
    diag)             diag ;;
    exp|experience)   exp_report ;;
    node|nodes)       node_menu ;;
    agent)            shift; agent_mode "$@" ;;
    trace)            [ -n "${2:-}" ] || { err "用法: tclsnsm trace <IP>"; exit 1; }
                      route_trace "$2" ;;
    name)             shift; [ -n "${1:-}" ] || { err "用法: tclsnsm name <本机名称>"; exit 1; }
                      load_conf; SELF_NAME="$*"; save_conf
                      ok "本机名称已设为: $SELF_NAME（只影响本机显示，不影响节点表）" ;;
    history)          load_conf; show_history "${2:-60}" ;;
    status)           status ;;
    install|--install) do_install ;;
    upgrade)          do_upgrade; [ "${UPGRADED:-0}" = "1" ] && say "请重新运行: sudo tclsnsm" ;;
    uninstall)        do_uninstall ;;
    -h|--help|help)   usage ;;
    -v|--version)     echo "tclsnsm v$VERSION" ;;
    *)                err "未知参数: $1"; usage; exit 1 ;;
  esac
}

main "$@"
