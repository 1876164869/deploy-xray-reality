# deploy-xray-reality

面向 **Ubuntu（amd64 / arm64，systemd）** 的纯 IPv4 **Xray VLESS + TCP + Vision + REALITY** 一键部署脚本：开箱即带**自适应内存宽带 TCP/BBR 内核调优**、**独立非特权沙箱**、**原子化多设备管理**与 **UTC 账期按设备流量统计**。

## 核心特性

- **Xray `v26.12.22` + 官方 SHA-256 校验**：固定版本并校验压缩包哈希；采用最新无警告配置（`network: "raw"`、`target`、`freedom` 原生私网/回环防火墙，无已弃用的 `blackhole` 出站）。
- **全链路纯 IPv4**：仅检测 IPv4 默认网卡、`-4` 下载与 TLS 探测、拒绝 IPv6 字面量、`listen: "0.0.0.0"`、`freedom` 出站 `sockopt.domainStrategy: "ForceIPv4"`、内核 `disable_ipv6=1`。
- **自适应内存宽带内核调优（无需重启即刻生效）**：
  - 按宿主机 `MemTotal` 自动分档设置单连接缓冲与全局 `tcp_mem`：
    - `< 384 MiB`：`16 MB` 缓冲 / `tcp_mem` `48-72-96 MB`
    - `384–899 MiB`：`32 MB` 缓冲 / `tcp_mem` `96-128-192 MB`
    - `≥ 900 MiB`：`32 MB` 缓冲 / `tcp_mem` `256-512-768 MB`
  - 写入 `/etc/modules-load.d/99-xray-bbr.conf` 与 `/etc/sysctl.d/99-xray-reality-tuning.conf`（`bbr` + `fq` + `tcp_slow_start_after_idle=0` + `tcp_mtu_probing=1` + `tcp_notsent_lowat=131072` + keepalive），并立即对 WAN 网卡执行 `tc qdisc replace dev <iface> root fq`；
  - 首次运行自动备份原内核参数至 `/etc/xray-reality/sysctl-backup.env`（重跑不覆盖）。
- **安全与运维体系**：
  - 以非特权系统用户 `xray-reality` 运行，仅授予 `CAP_NET_BIND_SERVICE`，启用 `ProtectSystem=strict`、`ProtectHome=yes`、`PrivateTmp=yes`、`NoNewPrivileges=yes`、`LimitNOFILE=524288`；
  - 每台设备拥有独立 UUID 与独立 `shortId`；账号变更采用临时目录 `gen-*` + `xray run -test` 校验 + 软链接原子切换，失败自动回滚；
  - 内置 `xray-reality-usage`（每分钟通过本地 Stats API 采集写入 SQLite，按 UTC 每月 5 日账期统计各设备流量）、`vnstat`（整机 WAN 统计）与 35 天 `logrotate`；
  - 支持以相同参数幂等重跑，无损保留已有账号、密钥和历史流量。

## 快速部署

在全新 Ubuntu VPS 上执行：

```bash
curl -4 -fsSL https://raw.githubusercontent.com/1876164869/deploy-xray-reality/main/deploy-xray-reality.sh -o deploy-xray-reality.sh
sudo bash deploy-xray-reality.sh <VPS公网IPv4或域名> --port 443 --server-name aws.amazon.com --name router
```

### 参数说明

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `PUBLIC_IP_OR_DOMAIN` | *(必填)* | VPS 公网 IPv4 地址或域名 |
| `--port PORT` | `443` | REALITY 监听端口（`10085` 为统计 API 保留） |
| `--server-name NAME` | `aws.amazon.com` | REALITY 伪装 SNI（需支持 TLS 1.3 + ALPN h2） |
| `--target HOST:PORT` | `<server-name>:443` | REALITY 伪装目标地址 |
| `--name NAME` | `router` | 首个设备名称（仅首次安装生效） |
| `--interface IFACE` | 自动检测 IPv4 默认网卡 | 用于 `tc qdisc fq` 与 `vnstat` 的 WAN 网卡 |
| `--no-sysctl` | *(默认开启调优)* | 跳过内核 TCP/BBR/IPv4-only sysctl 调优 |

## 日常运维

```bash
# 查看所有设备名
sudo xray-reality-user list

# 导出指定设备的 VLESS + REALITY 分享链接
sudo xray-reality-user show router

# 新增 / 吊销设备（不影响其他设备与历史流量）
sudo xray-reality-user add iphone
sudo xray-reality-user delete iphone

# 查看按设备统计流量（本账期 / 按天）
sudo xray-reality-usage cycle
sudo xray-reality-usage daily

# 查看整机网卡流量（UTC）
TZ=UTC vnstat -d
TZ=UTC vnstat -m
```

## 原地升级与内核参数回滚

- **原地升级 Xray**：修改脚本中的 `version` 与对应架构的官方 `SHA-256` 校验值后，用与首次安装相同的参数重新执行即可，已有账号与流量账单自动保留。
- **回滚内核参数**：
```bash
sudo rm -f /etc/sysctl.d/99-xray-reality-tuning.conf /etc/modules-load.d/99-xray-bbr.conf
while IFS='=' read -r k v; do [ -n "$k" ] && sudo sysctl -w "$k=$v"; done < /etc/xray-reality/sysctl-backup.env
```
