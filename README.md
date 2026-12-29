# Yeh Bypass Gateway (YehBP)

**English** | [简体中文](README.zh-CN.md)

An interactive one-click shell menu for deploying a lightweight LAN bypass gateway — covering DNS caching, split-domain routing, proxy ingress, and remote home access.

![YehBP interactive main menu](assets/images/yehbp-main-menu.jpg)

Supports IPv6. Tested on Synology DSM 7.3+, fnOS 1.0+, Armbian (Linux 6.1+), and iStoreOS / OpenWrt.

> [!NOTE]
> **iStoreOS / OpenWrt**: Uses `apk`/`opkg`, `procd`, and `logd` (no systemd). Supports Docker container deployment, `macvlan`, persistent `macvlan-bridge`, and Docker `data_root` migration. Disk formatting/mounting, Docker installation, journald tuning, IPTV (`rtp2httpd`), and systemd timers are unavailable (Dockcheck uses OpenWrt `cron` instead).

## ✅ Use Cases & Prerequisites

YehBP builds a lightweight LAN bypass gateway around three core components:

- **AdGuardHome**: DNS cache and management UI
- **MosDNS**: Split-domain routing and FakeIP resolution
- **Mihomo** (or macOS **Surge**): Proxy backend and FakeIP traffic handler

Direct domains resolve to real IPs and exit via your main router; only proxied domains go through the bypass gateway. DNS load is minimal, so low-power hardware (e.g., RK3566 + 1 GB RAM + GbE) is sufficient. For heavy proxy traffic or many clients, run Mihomo on a faster x86 host or use Surge on macOS.

> [!WARNING]
> **Main router requirement**: Your main router must support static routes or LAN IPv6 RA route advertisements; otherwise FakeIP traffic cannot reach the proxy backend even when DNS resolves properly. Verified on Ubiquiti UDM / UCG / UX series.

## ✨ Highlights

- Interactive NIC selection, IPv4/IPv6 subnet planning, and Docker `macvlan` setup
- Automated host `macvlan-bridge` creation with boot persistence (systemd / OpenWrt procd)
- One-stop management for core network containers, Mihomo subscriptions, Dockcheck image updates, Portainer, IPTV (`rtp2httpd`), and SOCKS5 proxy
- Default container IPs: LibreSpeed (`.111`), AdGuardHome (`.114`), MosDNS (`.119`), Mihomo (`.120`)

## ⚙️ Menu Reference

Basic dependencies are checked before opening the menu (`apk` preferred over `opkg` on iStoreOS / OpenWrt). If dependency installation fails, fix your package sources and retry.

| ID | Description |
|---|---|
| 0 | Show menu |
| 1 | Show OS info |
| 2 | Show network interfaces |
| 3 | Show disk info |
| 4 | Format and mount disk |
| 6 | Show Docker info |
| 7 | Install / upgrade Docker |
| 8 | Create `macvlan` (IPv4 + IPv6) |
| 9 | Delete `macvlan` |
| 11 | Install LibreSpeed (preserves config on upgrade) |
| 14 | Install AdGuardHome (MosDNS / Ali+Tencent / custom upstreams) |
| 19 | Install / configure MosDNS (optional ISP domestic-primary DNS & rule sync) |
| 20 | Install Mihomo (`macvlan` / `host`) |
| 21 | Manage Docker Mihomo subscriptions |
| 22 | Manage native Mihomo subscriptions (OpenWrt) |
| 25 | Install ddns-go |
| 26 | Install Lucky |
| 60 | Install Portainer Server |
| 61 | Install Portainer Agent |
| 62 | Configure Portainer `AGENT_SECRET` |
| 65 | Install / configure / remove / upgrade Dockcheck |
| 66 | Check / update Docker images |
| 68 | Restore / start Docker Compose containers |
| 69 | Remove Docker containers, images, and Compose directories |
| 70 | Migrate local `overlay2` Docker directory |
| 71 | Optimize Docker logs |
| 72 | Optimize journald logs |
| 80 | Install / configure / remove / upgrade / restart IPTV (`rtp2httpd`) |
| 89 | Configure / manage SOCKS5 proxy |
| 90 | Create `macvlan-bridge` |
| 91 | Delete `macvlan-bridge` |
| 99 / exit / quit / q | Exit script |
| 999 / del / delete / uninstall / remove / rm | Uninstall `yehbp` |

## 🚀 Quick Start

### 1. Install & Upgrade

```bash
curl -fsSL https://raw.githubusercontent.com/perryyeh/yehbp/main/install.sh | sudo bash
```

On iStoreOS / OpenWrt (typically `root` without `sudo`):

```sh
curl -fsSL https://raw.githubusercontent.com/perryyeh/yehbp/main/install.sh | bash
```

Installed to `/usr/local/bin/yehbp`. Run `sudo yehbp` (or `yehbp` / `/usr/local/bin/yehbp` on OpenWrt). Each launch checks for newer versions and prompts `[y/N]` before upgrading.

### 2. Uninstall

Run `sudo yehbp` and enter `999` (or `uninstall` / `rm`). After confirmation, only the `yehbp` script and its proxy config are removed; existing Docker containers, config directories, `macvlan` networks, and system services remain untouched.

### 3. Bypass Gateway Setup

1. **Prepare storage & Docker**: Choose your Docker directory (use menu `4` for a new disk); skip menu `7` on Synology / fnOS where Docker is preinstalled. Enable Open vSwitch on Synology first.
2. **Plan IP ranges**:
   - **IPv4**: Reserve a dedicated `/24` for `macvlan`. For example, widen LAN to `10.0.0.0/23` (gateway `10.0.0.1`, DHCP still `10.0.0.2–10.0.0.255`), and configure `macvlan` with Subnet `10.0.0.0/23` and IPRange `10.0.1.0/24`.
   - **IPv6**: When creating `macvlan`, choose `1` detected from interface, `2` auto-derived ULA `/64` from IPv4 (default), `3` manual, or `4` disabled.
3. **Create `macvlan` (menu `8`)**: Select the host NIC (choose an `ovs*` interface on Synology).
4. **Install proxy backend (menu `20`, optional)**: If not using Surge or OpenWrt, install Mihomo (`macvlan` mode requires `/dev/net/tun` on the host) and configure upstream proxies.
5. **Install MosDNS (menu `19`)**: Point upstream to Surge (`198.18.0.2`) or Mihomo's LAN IP. Optionally add ISP DNS as domestic primary (never point to a router that loops back to AdGuardHome / MosDNS) and configure public/private rule updates.
6. **Install AdGuardHome (menu `14`)**: Default option `1` pairs with MosDNS; options `2`/`3` use standalone Ali+Tencent or custom upstreams (avoid DNS loops).
7. **Create `macvlan-bridge` (menu `90`)**: Enables host-to-container communication.
8. **Configure FakeIP routing**: Follow [FakeIP Routing & IPv6 Planning](#fakeip-routing) below for router static routes or Surge RA.
9. **Point LAN DNS**: Set AdGuardHome's IP as the LAN DNS server on your main router.

#### Container Network Modes (Menus `20`, `25`, `26`)

| Container / Menu | Default | `host` Mode | `macvlan` Mode |
|---|---|---|---|
| Mihomo / `20` | `macvlan` | Best for remote home ingress; uses host ports `7890/7891/7892/9090`, no TUN required | Dedicated LAN IP/MAC; best for outbound bypass proxy |
| ddns-go / `25` | `host` | Direct access to host dual-stack IPs; uses port `9876` | Dedicated LAN IP/MAC; suitable for IPv4-only setups |
| Lucky / `26` | `host` | Supports IPv4 + IPv6; uses port `16601` | Dedicated LAN IP/MAC; suitable for IPv4-only setups |

When running multiple instances on the same host, use distinct container/directory names and avoid port conflicts.

<a id="fakeip-routing"></a>

### 4. FakeIP Routing & IPv6 Planning

FakeIP addresses returned by DNS only identify the destination; your router, clients, or host must route that prefix to Surge or Mihomo. Always test against the live FakeIP currently returned by DNS.

#### 4.1 Default ULA Mapping

| IPv4 Network | Default ULA `/64` |
|---|---|
| `10.A.B.0/24` | `fd00:10:A:B::/64` |
| `172.A.B.0/24` | `fd00:172:A:B::/64` |
| `192.168.B.0/24` | `fd00:192:168:B::/64` |

This is a readable deterministic mapping, not a random RFC4193 Global ID. For multi-site or production networks, enter your own RFC4193 ULA manually when creating `macvlan`.

> [!WARNING]
> - Container MAC addresses are derived from IPv4 by default (e.g., `02:*:86`).
> - If `macvlan-bridge` setup fails, roll back immediately to prevent routing loops and loss of host access.
> - If FakeIP routes point to a local Mihomo instance after creating `macvlan-bridge` and `ddns-go` runs in `host` mode, comment out `httpinterface` (e.g., `end0`) in `ddns-go`'s config so public IPv4 detection works properly.

#### 4.2 Forwarding to macOS Surge

- **Fake IPv4**: Add a static route on your main router for `198.18.0.0/15` → Surge Mac's LAN IPv4 (Fake DNS `198.18.0.2`, VIF gateway `198.18.0.1`).
- **Fake IPv6**: Enable `ipv6-vif = always` in Surge and `net.inet6.ip6.forwarding=1` on macOS.

| Item | Legacy Surge | Surge 6.8.0+ |
|---|---|---|
| Surge VIF gateway | `fd00:6152::1` | `2001:2:0:6152::1` |
| Fake DNS IPv6 | `fd00:6152::2` | `2001:2:0:6152::2` |
| Fake IPv6 pool | `fd00:6152:0:9::/64` | `2001:2:0:6152:0:9::/96` |
| macOS host route / LAN RIO | `fd00:6152::1/127`, `fd00:6152:0:9::/64` | `2001:2:0:6152::/64` |

> [!WARNING]
> YehBP currently targets **Surge 6.8.0+** (`2001:2:0:6152`). Legacy Surge users must adjust VIF/RIO/Fake-IPv6 prefixes per the table above. Do not enable Fake IPv6 in MosDNS until the Surge IPv6 path is verified.

Choose one IPv6 routing method:
1. **Main router static route**: Route `2001:2:0:6152::/64` to the Mac's LAN IPv6. On stateful firewalls like UniFi, add a high-priority IPv6 Allow rule for LAN → `2001:2:0:6152::/64` before `INVALID DROP` (do not assign this prefix to a router LAN interface).
2. **macOS LAN RA (RIO)**: Deploy the sanitized reference helper in [`assets/surge/`](assets/surge/) (`surge-ipv6-router`, `surge-fake-rtadvd.conf`, and `local.surge-ipv6-router.plist`, optionally setting `__LAN_ULA_ADDR__`) so macOS advertises the Fake IPv6 route directly to LAN clients, bypassing the main router's stateful firewall.

#### 4.3 Forwarding to Mihomo

Add two static routes on your main router:

| Traffic | Prefix | Next Hop |
|---|---|---|
| Fake IPv4 | `198.18.0.0/15` | Mihomo LAN IPv4 |
| Fake IPv6 | `dns.fake-ip-range6` (default `2001:2:0:6152:0:9::/96`) | Mihomo LAN ULA IPv6 |

If you change `dns.fake-ip-range6`, update your router static route and recreate `macvlan-bridge`.

#### 4.4 Accepting Surge RA in `macvlan` Containers

For `macvlan` containers that need Fake IPv6 via Surge RA, enable RIO acceptance on the service's `macvlan` network endpoint:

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

After recreating the container, verify with `ip -6 route get <live Fake IPv6>` that it matches Surge's advertised next hop rather than the default gateway.

### 5. Remote Home Access (IPv4 + IPv6)

> Avoid UDP for inbound protocols where possible. These setups rely on Mihomo inbound listeners configured beforehand.

| Case | Public IPv4 | Public IPv6 | Container IPv6 | Recommended Setup |
|---|---|---|---|---|
| 1 | ✅ | ✅ | ✅ | Install ddns-go (menu `25`) sharing Mihomo's IP; port-forward IPv4 and allow IPv6 inbound on the router |
| 2 | ❌ | ✅ | ✅ | Use ddns-go for IPv6 + router IPv6 inbound rule; use a relay (e.g., Lucky) for IPv4 |
| 3 | ✅ | ❌ | ❌ | Any DDNS + router IPv4 port forwarding |
| 4 | ❌ | ✅ | ❌ | Direct IPv6 not recommended; treat as Case 5 |
| 5 | ❌ | ❌ | ❌ | Use a relay/tunnel (Cloudflare Tunnel, FRP, Tailscale, etc.) |

### 6. Additional Features

- **Mihomo Subscriptions (menus `21` / `22`)**: `21` manages YehBP-installed Docker/host Mihomo instances (scheduled updates + hot reload without container restart); `22` manages OpenWrt native Mihomo only (updates and restarts only on diff, rolls back on error). Removing a subscription keeps the active config.
- **Portainer `AGENT_SECRET` (menu `62`)**: Generate or set a shared secret for local Compose Portainer Server / Agent deployments and recreate the container.
- **Dockcheck & Image Updates (menus `65` / `66`)**: `65` installs/schedules daily checks (default `05:00`); `66` manually checks or updates Compose and non-Compose images (does not use menu `89` proxy).
- **Compose Recovery & Cleanup (menus `68` / `69`)**: `68` restores/recreates Compose stacks from running containers or dockerapps directories; `69` removes containers, unused images, and verified Compose directories (never deletes Docker volumes).
- **IPTV `rtp2httpd` (menu `80`)**: Converts multicast IPTV to HTTP unicast with live TV, FCC, and RTSP playback. Requires NetworkManager + systemd (unsupported on OpenWrt). See [IPTV playlist guide](assets/iptv/README.md).
- **SOCKS5 Proxy (menu `89`)**: Configures an unauthenticated `host:port` proxy for YehBP version checks, asset downloads, and public Docker Hub image pulls (excluded from menu `66`).

## 📦 Dependencies

| Category | Packages |
|---|---|
| Core script | `ipcalc`, `curl`, `jq`, `tar` |
| Docker features | `docker`, `docker compose` |
| Auto-updates | `dockcheck`, `flock`, `python3`, `systemctl`, `regctl` |

## 🧪 Development & Testing

- Run regression tests: `python3 -m unittest discover -s tests -v` (see [`tests/README.md`](tests/README.md))
- Maintenance rules & implementation contracts: [`AGENTS.md`](AGENTS.md)

## 📚 References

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
