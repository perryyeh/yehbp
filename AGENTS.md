# YehBP maintenance notes

## Core Repository Rules

- Keep the README install command as a simple pipe: `curl -fsSL <install.sh> | sudo bash` (no process substitution or extra parameters).
- Versioning (format & `VERSION == APP_VERSION` sync, README numeric menu sync across both `README.md` and `README.zh-CN.md`, and shell/Python syntax checks are enforced by `.github/workflows/ci.yml` and `tests/test_repository_consistency.py`):
  - Bump both `VERSION` and `APP_VERSION` only when a change affects YehBP behavior (including mixed changes); doc/comment/test-only edits (including `AGENTS.md` and READMEs) do not bump.
  - Use local date `YYYY.MM.DD.NN`: increment `.NN` if already today, otherwise reset to `.01`.
  - When adding, removing, renumbering, renaming, reordering, or changing a user-facing menu item, update the menu tables in both `README.md` and `README.zh-CN.md` in the same change.
- Put larger helper scripts/templates under `assets/<feature>/` and download/render them from `install.sh` instead of embedding large heredocs.
- Public repository: keep private homelab deployment differences, live IPs/paths, node-specific state, and operational notes in Obsidian, never here. Stale Obsidian/Hermes notes must not override repo-local code/docs for public behavior.
- Verify repo-only changes locally (`python3 -m unittest discover -s tests`); do not use `n350`, `r76s`, or other remote hosts for testing unless explicitly requested.
- Read `assets/iptv/AGENTS.md` before changing `assets/iptv/`; do not duplicate it here.

## Behavioral & Implementation Contracts

### Install, Self-Upgrade & Dependencies
- Main binary path is `/usr/local/bin/yehbp`. On hosts (e.g., OpenWrt derivatives) whose root `PATH` omits `/usr/local/bin`, create `/usr/bin/yehbp -> /usr/local/bin/yehbp` only when `/usr/bin` is in `PATH` and `/usr/bin/yehbp` does not already exist.
- Self-upgrade checks `VERSION` first, ignores remote versions not strictly greater than the local version, runs syntax checks after downloading, and overwrites `/usr/local/bin/yehbp` without creating `.bak-*` files.
- Uninstall (`999`) removes `/usr/local/bin/yehbp`, `/usr/bin/yehbp` only when it resolves to `/usr/local/bin/yehbp`, `/usr/local/bin/yehbpproxy.conf`, and legacy `/usr/local/bin/yehbp.bak-*`; it must not touch containers, config dirs, macvlan, or systemd units.
- On Debian/Debian-based NAS hosts where unrelated broken packages block APT, after standard install fails, fall back to downloading and verifying the official standalone `jq` binary and downloading/installing only the standalone `ipcalc` `.deb`; never run `apt --fix-broken install`.

### Docker, Storage, Logs & Lifecycle
- Docker app installers use replacement semantics: if the target app directory already exists under dockerapps, move/replace it consistently with other installers; do not silently merge or preserve state unless requested.
- Menu `7` (Docker install/upgrade): print only local storage mode and Docker Root Dir after completion. Do not rewrite `daemon.json` or pin Docker 28 when containerd image store is active; keep single confirmation for existing-host upgrades.
- Menu `68` (Restore/start Compose): prompt for force-recreate when project containers are already running; `m` lists only one level under dockerapps. Never build images or remove orphan containers.
- Menu `69` (Delete containers/images/dirs): preserve images still referenced by other containers and list those containers; never delete host directories when the Compose dir cannot be safely verified; never delete Docker volumes.
- Menu `70` (Migrate Docker dir): migrate only verified local `overlay2` directories. Abort before stopping Docker, copying, or backing up if containerd image store, unrecognized storage, query failure, unreachable daemon, or remote Docker context is detected.
- Menu `71` (Docker log optimization): merge only log driver, max-size, and max-file while preserving all other keys; abort if `daemon.json` is corrupt, has duplicate keys, or is not a regular file. After restart, only list containers confirmed to mount the old `docker.sock` without auto-restarting them.

### Network, macvlan, ULA & FakeIP
- Auto ULA mode derives `fd00:<oct1>:<oct2>:<oct3>::/64` (decimal text labels, not RFC4193 random Global ID) and suggests IPv6 `IPRange` as `<ula_prefix>:<ipv4_range_3rd_octet>:0/112` (including for IPv4 `/25` or narrower) to keep `::<3rd>:<4th>` static container addresses compatible. Manual IPv6 `IPRange` always takes precedence.
- macvlan IPv6 option `1` (interface-detected) falls back to checking the physical parent when a VLAN sub-interface lacks full IPv6 info.
- `macvlan-bridge` uses the last usable address of the macvlan IPv4 `IPRange` and the last address of the Docker IPv6 `IPRange`, and writes the host bridge route for that IPv6 `IPRange`. If Mihomo is detected, offer to add a host-only FakeIP route (optimizes host access only, does not replace LAN/macvlan routes).
- Current Fake-IPv6 code targets Surge 6.8.0+ (`2001:2:0:6152::/64`, pool `2001:2:0:6152:0:9::/96`). `assets/surge/surge-ipv6-router` polls macOS `scutil` `ServiceOrder` every 5s to pick the first physical non-VPN/bridge service with an IPv4 Router (never rely on Surge's hijacked default route), generates `surge-fake-rtadvd.conf`, and migrates the optional `__LAN_ULA_ADDR__` alias on interface switch.

### MosDNS, AdGuardHome, Mihomo & Subscriptions
- Menu `19` (MosDNS): `19 → 1` offers `0` configure later (both auto-updaters disabled) or `1` configure now (targets the newly installed container). `19 → 2` selects an existing container for the same flow: public rules (`0` off / `1` daily v2ray-rules) and private rules (`0` off / `1` local log stats & merge / `2` daily YehBP private rules; `1` and `2` are mutually exclusive; Enter preserves current setting). Restart container only when log level or log file changes (mode `1` writes `/dev/shm/mosdns.log`, modes `0`/`2` remove it).
- MosDNS ISP domestic-primary upstream: template includes `192.0.2.1` placeholder and two domestic groups. When enabled, replace placeholder with user-supplied IPv4/IPv6 (space-separated), set fallback threshold to 25 ms, and switch domestic entry (plain UDP, parallel query with Ali/Tencent fallback, not 3-way race; normal answers including `NXDOMAIN` do not trigger fallback). When disabled, keep placeholder unused.
- Menu `14` (AdGuardHome): option `1` pairs with MosDNS; options `2` (Ali `223.5.5.5` + Tencent `119.29.29.29` UDP) and `3` (custom space-separated IP/IP:port/DoH/DoT) skip MosDNS prompt and replace only `upstream_dns`, leaving fallback/bootstrap/mode/cache intact.
- Menu `20` (Mihomo): `host` upstream template does not map `/dev/net/tun` (`tun.enable: false`). `macvlan` template keeps `tun.enable: true`; if host lacks `/dev/net/tun`, strip only the device mapping from generated `compose.yaml` without altering `config.yaml`, and keep both new container and stopped old backup on start failure. Always fetch `external-ui-url` (`.tar.gz`), verify archive structure and `index.html`, and atomically replace `external-ui` before starting; abort on failure.
- Menu `21` (Docker/host YehBP Mihomo subscriptions): supports template-adapted or raw subscription, reloads Mihomo on update without restarting the container; deleting removes auto-update while preserving current config.
- Menu `22` (OpenWrt native Mihomo subscriptions): validates downloaded config, replaces and restarts only when content changes, rolls back on failure; deleting removes subscription/state without modifying config or restarting.

### Dockcheck, Portainer, IPTV & SOCKS5
- Dockcheck (menus `65` & `66`):
  - Keep the separate manual image-check/update action (`66`) alongside status/install/delete/component upgrade (`65`); do not reintroduce Watchtower menu entries.
  - Install Dockcheck directly from `https://raw.githubusercontent.com/mag37/dockcheck/main/dockcheck.sh` (no vendored fallback).
  - Install missing system packages only during install/setup (`65`), aborting without overwriting existing config on failure; status checks and menu `66` must not install packages.
  - Manual image-check/update (`66`) locates the install via systemd `ExecStart` on systemd hosts, or executable `_auto_update/docker-auto-update.sh` under discovered dockerapps directories on OpenWrt (prompt when multiple exist). Menu `66` does not use the menu `89` SOCKS5 proxy.
  - The auto-update wrapper must resolve config relative to its own directory, not hardcoded paths.
- Menu `62` (Portainer `AGENT_SECRET`): supports YehBP-recognized local Compose deployments only; recreates the selected container and rolls back prior config on failure.
- Menu `80` (IPTV / `rtp2httpd`): requires NetworkManager + systemd (unsupported on OpenWrt). Both new installs and edits explicitly set `ipv4.ignore-auto-dns=yes` and `ipv6.ignore-auto-dns=yes` on the owned IPTV connection without changing IP methods or rebuilding existing networks.
- Menu `89` (SOCKS5 proxy): unauthenticated `host:port` used for YehBP update checks, feature downloads, and public Docker Hub app image downloads (not menu `66`/Dockcheck). Fail closed if proxy is configured but `curl` is missing; never silently fall back to direct connection.
