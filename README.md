# tclsnsm

> 腾讯云轻量应用服务器 网速监控 / 官方限速检测工具
> Tencent Cloud Lighthouse Server Network Speed Monitoring

一条命令搞定：**判断你的轻量服务器是否被腾讯云官方限速**，并把每小时测速结果留档。

项目地址：<https://github.com/hankepeng/tclsnsm>

## 为什么需要它

腾讯云轻量的“无限流量”套餐并不是真的不限速。当月流量超过阈值后，官方会**限制公网带宽**（常见降到 1~3 Mbps），但**腾讯内网 / 自有链路不受影响**。

于是会出现这种迷惑现象：

| 目标 | 速度 |
|---|---|
| `mirrors.cloud.tencent.com`（腾讯镜像） | 500 Mbps ✅ |
| Cloudflare（境外公网） | 1 Mbps ❌ |
| 国内其它机器（公网） | 1 Mbps ❌ |

本脚本就是围绕这个特征做判断：**内网快 + 公网慢 = 被限速**。

## 功能

- 一键测速：腾讯镜像（内网基线）、国内公共镜像、**Cloudflare**、**YouTube（Google CDN）**、**推特 CDN（Fastly）**、上传（可选）
- 自动判定是否被官方限速，并给出处置建议
- **单独判定到推特 CDN 的实际下行能力**，预判“刷推/看视频会不会卡”
- 可选服务器位置（境内 / 境外），影响判定阈值
- 自动测速：cron 定时，间隔可设 5~1440 分钟，默认 60
- 历史记录：TSV 落盘，菜单内可查看最近 N 条并自动算均值
- 全菜单交互，新手友好；也支持非交互命令（便于 cron / 批量）
- 目标失败自动重试、HTTP 状态校验、最小字节校验，失败记 `-` 不污染统计

## 为什么用 jsDelivr 测推特

推特的图片/视频由 **Fastly** 分发（`pbs.twimg.com`、`video.twimg.com`），而 `cdn.jsdelivr.net` 同样跑在 Fastly 边缘上。因此：

- 它能在**不依赖具体视频地址**的情况下，稳定测出“本机到 Fastly 的下行能力”；
- 文件大小固定（约 3.4MB），可重复对比；
- 主目标失败会自动切到备用 Fastly 目标（three.js）。

需要注意：jsDelivr 是多 CDN 调度，通常命中 Fastly，但偶尔可能是其它 CDN，此时数值代表“到境外 CDN 的综合能力”。若你有自己托管在 Fastly 的大文件，可用环境变量替换：

```bash
T_FASTLY=https://你的域名/bigfile.bin sudo tclsnsm test
```

## 为什么用 dl.google.com 测 YouTube

YouTube 的视频地址（`*.googlevideo.com`）带时效签名，无法用固定 URL 反复下载，所以改用 Google 官方下载 CDN 测“到 Google 的实际带宽”：

- 主目标：`dl.google.com/dl/android/studio/ide-zips/...`（约 165MB，足够跑满高带宽）
- 备用目标：`dl.google.com/go/go1.21.5.linux-amd64.tar.gz`（约 66MB）

两者与油管共用 Google 的边缘分发网络，可近似代表油管视频的缓冲能力。想换成自己的目标：

```bash
T_YT=https://你的地址/bigfile sudo tclsnsm test
```

## 依赖

- Debian 12 / Ubuntu 22.04+ / CentOS 7+
- `bash` 4+、`curl`、`awk`、`cron`

## 安装（一条命令）

```bash
curl -fsSL https://raw.githubusercontent.com/hankepeng/tclsnsm/main/install.sh | sudo bash
```

国内网络访问 GitHub 慢/失败时，用镜像一键版：

```bash
curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/hankepeng/tclsnsm/main/install.sh | sudo bash
```

执行后会自动下载、安装到 `/usr/local/bin/tclsnsm` 并直接打开菜单。之后随时输入：

```bash
sudo tclsnsm
```

## 菜单说明

| 选项 | 作用 |
|---|---|
| 1 | 立即测速（下载，含推特 CDN） |
| 2 | 立即测速（下载 + 上传） |
| 3 | **限速诊断**（推荐，判断是否被官方限速） |
| 4 | 查看历史记录 |
| 5 | 设置自动测速间隔（默认 60 分钟） |
| 6 | 开启 / 关闭 自动测速 |
| 7 | 设置服务器位置（境内 / 境外） |
| 8 | 开启 / 关闭 上传测试 |
| 9 | 清空历史记录 |
| 10 | 查看当前状态（含上次自动测速时间） |
| 11 | 检查并升级脚本 |
| 12 | 卸载 |

## 命令用法

```bash
tclsnsm                # 交互菜单
tclsnsm test           # 静默测速一次（cron 用）
tclsnsm diag           # 限速诊断
tclsnsm history 50     # 查看最近 50 条
tclsnsm status         # 配置与定时任务状态
tclsnsm enable         # 开启自动测速
tclsnsm disable        # 关闭自动测速
tclsnsm --help
```

## 位置模式（境内 / 境外）

| 模式 | 公网参照 | 轻度受限阈值 | 说明 |
|---|---|---|---|
| **境内** | max(国内镜像, 境外) | 20 Mbps | 国内镜像可作正常参照 |
| **境外** | 仅境外（Cloudflare） | 10 Mbps | 回国镜像本身跨境慢，**不参与限速判定** |

菜单第 7 项切换，模式会写入每条历史记录。**境外服务器务必选“境外”**，否则会被“国内镜像慢”误判成受限。

## 判定逻辑

```
腾讯镜像 ≥ 100 Mbps  且  公网 < 2 Mbps        →  公网被限速(疑似腾讯云超额限速)
推特 CDN < 5 Mbps                            →  到推特CDN很慢(刷推/视频会卡)
公网 < 2 Mbps                                →  整体低速(链路异常)
公网 < 20 Mbps（境内）/ < 10 Mbps（境外）     →  轻度受限
其它                                          →  正常
```

> 内网基线取腾讯自家镜像，是判断“是否被限速”的关键参照物；
> 推特 CDN 取自 Fastly 边缘，用来判断“刷推/看视频”的实际体验。

## 推特测速为什么要下好几轮

`jsDelivr` 上的文件只有 3.4MB，在 300Mbps 链路上 0.1 秒就传完，会被 **TCP 慢启动**严重低估。所以脚本会：

- 连续多轮下载并累加，直到样本时长 ≥ 3 秒（最多 8 轮）；
- 用「总字节 ÷ 总耗时」计算平均速度；
- 把 **样本大小 / 耗时** 一并写进历史，方便判断这次读数是否可靠（例如 `3.31 MB / 4.18 秒` 就比较可信，`0.30 MB / 0.05 秒` 则偏小）。

## 记录位置

| 文件 | 内容 |
|---|---|
| `/etc/tclsnsm/config` | 配置（模式、间隔、上传开关） |
| `/var/log/tclsnsm/history.tsv` | 历史测速记录（Tab 分隔） |
| `/var/tmp/tclsnsm/` | 上传测试临时文件 |

历史格式（11 列；旧版 7 / 8 / 10 列会在启动时自动迁移，缺失项补 `-`）：

```
时间    位置    腾讯镜像    国内镜像    Cloudflare    YouTube    推特(Fastly)    上传    推特样本(MB)    推特耗时(s)    判定
```

> 早期版本的“境外”列其实就是 Cloudflare 测速，v1.3.0 起改名为 `Cloudflare`，避免和其它境外目标混淆。

## 常见问题

**Q：腾讯镜像很快，但腾讯镜像是不是走内网？**
A：腾讯云香港/境内的机器访问 `mirrors.cloud.tencent.com` 通常走腾讯自有链路，因此它代表“内网能力”，用来和公网对比。

**Q：判定被限速了怎么办？**
A：到腾讯云控制台查看实例的「流量包 / 带宽」页，确认是否超额；超额限速一般在**次月 1 日**自动恢复，也可提交工单确认阈值。

**Q：上传测试为什么经常是 `-`？**
A：上传依赖公共端点（Cloudflare `__up`），失败或超时会记为 `-`，不参与统计。

**Q：自动测速会不会误报？**
A：每个目标失败会重试一次；只有 HTTP 200/206 且收满 80KB 才算成功，否则记 `-`。全部失败时判定为“整体低速(链路异常)”，一眼能看出是网络问题而不是限速。

**Q：为什么 cron 写的是“每分钟”而不是“每 N 分钟”？**
A：cron 的分钟字段只能 0~59，写 `*/60` 会被 crontab 直接拒绝（bad minute），这正是旧版本“开启了却一直显示关闭”的原因。现在改为每分钟唤醒一次，由脚本用时间戳判断是否到期，因此 5~1440 分钟的任意间隔都可靠。

**Q：测出来很快，是瞬时值吗？**
A：不是。`speed_download` 是「本次下载总字节 ÷ 总耗时」的平均值。推特那一列还会记录样本大小与耗时，样本越大越可信；想要极限值请用 `iperf3`，tclsnsm 更适合看趋势与限速判定。

**Q：推特那一列是 `-` 是什么意思？**
A：主备两个 Fastly 目标都失败（被墙、DNS 异常或超时）。此时不影响其它列，也不参与均值计算。

**Q：会自动一直测吗？**
A：只有开启「自动测速」后才会按间隔跑（cron）。数值越大越省流量，默认 60 分钟。

## 免责

本工具仅做测量与记录，不会修改你的服务器网络配置。请留意测速本身会消耗少量流量。

## License

MIT
