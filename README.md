# tclsnsm

> 腾讯云轻量应用服务器 网速监控 / 官方限速检测工具
> Tencent Cloud Lighthouse Server Network Speed Monitoring

一条命令搞定：**判断你的轻量服务器是否被腾讯云官方限速**，并把每小时测速结果留档。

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

- 一键测速：腾讯镜像（内网基线）、国内公共镜像、Cloudflare 境外、上传（可选）
- 自动判定是否被官方限速，并给出处置建议
- 可选服务器位置（境内 / 境外），影响判定阈值
- 自动测速：cron 定时，间隔可设 5~1440 分钟，默认 60
- 历史记录：TSV 落盘，菜单内可查看最近 N 条并自动算均值
- 全菜单交互，新手友好；也支持非交互命令（便于 cron / 批量）
- 上传测试不可用时自动跳过，不会污染记录

## 依赖

- Debian 12 / Ubuntu 22.04+ / CentOS 7+
- `bash` 4+、`curl`、`awk`、`cron`

## 安装

```bash
# 方式一：直接下载运行
curl -fsSL https://raw.githubusercontent.com/hankepeng/tclsnsm/main/tclsnsm.sh -o tclsnsm.sh
chmod +x tclsnsm.sh
sudo ./tclsnsm.sh            # 进入菜单
sudo ./tclsnsm.sh install    # 安装成全局命令 /usr/local/bin/tclsnsm

# 方式二：git clone
git clone https://github.com/hankepeng/tclsnsm.git
cd tclsnsm && chmod +x tclsnsm.sh && sudo ./tclsnsm.sh install
```

安装后直接运行：

```bash
sudo tclsnsm
```

## 菜单说明

| 选项 | 作用 |
|---|---|
| 1 | 立即测速（下载） |
| 2 | 立即测速（下载 + 上传） |
| 3 | **限速诊断**（推荐，判断是否被官方限速） |
| 4 | 查看历史记录 |
| 5 | 设置自动测速间隔（默认 60 分钟） |
| 6 | 开启 / 关闭 自动测速 |
| 7 | 设置服务器位置（境内 / 境外） |
| 8 | 开启 / 关闭 上传测试 |
| 9 | 清空历史记录 |
| s | 查看当前状态 |
| u | 卸载 |

## 命令用法

```bash
tclsnsm                # 交互菜单
tclsnsm test           # 静默测速一次（cron 用）
tclsnsm diag           # 限速诊断
tclsnsm history 50     # 查看最近 50 条
tclsnsm status         # 配置与定时任务状态
tclsnsm --help
```

## 判定逻辑

```
腾讯镜像 ≥ 100 Mbps  且  公网(国内镜像/境外) < 2 Mbps   →  公网被限速
腾讯镜像 ≥ 100 Mbps  且  公网在 2~20 Mbps              →  公网轻度受限
公网 ≥ 20 Mbps                                        →  正常
腾讯镜像 < 100 Mbps                                    →  未观察到内网优势（非腾讯云或链路异常）
```

> 内网基线取腾讯自家镜像，是判断“是否 TCL 限速”的关键参照物。

## 记录位置

| 文件 | 内容 |
|---|---|
| `/etc/tclsnsm/config` | 配置（模式、间隔、上传开关） |
| `/var/log/tclsnsm/history.tsv` | 历史测速记录（Tab 分隔） |
| `/var/tmp/tclsnsm/` | 上传测试临时文件 |

历史格式：

```
时间    模式    腾讯镜像(Mbps)    国内镜像(Mbps)    境外(Mbps)    上传(Mbps)    判定
```

## 常见问题

**Q：腾讯镜像很快，但腾讯镜像是不是走内网？**
A：腾讯云香港/境内的机器访问 `mirrors.cloud.tencent.com` 通常走腾讯自有链路，因此它代表“内网能力”，用来和公网对比。

**Q：判定被限速了怎么办？**
A：到腾讯云控制台查看实例的「流量包 / 带宽」页，确认是否超额；超额限速一般在**次月 1 日**自动恢复，也可提交工单确认阈值。

**Q：上传测试为什么经常是 `-`？**
A：上传依赖公共端点（Cloudflare `__up`），失败或超时会记为 `-`，不参与统计。

**Q：会自动一直测吗？**
A：只有开启「自动测速」后才会按间隔跑（cron）。数值越大越省流量，默认 60 分钟。

## 免责

本工具仅做测量与记录，不会修改你的服务器网络配置。请留意测速本身会消耗少量流量。

## License

MIT
