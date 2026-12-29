# Yeh Bypass Gateway (YehBP)

[English](README.md) | **简体中文**

自用一键旁路由交互式菜单脚本，提供从 DNS 缓存、域名分流、代理接入到远程回家的完整网络方案。

![YehBP 交互式主菜单](assets/images/yehbp-main-menu.jpg)

支持 IPv6，已在群晖 DSM 7.3+、飞牛 fnOS 1.0+、Armbian（Linux 6.1+）上测试通过，并支持 iStoreOS / OpenWrt 后端。

> [!NOTE]
> **iStoreOS / OpenWrt 说明**：使用 `apk`/`opkg`、`procd` 与 `logd`（非 systemd）。支持 Docker 容器安装、macvlan、macvlan bridge 持久化与 Docker 目录迁移；不支持磁盘格式化/挂载、Docker 安装、journald 优化、IPTV（rtp2httpd）及 systemd timer（Dockcheck 改用 OpenWrt `cron`）。

## ✅ 适用场景与前置要求

YehBP 用于在局域网内搭建轻量旁路网关，核心组件为：

- **AdGuardHome**：DNS 缓存与管理入口
- **MosDNS**：域名分流与 FakeIP 解析
- **Mihomo**（或 macOS **Surge**）：代理入口与 FakeIP 流量承载

直连域名返回真实 IP 直接走主路由，仅需代理的域名经旁路转发。DNS 开销极低，RK3566 + 1GB 内存 + 千兆网口即可胜任；若代理流量大、客户端多，可将 Mihomo 部署在更高性能的 x86 主机，或用 macOS Surge 替代。

> [!WARNING]
> **主路由要求**：主路由必须支持静态路由或 LAN RA 路由宣告，否则客户端即使解析到 FakeIP 也无法将流量送达代理入口。已在 Ubiquiti UDM / UCG / UX 系列上测试通过。

## ✨ 核心特性

- 交互式选择网卡、规划 IPv4/IPv6 子网并创建 Docker `macvlan`
- 自动配置宿主机 `macvlan-bridge` 及开机自启（systemd / OpenWrt procd）
- 一键部署与管理常用网络容器及订阅、Dockcheck 镜像更新、Portainer、IPTV（`rtp2httpd`）与 SOCKS5 代理
- 预定义容器 IP：LibreSpeed（`.111`）、AdGuardHome（`.114`）、MosDNS（`.119`）、Mihomo（`.120`）

## ⚙️ 脚本菜单说明

进入菜单前会自动检查基础依赖（iStoreOS / OpenWrt 优先使用 `apk`，其次 `opkg`）；依赖安装失败将退出，请修复软件源后重试。

| 序号 | 功能描述 |
|---|---|
| 0 | 显示菜单 |
| 1 | 显示操作系统信息 |
| 2 | 显示网卡信息 |
| 3 | 显示磁盘信息 |
| 4 | 格式化磁盘并挂载 |
| 6 | 显示 Docker 信息 |
| 7 | 安装/升级 Docker |
| 8 | 创建 macvlan（IPv4 + IPv6） |
| 9 | 删除 macvlan |
| 11 | 安装 LibreSpeed（升级保留配置） |
| 14 | 安装 AdGuardHome（MosDNS / 阿里腾讯 / 自定义上游） |
| 19 | 安装/设置 MosDNS（可选运营商国内优先上游与规则更新） |
| 20 | 安装 Mihomo（`macvlan` / `host`） |
| 21 | 管理 Docker Mihomo 订阅 |
| 22 | 管理原生 Mihomo 订阅（OpenWrt） |
| 25 | 安装 ddns-go |
| 26 | 安装 Lucky |
| 60 | 安装 Portainer Server |
| 61 | 安装 Portainer Agent |
| 62 | 配置 Portainer `AGENT_SECRET` |
| 65 | 安装/设置/删除/升级 Dockcheck |
| 66 | 检查/更新 Docker 镜像 |
| 68 | 恢复/启动 Docker Compose 容器 |
| 69 | 删除 Docker 容器、镜像和 Compose 目录 |
| 70 | 迁移本机 `overlay2` Docker 目录 |
| 71 | 优化 Docker 日志 |
| 72 | 优化 journald 日志 |
| 80 | 安装/设置/删除/升级/重启 IPTV（`rtp2httpd`） |
| 89 | 安装/管理 SOCKS5 代理 |
| 90 | 创建 macvlan bridge |
| 91 | 删除 macvlan bridge |
| 99 / exit / quit / q | 退出脚本 |
| 999 / del / delete / uninstall / remove / rm | 删除 `yehbp` |

## 🚀 快速开始

### 1. 安装与升级

```bash
curl -fsSL https://raw.githubusercontent.com/perryyeh/yehbp/main/install.sh | sudo bash
```

iStoreOS / OpenWrt（默认 `root` 无 `sudo`）：

```sh
curl -fsSL https://raw.githubusercontent.com/perryyeh/yehbp/main/install.sh | bash
```

安装到 `/usr/local/bin/yehbp` 后运行 `sudo yehbp`（OpenWrt 直接运行 `yehbp` 或 `/usr/local/bin/yehbp`）。每次启动会检查是否有新版本，提示 `[y/N]` 确认后自动升级。

### 2. 卸载

运行 `sudo yehbp` 并输入 `999`（或 `uninstall` / `rm`），确认后仅删除 `yehbp` 主程序与代理配置，不会删除已有 Docker 容器、配置目录、macvlan 或系统服务。

### 3. 旁路由搭建步骤

1. **准备存储与 Docker**：确认 Docker 目录（新硬盘可先用菜单 `4` 格式化挂载）；群晖 / 飞牛自带 Docker 可跳过菜单 `7`。群晖建议先开启网卡的 Open vSwitch。
2. **规划 IP 段**：
   - **IPv4**：为 macvlan 预留独立 `/24` 网段。例如将 LAN 放宽为 `10.0.0.0/23`（网关 `10.0.0.1`，DHCP 保持 `10.0.0.2–10.0.0.255`），macvlan 使用相同 Subnet `10.0.0.0/23`、IPRange `10.0.1.0/24`。
   - **IPv6**：创建 macvlan 时可选：`1` 读取网卡 IPv6、`2` 按 IPv4 自动推导 ULA `/64`（默认）、`3` 手动输入、`4` 不启用。
3. **创建 macvlan（菜单 `8`）**：选择宿主机网卡（群晖选 `ovs` 开头网卡）。
4. **安装代理后端（菜单 `20`，可选）**：若无 Surge / OpenWrt，安装 Mihomo（`macvlan` 模式需宿主机支持 `/dev/net/tun`）并配置上游代理。
5. **安装 MosDNS（菜单 `19`）**：上游填 Surge（`198.18.0.2`）或 Mihomo 局域网 IP；可选配置运营商国内优先 DNS（切勿填会回环到 AdGuardHome / MosDNS 的路由器地址）及公共/私人规则自动更新。
6. **安装 AdGuardHome（菜单 `14`）**：默认选 `1` 配合 MosDNS；也可独立使用阿里/腾讯 DNS 或自定义上游（避免回环）。
7. **创建 macvlan bridge（菜单 `90`）**：打通宿主机与 macvlan 容器互通。
8. **配置 FakeIP 路由**：按下方「[FakeIP 旁路与 IPv6 规划](#fakeip-routing)」配置主路由静态路由或 Surge RA。
9. **切换局域网 DNS**：在主路由将局域网 DNS 指向 AdGuardHome IP。

#### 容器网络模式选择（菜单 `20`、`25`、`26`）

| 容器 / 菜单 | 默认模式 | `host` 模式 | `macvlan` 模式 |
|---|---|---|---|
| Mihomo / `20` | `macvlan` | 适合远程回家入站；占用宿主机 `7890/7891/7892/9090` 等端口，免 TUN | 独立 LAN IP/MAC，适合旁路由出站代理 |
| ddns-go / `25` | `host` | 直接获取宿主机双栈 IP；占用 `9876` 端口 | 独立 LAN IP/MAC，适合仅 IPv4 |
| Lucky / `26` | `host` | 支持 IPv4 + IPv6；占用 `16601` 端口 | 独立 LAN IP/MAC，适合仅 IPv4 |

同宿主机运行多个实例时，请指定不同容器/目录名并避免端口冲突。

<a id="fakeip-routing"></a>

### 4. FakeIP 旁路与 IPv6 规划

FakeIP 只是 DNS 返回的目标地址，必须确保路由器、客户端或宿主机将该网段路由到 Surge / Mihomo。验证时请使用当前 DNS 实际返回的 FakeIP。

#### 4.1 默认 ULA 推导规则

| IPv4 网段 | 默认 ULA `/64` |
|---|---|
| `10.A.B.0/24` | `fd00:10:A:B::/64` |
| `172.A.B.0/24` | `fd00:172:A:B::/64` |
| `192.168.B.0/24` | `fd00:192:168:B::/64` |

该规则仅为便于阅读的确定性映射（非 RFC4193 随机 Global ID）；多站点或正式部署请在创建 macvlan 时手动输入规划好的 RFC4193 ULA。

> [!WARNING]
> - 默认按 IPv4 生成容器 MAC（如 `02:*:86`）。
> - 创建 `macvlan-bridge` 出错时请及时回滚，避免流量环路导致失联。
> - 若创建 `macvlan-bridge` 后将 FakeIP 路由指向本机 Mihomo，且 `ddns-go` 使用 `host` 模式，请注释 `ddns-go` 配置中的 `httpinterface`（如 `end0`），以免公网 IPv4 获取异常。

#### 4.2 转发到 macOS Surge

- **Fake IPv4**：在主路由添加静态路由 `198.18.0.0/15` → Surge 所在 Mac 的局域网 IPv4（Fake DNS 为 `198.18.0.2`，VIF 网关 `198.18.0.1`）。
- **Fake IPv6**：Surge 须开启 `ipv6-vif = always`，macOS 须开启 `net.inet6.ip6.forwarding=1`。

| 项目 | 旧版 Surge | Surge 6.8.0+ |
|---|---|---|
| Surge VIF 网关 | `fd00:6152::1` | `2001:2:0:6152::1` |
| Fake DNS IPv6 | `fd00:6152::2` | `2001:2:0:6152::2` |
| 实际 Fake IPv6 池 | `fd00:6152:0:9::/64` | `2001:2:0:6152:0:9::/96` |
| macOS 本机路由 / LAN RIO | `fd00:6152::1/127`、`fd00:6152:0:9::/64` | `2001:2:0:6152::/64` |

> [!WARNING]
> YehBP 当前仅默认适配 **Surge 6.8.0+**（`2001:2:0:6152` 体系）。旧版 Surge 请按上表自行调整；Surge IPv6 链路未验证通畅前，安装 MosDNS 时请勿开启 Fake IPv6。

Fake IPv6 路由二选一：
1. **主路由静态路由**：将 `2001:2:0:6152::/64` 指向 Mac 的 LAN IPv6。在 UniFi 等带状态防火墙的路由器上，需在 `INVALID DROP` 之前添加一条高优先级 IPv6 Allow 规则，放行 LAN → `2001:2:0:6152::/64`（切勿将该前缀配成路由器 LAN 网段）。
2. **macOS 直接宣告 LAN RA（RIO）**：参考 [`assets/surge/`](assets/surge/) 部署 `surge-ipv6-router`、模板 `surge-fake-rtadvd.conf` 与 `local.surge-ipv6-router.plist`（部署前按需设置 `__LAN_ULA_ADDR__`），由 Mac 直接向局域网宣告 Fake IPv6 路由，绕过主路由状态防火墙。

#### 4.3 转发到 Mihomo

在主路由添加两条静态路由：

| 流量 | 路由前缀 | 下一跳 |
|---|---|---|
| Fake IPv4 | `198.18.0.0/15` | Mihomo 局域网 IPv4 |
| Fake IPv6 | `dns.fake-ip-range6`（默认 `2001:2:0:6152:0:9::/96`） | Mihomo 局域网 ULA IPv6 |

如修改过 `dns.fake-ip-range6`，请同步更新主路由静态路由并重建 `macvlan-bridge`。

#### 4.4 macvlan 容器接受 Surge RA 路由

需要通过 Surge RA 访问 Fake IPv6 的 `macvlan` 容器，需在服务级 `networks.macvlan` 中显式启用 RIO 接收：

```yaml
services:
  app:
    networks:
      macvlan:
        ipv4_address: ${ipv4}
        ipv6_address: ${ipv6}
        driver_opts:
          com.docker.network.endpoint.sysctls: net.ipv6.conf.IFNAME.accept_ra_rt_info_max_plen=128
```

重建容器后执行 `ip -6 route get <当前 DNS 返回的 Fake IPv6>`，确认命中 Surge 宣告的下一跳而非默认网关。

### 5. 远程回家方案（IPv4 + IPv6）

> 建议入站协议尽量避免 UDP；下列方案基于 Mihomo 入站，请先安装并配置入站端口。

| 场景 | 公网 IPv4 | 公网 IPv6 | 容器可得 IPv6 | 建议入站方式 |
|---|---|---|---|---|
| 1 | ✅ | ✅ | ✅ | 用菜单 `25` 安装与 Mihomo 共用 IP 的 ddns-go；IPv4 路由器端口转发，IPv6 防火墙放行端口 |
| 2 | ❌ | ✅ | ✅ | ddns-go 更新 IPv6 并放行入站；IPv4 可借助 Lucky 等中继 |
| 3 | ✅ | ❌ | ❌ | 任意 DDNS + 路由器 IPv4 端口转发 |
| 4 | ❌ | ✅ | ❌ | 不推荐直连 IPv6，按场景 5 处理 |
| 5 | ❌ | ❌ | ❌ | 使用 Cloudflare Tunnel、FRP、Tailscale 等中继/组网方案 |

### 6. 其他功能简述

- **Mihomo 订阅管理（菜单 `21` / `22`）**：`21` 管理 YehBP 安装的 Docker/宿主机 Mihomo 订阅（支持定时更新与无重启热重载）；`22` 仅管理 OpenWrt 原生 Mihomo 订阅（有变更才替换并重启，失败自动回滚）。删除订阅均保留当前配置。
- **Portainer `AGENT_SECRET`（菜单 `62`）**：为本机 Compose 部署的 Portainer Server / Agent 生成或配置统一密钥并重建生效。
- **Dockcheck 与镜像更新（菜单 `65` / `66`）**：`65` 安装/配置定时自动更新（默认每日 `05:00`）；`66` 手动检查或更新 Compose / 非 Compose 容器镜像（不使用菜单 `89` 代理）。
- **Compose 恢复与资源清理（菜单 `68` / `69`）**：`68` 从运行中容器或 dockerapps 目录恢复/重建 Compose 项目；`69` 按需删除容器、未被复用的镜像及可安全确认的 Compose 目录（不删数据卷）。
- **IPTV `rtp2httpd`（菜单 `80`）**：将组播转为 HTTP 单播，支持组播直播、FCC 与 RTSP 回放；仅支持带 NetworkManager + systemd 的 Linux/NAS（不支持 OpenWrt）。频道抓取见 [IPTV 频道抓取参考](assets/iptv/README.md)。
- **SOCKS5 代理（菜单 `89`）**：配置无认证 `IP或域名:端口` 代理，用于 YehBP 更新检查、脚本资产下载及公开 Docker Hub 镜像拉取（不用于菜单 `66`）。

## 📦 依赖

| 类型 | 依赖 |
|---|---|
| 基础脚本依赖 | `ipcalc`, `curl`, `jq`, `tar` |
| Docker 功能依赖 | `docker`, `docker compose` |
| 自动更新依赖 | `dockcheck`, `flock`, `python3`, `systemctl`, `regctl` |

## 🧪 开发与测试

- 回归测试：`python3 -m unittest discover -s tests -v`（详见 [`tests/README.md`](tests/README.md)）
- 维护规范与实现细节见 [`AGENTS.md`](AGENTS.md)

## 📚 参考项目

- https://github.com/perryyeh/adguardhome
- https://github.com/perryyeh/mosdns
- https://github.com/IrineSistiana/mosdns
- https://github.com/AdguardTeam/AdGuardHome
- https://github.com/MetaCubeX/mihomo
- https://github.com/mag37/dockcheck
- https://github.com/stackia/rtp2httpd
- https://github.com/pcg562240/pcg-iptv

## 📜 License

MIT License © 2026
