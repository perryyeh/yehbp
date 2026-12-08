#!/bin/bash

APP_NAME="yehbp"
APP_TITLE="Yeh Bypass Gateway"
APP_VERSION="2026.12.08.02"
REPO_URL="https://github.com/perryyeh/yehbp"
RAW_GITHUB_BASE="https://raw.githubusercontent.com/perryyeh/yehbp/main"
RAW_INSTALL_URL="${RAW_GITHUB_BASE}/install.sh"
RAW_VERSION_URL="${RAW_GITHUB_BASE}/VERSION"
YEHBP_ASSET_REF="${YEHBP_ASSET_REF:-main}"
RAW_ASSET_BASE="${RAW_ASSET_BASE:-https://raw.githubusercontent.com/perryyeh/yehbp/${YEHBP_ASSET_REF}}"
DOCKCHECK_URL="https://raw.githubusercontent.com/mag37/dockcheck/main/dockcheck.sh"
INSTALL_BIN="/usr/local/bin/${APP_NAME}"
COMMAND_SHIM="/usr/bin/${APP_NAME}"
SOCKS5_PROXY_CONFIG="$(dirname "$INSTALL_BIN")/${APP_NAME}proxy.conf"
PLATFORM=""
YEHBP_LOADED_MODULES=""

yehbp_script_dir() {
    local src="${BASH_SOURCE[0]:-$0}"
    [ -f "$src" ] || return 1
    (CDPATH= cd -P -- "$(dirname -- "$src")" 2>/dev/null && pwd -P)
}

YEHBP_SCRIPT_DIR="$(yehbp_script_dir 2>/dev/null || true)"

# iStoreOS/OpenWrt runs scripts as root and does not ship sudo. Preserve existing
# sudo-based calls for Debian/NAS systems while making them direct root calls here.
if [ "${EUID:-$(id -u)}" -eq 0 ] && ! command -v sudo >/dev/null 2>&1; then
    sudo() { "$@"; }
fi

detect_platform() {
    if [ -r /etc/openwrt_release ] || [ -r /etc/openwrt_version ]; then
        PLATFORM="openwrt"
    elif command -v apt-get >/dev/null 2>&1; then
        PLATFORM="debian"
    elif [ -x /opt/bin/opkg ]; then
        PLATFORM="entware"
    else
        PLATFORM="unknown"
    fi
}

is_openwrt() {
    [ "$PLATFORM" = "openwrt" ]
}

detect_platform

# 配置文件仅接受一个无认证 SOCKS5 端点：host:port、IPv4:port，或
# socks5://host:port。使用 socks5h 让代理端解析下载域名。
normalize_socks5_proxy() {
    local value="$1" endpoint host port a b c d

    value="$(printf '%s' "$value" | tr -d '\r')"
    [[ "$value" != *$'\n'* ]] || return 1
    [ -n "$value" ] && [[ "$value" != *[[:space:]]* ]] || return 1
    case "$value" in
        socks5://*) endpoint="${value#socks5://}" ;;
        socks5h://*) endpoint="${value#socks5h://}" ;;
        *://*) return 1 ;;
        *) endpoint="$value" ;;
    esac

    [[ "$endpoint" =~ ^([^:]+):([0-9]+)$ ]] || return 1
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
    ((10#$port >= 1 && 10#$port <= 65535)) || return 1

    if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        IFS=. read -r a b c d <<< "$host"
        ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255)) || return 1
    elif [[ "$host" =~ ^([[:alnum:]]([[:alnum:]-]{0,61}[[:alnum:]])?\.)*[[:alnum:]]([[:alnum:]-]{0,61}[[:alnum:]])?$ ]]; then
        :
    else
        return 1
    fi

    printf 'socks5h://%s:%s\n' "$host" "$port"
}

configured_socks5_proxy() {
    [ -r "$SOCKS5_PROXY_CONFIG" ] || return 1
    normalize_socks5_proxy "$(<"$SOCKS5_PROXY_CONFIG")"
}

yehbp_curl() {
    local proxy
    proxy="$(configured_socks5_proxy)" || {
        command curl "$@"
        return
    }
    command curl --proxy "$proxy" "$@"
}

require_curl_for_configured_proxy() {
    if configured_socks5_proxy >/dev/null && ! command -v curl >/dev/null 2>&1; then
        echo "❌ 已配置 SOCKS5 代理，但未找到 curl；为避免绕过代理，已取消下载。"
        return 1
    fi
}

# Docker daemon does not inherit the script's SOCKS5 setting. Fetch public
# Docker Hub layers with curl, verify digests, then import with docker load.
yehbp_prefetch_image() {
    local image="$1" proxy staging platform
    proxy="$(configured_socks5_proxy)" || return 0
    if ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        echo "❌ 镜像代理下载需要系统已有的 python3 和 curl；未改走直连。"
        return 1
    fi
    platform="$(docker info --format '{{.OSType}}/{{.Architecture}}' 2>/dev/null)" || return 1
    case "$platform" in
        linux/x86_64) platform=linux/amd64 ;;
        linux/aarch64) platform=linux/arm64 ;;
        linux/armv7l) platform=linux/arm/v7 ;;
        linux/armv6l) platform=linux/arm/v6 ;;
        linux/*) ;;
        *) echo "❌ 不支持的 Docker 平台：$platform"; return 1 ;;
    esac
    staging="$(mktemp -d "${2:-$(pwd)}/.yehbp-image.XXXXXX")" || return 1
    (
        trap 'rm -rf -- "$staging"' EXIT
        yehbp_curl --connect-timeout 10 --max-time 60 -fsSL \
            "${RAW_ASSET_BASE}/assets/docker-image-proxy/pull.py" -o "$staging/pull.py" || return 1
        if declare -F yehbp_verify_asset_sha256 >/dev/null 2>&1; then
            yehbp_verify_asset_sha256 "assets/docker-image-proxy/pull.py" "$staging/pull.py" || return 1
        fi
        echo "⬇️ 经 SOCKS5 下载镜像：$image ($platform)"
        python3 "$staging/pull.py" "$proxy" "$image" "$staging/image.tar" "$platform" || return 1
        docker image load -i "$staging/image.tar" || return 1
        docker image inspect "$image" >/dev/null 2>&1 || {
            echo "❌ 镜像导入后无法验证：$image"
            return 1
        }
    ) || { echo "❌ 镜像代理下载失败，未改走直连：$image"; return 1; }
}

yehbp_prefetch_compose_images() {
    local image images
    configured_socks5_proxy >/dev/null || return 0
    yehbp_require_compose_pull_never "$@" || return 1
    # Run from the Compose project directory; pass the exact project/file flags.
    images="$("$@" config --images)" || {
        echo "❌ 无法从 Compose 配置读取镜像；已取消安装以避免直连。"
        return 1
    }
    while IFS= read -r image; do
        [ -n "$image" ] || continue
        yehbp_prefetch_image "$image" || return 1
    done <<< "$images"
}

yehbp_require_compose_pull_never() {
    local -a cmd=("$@")
    # The caller passes Compose project/file flags; use the command itself
    # to detect support, without relying on the installed Compose version.
    "${cmd[@]}" up --help 2>/dev/null | grep -q -- '--pull' || {
        echo "❌ 当前 Compose 不支持 up --pull never；无法保证镜像不直连。"
        return 1
    }
}

yehbp_compose_up() {
    if configured_socks5_proxy >/dev/null; then
        "$@" --pull never --no-build
    else
        "$@"
    fi
}

manage_socks5_proxy() {
    local current input normalized ans

    current="$(configured_socks5_proxy 2>/dev/null || true)"
    echo "📡 安装/管理 SOCKS5 代理"
    echo "配置文件：${SOCKS5_PROXY_CONFIG}"
    if [ -n "$current" ]; then
        echo "当前代理：$current"
    elif [ -e "$SOCKS5_PROXY_CONFIG" ]; then
        echo "当前文件内容无法识别为有效的 IP/域名+端口，将不使用代理。"
    else
        echo "当前未配置代理。"
    fi
    echo "1）添加/替换 SOCKS5 代理"
    echo "2）删除 SOCKS5 代理"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " ans
    case "$ans" in
        1)
            read -r -p "请输入 SOCKS5 地址（例如 127.0.0.1:1080 或 socks5://proxy.example:1080）: " input
            normalized="$(normalize_socks5_proxy "$input" 2>/dev/null || true)"
            if [ -z "$normalized" ]; then
                echo "❌ 地址无效；仅支持无认证的 IP/域名+端口，端口范围为 1-65535。"
                return 1
            fi
            printf '%s\n' "$input" > "$SOCKS5_PROXY_CONFIG" || return 1
            echo "✅ 已保存 SOCKS5 代理：$normalized"
            ;;
        2)
            if [ -e "$SOCKS5_PROXY_CONFIG" ]; then
                rm -f "$SOCKS5_PROXY_CONFIG" || return 1
                echo "✅ 已删除 SOCKS5 代理配置。"
            else
                echo "ℹ️ 未找到 SOCKS5 代理配置。"
            fi
            ;;
        0|"") ;;
        *) echo "❌ 无效选项。"; return 1 ;;
    esac
}

download_yehbp_script() {
    local dst="$1"
    local url="${RAW_INSTALL_URL}?cache_bust=$(date +%s)"

    echo "ℹ️ 下载超时限制 60s，超时则本次不更新。"

    if ! require_curl_for_configured_proxy; then
        return 1
    elif command -v curl >/dev/null 2>&1; then
        yehbp_curl --connect-timeout 10 --max-time 60 -fsSL "$url" -o "$dst" || {
            echo "❌ 下载失败，本次不更新。"
            return 1
        }
    elif command -v wget >/dev/null 2>&1; then
        wget --timeout=60 -qO "$dst" "$url" || {
            echo "❌ 下载失败，本次不更新。"
            return 1
        }
    else
        echo "❌ 未找到 curl 或 wget，无法下载安装脚本。"
        return 1
    fi

    bash -n "$dst" || {
        echo "❌ 下载的新脚本语法检查失败，已取消。"
        return 1
    }
}

yehbp_local_asset_path() {
    local rel="$1"
    if [ -n "${YEHBP_ASSET_DIR:-}" ] && [ -f "${YEHBP_ASSET_DIR%/}/${rel}" ]; then
        printf '%s\n' "${YEHBP_ASSET_DIR%/}/${rel}"
        return 0
    fi
    if [ -n "${YEHBP_SCRIPT_DIR:-}" ] && [ -f "${YEHBP_SCRIPT_DIR%/}/${rel}" ]; then
        printf '%s\n' "${YEHBP_SCRIPT_DIR%/}/${rel}"
        return 0
    fi
    return 1
}

download_yehbp_asset() {
    local src="$1"
    local dst="$2"
    local url="${RAW_ASSET_BASE}/${src}"

    mkdir -p "$(dirname "$dst")" || return 1
    require_curl_for_configured_proxy || return 1
    yehbp_curl --retry 3 --retry-delay 1 --connect-timeout 10 --max-time 30 -fsSL "$url" -o "$dst" || {
        rm -f "$dst"
        echo "❌ 下载失败（30s 超时或网络错误）：$src；请重试。"
        return 1
    }
}

yehbp_sha256_file() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print tolower($1)}'
    else
        return 1
    fi
}

yehbp_expected_asset_sha256() {
    case "$1" in
        assets/system/ops.sh) printf '%s\n' "8c06f8b6e8308b64e78fcc64f9f63a3b7ab7aac52f7186b7887d3a9a961a5eae" ;;
        assets/macvlan/manage.sh) printf '%s\n' "9c3d02adfe56305dd95b73beca551778d0cbe48916579aa499f3433300b4ce19" ;;
        assets/docker-apps/installers.sh) printf '%s\n' "7267e3fec7b213b26fe327d0d9986ab16bacf0a486d66775d10231af5da8557d" ;;
        assets/portainer/manage.sh) printf '%s\n' "6d6ebfcd2621cd3fba60f70bf413da9669416a56aaf76c105ff190b4b0e0d316" ;;
        assets/docker-auto-update/manage.sh) printf '%s\n' "e07350fd090c63deba8869587214aa0e33c204be677d7dcb020862cc7f8e0064" ;;
        assets/docker-ops/manage.sh) printf '%s\n' "24f264e49dc19bced3441e6b65ad902e1403d0979b104e4abd41575dd29713c4" ;;
        assets/mosdns/schedule.sh) printf '%s\n' "f9fd884eb53a43de4514690d6653402e78334aa246d7faeec84b55c2b1e998d8" ;;
        assets/mosdns/isp-upstream.sh) printf '%s\n' "c9e49271f43822722a8e718329f6ad5df7efb1f211501efa5bf0f1b1fe1147ea" ;;
        assets/iptv/rtp2httpd.sh) printf '%s\n' "ec2baa0d00be6099b79f8da30c0e8400af4c33bd53f5cad65f3530186e96b4f6" ;;
        assets/mihomo/subscription.sh) printf '%s\n' "06acfec3258fbe941f5a031c2e8329ed5bce16a7d4a530350e22e92248ad4047" ;;
        assets/mihomo/native-subscription.sh) printf '%s\n' "01a9b0cbf8977148dfac68ffb02f416e19e511fc3c30436f0224582ab46701b2" ;;
        assets/docker-image-proxy/pull.py) printf '%s\n' "25379117c1b90de3a3321167c0fcfc03ab44984aa2e55e9efd9d4f6037d95d63" ;;
        *) return 1 ;;
    esac
}

yehbp_verify_asset_sha256() {
    local rel="$1" file="$2" expected actual
    # 显式覆盖非默认 YEHBP_ASSET_REF（如测试分支/提交）时跳过固定清单校验。
    if [ "${YEHBP_ASSET_REF:-main}" != "main" ]; then
        return 0
    fi
    expected="$(yehbp_expected_asset_sha256 "$rel")" || return 0
    actual="$(yehbp_sha256_file "$file")" || {
        echo "❌ 缺少 sha256sum / shasum，无法校验远程脚本完整性：$rel" >&2
        return 1
    }
    if [ "$actual" != "$expected" ]; then
        echo "❌ 远程脚本 SHA-256 校验失败：$rel（期望 $expected，实际 $actual）" >&2
        return 1
    fi
}

# 优先加载本地仓库对应 assets 文件（开发/测试无网络依赖）；
# 独立安装为 /usr/local/bin/yehbp 时自动通过 RAW_ASSET_BASE 下载并做完整性和语法校验。
yehbp_load_asset() {
    local rel="$1" label="${2:-$1}" local_path asset rc
    if local_path="$(yehbp_local_asset_path "$rel")"; then
        if ! bash -n "$local_path"; then
            echo "❌ ${label} 语法检查失败：$local_path"
            return 1
        fi
        # shellcheck disable=SC1090
        . "$local_path"
        return $?
    fi
    asset="$(mktemp "${TMPDIR:-/tmp}/yehbp-asset.XXXXXX")" || return 1
    if ! download_yehbp_asset "$rel" "$asset"; then
        echo "❌ ${label} 下载失败。"
        rm -f "$asset"
        return 1
    fi
    if declare -F yehbp_verify_asset_sha256 >/dev/null 2>&1; then
        if ! yehbp_verify_asset_sha256 "$rel" "$asset"; then
            rm -f "$asset"
            return 1
        fi
    fi
    if ! bash -n "$asset"; then
        echo "❌ ${label} 语法检查失败。"
        rm -f "$asset"
        return 1
    fi
    # shellcheck disable=SC1090
    . "$asset"
    rc=$?
    rm -f "$asset"
    return "$rc"
}

yehbp_load_module() {
    local rel="$1" label="${2:-$1}"
    case " ${YEHBP_LOADED_MODULES:-} " in
        *" ${rel} "*) return 0 ;;
    esac
    yehbp_load_asset "$rel" "$label" || return 1
    YEHBP_LOADED_MODULES="${YEHBP_LOADED_MODULES:+${YEHBP_LOADED_MODULES} }${rel}"
}

render_template_file() {
    local src="$1"
    local dst="$2"
    local root_dir="$3"
    local base_dir="$4"
    local log_dir="$5"
    local auto_prune="$6"
    local delay_days="$7"
    local timer_calendar="$8"

    python3 - "$src" "$dst" "$root_dir" "$base_dir" "$log_dir" "$auto_prune" "$delay_days" "$timer_calendar" <<'PY'
import sys
from pathlib import Path
src, dst, root_dir, base_dir, log_dir, auto_prune, delay_days, timer_calendar = sys.argv[1:]
s = Path(src).read_text()
s = s.replace('__ROOT_DIR__', root_dir)
s = s.replace('__BASE_DIR__', base_dir)
s = s.replace('__LOG_DIR__', log_dir)
s = s.replace('__AUTO_PRUNE__', auto_prune)
s = s.replace('__DELAY_DAYS__', delay_days)
s = s.replace('__TIMER_CALENDAR__', timer_calendar)
Path(dst).write_text(s)
PY
}

fetch_remote_yehbp_version() {
    local url="${RAW_VERSION_URL}?cache_bust=$(date +%s)"

    if ! require_curl_for_configured_proxy; then
        return 1
    elif command -v curl >/dev/null 2>&1; then
        yehbp_curl --connect-timeout 10 --max-time 10 -fsSL "$url" 2>/dev/null | tr -d '[:space:]'
    elif command -v wget >/dev/null 2>&1; then
        wget --timeout=10 -qO- "$url" 2>/dev/null | tr -d '[:space:]'
    else
        return 1
    fi
}

read_yehbp_script_version() {
    local script="$1"

    [ -r "$script" ] || return 1
    sed -nE 's/^APP_VERSION="([^"[:space:]]+)".*/\1/p' "$script" | head -n1
}

version_gt() {
    # Return 0 if $1 is strictly greater than $2 for versions like YYYY.MM.DD.NN.
    local a="$1" b="$2" i ai bi
    local IFS=.
    local -a av bv
    read -r -a av <<< "$a"
    read -r -a bv <<< "$b"

    for i in 0 1 2 3; do
        ai="${av[$i]:-0}"
        bi="${bv[$i]:-0}"
        ai="${ai//[^0-9]/}"
        bi="${bi//[^0-9]/}"
        ai="${ai:-0}"
        bi="${bi:-0}"
        if (( 10#$ai > 10#$bi )); then
            return 0
        fi
        if (( 10#$ai < 10#$bi )); then
            return 1
        fi
    done
    return 1
}

read_dockcheck_version() {
    local script="$1"

    [ -r "$script" ] || return 1
    sed -nE 's/^VERSION="([^"[:space:]]+)".*/\1/p' "$script" | head -n1
}

fetch_remote_dockcheck_version() {
    # VERSION is at the top of the upstream script. Fetch only that prefix for
    # the check; download the complete script only after a newer version exists.
    require_curl_for_configured_proxy || return 1
    yehbp_curl --connect-timeout 10 --max-time 60 -fsSL --range 0-1023 "$DOCKCHECK_URL" 2>/dev/null | \
        sed -nE 's/^VERSION="([^"[:space:]]+)".*/\1/p' | head -n1
}

dockcheck_version_gt() {
    # Return 0 only when $1 is a strictly newer dotted numeric version than $2.
    # Dockcheck versions are currently formatted like v0.8.3.
    local a="${1#v}" b="${2#v}" i ai bi max
    local IFS=.
    local -a av bv

    read -r -a av <<< "$a"
    read -r -a bv <<< "$b"
    max=${#av[@]}
    [ ${#bv[@]} -gt "$max" ] && max=${#bv[@]}

    for ((i = 0; i < max; i++)); do
        ai="${av[$i]:-0}"
        bi="${bv[$i]:-0}"
        [[ "$ai" =~ ^[0-9]+$ && "$bi" =~ ^[0-9]+$ ]] || return 1
        if ((10#$ai > 10#$bi)); then
            return 0
        fi
        if ((10#$ai < 10#$bi)); then
            return 1
        fi
    done
    return 1
}

path_has_dir() {
    case ":${PATH:-}:" in
        *":$1:"*) return 0 ;;
        *) return 1 ;;
    esac
}

ensure_yehbp_command_shim() {
    local install_dir shim_dir shim_target
    install_dir="$(dirname "$INSTALL_BIN")"
    shim_dir="$(dirname "$COMMAND_SHIM")"

    # /usr/local/bin is the conventional install location. Some OpenWrt-based
    # firmware images omit it from root's PATH but include /usr/bin instead.
    path_has_dir "$install_dir" && return 0
    if ! path_has_dir "$shim_dir"; then
        echo "⚠️ 当前 PATH 不含 ${install_dir}，且 ${shim_dir} 也不在 PATH；请使用 ${INSTALL_BIN} 运行。"
        return 0
    fi

    if [ -e "$COMMAND_SHIM" ] || [ -L "$COMMAND_SHIM" ]; then
        shim_target="$(readlink "$COMMAND_SHIM" 2>/dev/null || true)"
        if [ "$shim_target" = "$INSTALL_BIN" ]; then
            return 0
        fi
        echo "⚠️ 当前 PATH 不含 ${install_dir}，但 ${COMMAND_SHIM} 已存在；未覆盖它。请使用 ${INSTALL_BIN} 运行。"
        return 0
    fi

    ln -s "$INSTALL_BIN" "$COMMAND_SHIM" || return 1
    echo "ℹ️ 当前 PATH 不含 ${install_dir}，已创建兼容命令：${COMMAND_SHIM} -> ${INSTALL_BIN}"
}

remove_yehbp_command_shim() {
    local shim_target
    [ -L "$COMMAND_SHIM" ] || return 0
    shim_target="$(readlink "$COMMAND_SHIM" 2>/dev/null || true)"
    [ "$shim_target" = "$INSTALL_BIN" ] || return 0
    rm -f "$COMMAND_SHIM" || return 1
    echo "✅ 已删除兼容命令：${COMMAND_SHIM}"
}

# Existing installations can be upgraded by an older script that predates the
# compatibility shim. Repair that case as soon as the newly installed command
# is started, without creating a dangling link during a first failed install.
if [ -x "$INSTALL_BIN" ]; then
    ensure_yehbp_command_shim || echo "⚠️ 未能创建 ${COMMAND_SHIM}；请使用 ${INSTALL_BIN} 运行。"
fi

install_yehbp_from_file() {
    local src="$1"
    local backup_mode="${2:-no-backup}"
    local backup=""

    mkdir -p "$(dirname "$INSTALL_BIN")" || return 1

    if [ -f "$INSTALL_BIN" ]; then
        if [ "$backup_mode" = "backup" ]; then
            backup="${INSTALL_BIN}.bak-$(date +%Y%m%d-%H%M%S)"
            cp -a "$INSTALL_BIN" "$backup" || return 1
            echo "🧩 已备份当前版本：$backup"
        else
            echo "ℹ️ 覆盖当前版本，不创建备份。"
        fi
    fi

    if command -v install >/dev/null 2>&1; then
        install -m 0755 "$src" "$INSTALL_BIN" || return 1
    else
        cp "$src" "$INSTALL_BIN" || return 1
        chmod 0755 "$INSTALL_BIN" || return 1
    fi

    ensure_yehbp_command_shim
}

install_yehbp_cli() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 安装 ${APP_NAME} 需要 root 权限，请使用 sudo。"
        return 1
    fi

    local tmp
    tmp="$(mktemp /tmp/${APP_NAME}.install.XXXXXX)" || return 1
    trap 'rm -f "$tmp"' RETURN

    echo "⬇️ 正在安装 ${APP_TITLE} 到 ${INSTALL_BIN} ..."
    download_yehbp_script "$tmp" || return 1
    install_yehbp_from_file "$tmp" || return 1

    echo "✅ 安装完成：${INSTALL_BIN}"
    echo "👉 以后直接运行：${APP_NAME}"
    echo "👉 每次运行会自动检查新版本；确认后才会升级。"
}

update_yehbp_cli() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 升级 ${APP_NAME} 需要 root 权限，请使用 sudo。"
        return 1
    fi

    local tmp
    tmp="$(mktemp /tmp/${APP_NAME}.update.XXXXXX)" || return 1
    trap 'rm -f "$tmp"' RETURN

    echo "⬆️ 正在升级 ${APP_TITLE} ..."
    download_yehbp_script "$tmp" || return 1

    [ ! -f "$INSTALL_BIN" ] && echo "ℹ️ 未检测到 ${INSTALL_BIN}，将执行首次安装。"
    install_yehbp_from_file "$tmp" no-backup || return 1
    echo "✅ 升级完成：${INSTALL_BIN}"
}

uninstall_yehbp_cli() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 删除 ${APP_NAME} 需要 root 权限，请使用 sudo。"
        return 1
    fi

    local ans

    echo "⚠️ 将删除 ${INSTALL_BIN}。"
    echo "ℹ️ 这只会删除 ${APP_NAME} 命令、其兼容软链接和历史备份 ${INSTALL_BIN}.bak-*，不会删除已安装的 Docker 容器、配置目录、macvlan、systemd 服务等。"
    read -r -p "确认删除？[y/N]: " ans
    if [[ ! "$ans" =~ ^[Yy]$ ]]; then
        echo "ℹ️ 已取消删除。"
        return 0
    fi

    if [ -e "$INSTALL_BIN" ]; then
        rm -f "$INSTALL_BIN" || return 1
        echo "✅ 已删除：${INSTALL_BIN}"
    else
        echo "ℹ️ 未找到：${INSTALL_BIN}"
    fi

    remove_yehbp_command_shim || return 1

    if compgen -G "${INSTALL_BIN}.bak-*" >/dev/null; then
        rm -f ${INSTALL_BIN}.bak-* || return 1
        echo "✅ 已删除旧备份：${INSTALL_BIN}.bak-*"
    fi

    if [ -e "$SOCKS5_PROXY_CONFIG" ]; then
        rm -f "$SOCKS5_PROXY_CONFIG" || return 1
        echo "✅ 已删除 SOCKS5 代理配置：${SOCKS5_PROXY_CONFIG}"
    fi
}

check_yehbp_update() {
    local tmp remote_version downloaded_version ans

    echo "🔎 正在检测新版本（最多等待 10 秒；检测失败则下次再试）…"
    remote_version="$(fetch_remote_yehbp_version)"
    if [ -z "$remote_version" ]; then
        echo "⚠️ 无法识别远程版本，继续使用当前版本：${APP_VERSION}"
        return 0
    fi

    if [ "$remote_version" = "$APP_VERSION" ]; then
        return 0
    fi

    if ! version_gt "$remote_version" "$APP_VERSION"; then
        echo "ℹ️ 远程版本不高于当前版本，跳过升级：${APP_VERSION} <- ${remote_version}"
        return 0
    fi

    echo "⬆️ 检测到 ${APP_TITLE} 新版本：${APP_VERSION} -> ${remote_version}"
    read -r -p "是否现在升级？[y/N]: " ans
    if [[ "$ans" =~ ^[Yy]$ ]]; then
        if [ "${EUID:-$(id -u)}" -ne 0 ]; then
            echo "❌ 升级需要 root 权限，请使用 sudo ${APP_NAME} 后重试。"
            return 0
        fi

        tmp="$(mktemp /tmp/${APP_NAME}.update.XXXXXX)" || {
            echo "❌ 无法创建临时文件，继续使用当前版本。"
            return 0
        }
        trap 'rm -f "$tmp"' RETURN

        download_yehbp_script "$tmp" || {
            echo "❌ 下载新版脚本失败，继续使用当前版本。"
            return 0
        }
        downloaded_version="$(read_yehbp_script_version "$tmp")"
        if [ "$downloaded_version" != "$remote_version" ]; then
            echo "❌ 下载脚本版本与远端 VERSION 不一致（期望 ${remote_version}，实际 ${downloaded_version:-无法识别}）；已取消升级，请稍后重试。"
            return 0
        fi
        install_yehbp_from_file "$tmp" no-backup || {
            echo "❌ 升级失败，继续使用当前版本。"
            return 0
        }
        rm -f "$tmp"
        echo "✅ 已升级到 ${remote_version}。请重新运行 ${APP_NAME}。"
        exit 0
    fi

    echo "ℹ️ 已跳过升级，继续使用当前版本：${APP_VERSION}"
}

case "${1:-}" in
    install|--install)
        install_yehbp_cli
        install_rc=$?
        # Drain only when Bash itself is reading the script from stdin.
        case "$(basename "$0")" in
            bash|sh|-bash|-sh) [ -t 0 ] || cat >/dev/null 2>&1 ;;
        esac
        exit "$install_rc"
        ;;
    "")
        # curl ... | sudo bash：脚本从 stdin 进入时默认执行安装。
        # 已安装后的 yehbp 无参数运行仍进入菜单。
        if [ ! -t 0 ]; then
            case "$(basename "$0")" in
                bash|sh|-bash|-sh)
                    install_yehbp_cli
                    install_rc=$?
                    # Consume remaining script input so curl does not get SIGPIPE.
                    cat >/dev/null 2>&1
                    exit "$install_rc"
                    ;;
            esac
        fi
        ;;
    update|--update)
        update_yehbp_cli
        exit $?
        ;;
    uninstall|--uninstall|delete|--delete|del|--del|remove|--remove|rm|--rm)
        uninstall_yehbp_cli
        exit $?
        ;;
esac

check_yehbp_update

# ========== 环境准备 ==========

JQ_VERSION="1.8.2"

install_jq_standalone() {
    # NAS vendor APT states can be blocked by an unrelated incomplete package.
    # jq publishes verified standalone Linux binaries, so use one only after
    # the normal package-manager path failed.
    local arch asset expected tmp base

    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) echo "❌ jq 后备安装不支持 CPU 架构：$(uname -m)"; return 1 ;;
    esac
    asset="jq-linux-${arch}"
    base="https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}"
    tmp="$(mktemp /tmp/yehbp-jq.XXXXXX)" || return 1

    echo "🔄 APT 安装 jq 失败，尝试官方独立 jq ${JQ_VERSION}…"
    if ! require_curl_for_configured_proxy; then
        rm -f "$tmp"
        return 1
    elif command -v curl >/dev/null 2>&1; then
        yehbp_curl -fsSL "$base/$asset" -o "$tmp" || { rm -f "$tmp"; return 1; }
        expected="$(yehbp_curl -fsSL "$base/sha256sum.txt" | awk -v f="$asset" '$2 == f {print $1}')"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$tmp" "$base/$asset" || { rm -f "$tmp"; return 1; }
        expected="$(wget -qO- "$base/sha256sum.txt" | awk -v f="$asset" '$2 == f {print $1}')"
    else
        echo "❌ 未找到 curl 或 wget，无法下载 jq 后备文件。"
        rm -f "$tmp"
        return 1
    fi

    if [ -z "$expected" ] || ! printf '%s  %s\n' "$expected" "$tmp" | sha256sum -c - >/dev/null 2>&1; then
        echo "❌ 官方 jq 文件校验失败，已取消安装。"
        rm -f "$tmp"
        return 1
    fi
    install -m 0755 "$tmp" /usr/local/bin/jq || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    if command -v jq >/dev/null 2>&1 && jq --version >/dev/null 2>&1; then
        echo "✅ 已安装官方独立 jq：$(jq --version)"
        return 0
    fi
    echo "❌ jq 后备安装后仍无法运行。"
    return 1
}

install_ipcalc_deb_fallback() {
    local tmp package
    command -v apt-get >/dev/null 2>&1 && command -v dpkg >/dev/null 2>&1 || return 1
    tmp="$(mktemp -d /tmp/yehbp-ipcalc.XXXXXX)" || return 1

    echo "🔄 APT 安装 ipcalc 失败，尝试仅下载并安装 ipcalc 包…"
    (
        cd "$tmp" || exit 1
        apt-get download ipcalc
    ) || { rm -rf "$tmp"; return 1; }
    package="$(printf '%s\n' "$tmp"/ipcalc_*.deb)"
    [ -f "$package" ] || { rm -rf "$tmp"; return 1; }
    dpkg -i "$package"
    local rc=$?
    rm -rf "$tmp"
    [ "$rc" -eq 0 ] && command -v ipcalc >/dev/null 2>&1
}

openwrt_package_manager() {
    if command -v apk >/dev/null 2>&1; then
        printf '%s\n' apk
    elif command -v opkg >/dev/null 2>&1; then
        printf '%s\n' opkg
    else
        echo "❌ 未找到 apk 或 opkg，无法安装 OpenWrt 依赖。" >&2
        return 1
    fi
}

install_openwrt_packages() {
    local package_manager
    package_manager="$(openwrt_package_manager)" || return 1
    "$package_manager" update || return $?
    if [ "$package_manager" = apk ]; then
        apk add "$@"
    else
        opkg install "$@"
    fi
}

install_dependencies() {
    echo "🔧 检查并安装基础依赖（自动适配系统：${PLATFORM}）..."

    local dep rc
    local -a deps=(ipcalc curl jq tar)
    local -a to_install=()
    for dep in "${deps[@]}"; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            to_install+=("$dep")
        else
            echo "✅ $dep 已安装"
        fi
    done
    [ ${#to_install[@]} -eq 0 ] && return 0

    if is_openwrt; then
        # OpenWrt ships /bin/ipcalc.sh, which is not CLI-compatible here.
        to_install=()
        for dep in curl jq tar; do
            command -v "$dep" >/dev/null 2>&1 || to_install+=("$dep")
        done
        [ ${#to_install[@]} -eq 0 ] && return 0
        echo "⬇️ 正在安装缺少的依赖: ${to_install[*]}"
        install_openwrt_packages "${to_install[@]}"
        return $?
    fi

    if command -v apt-get >/dev/null 2>&1; then
        echo "⬇️ 正在安装缺少的依赖: ${to_install[*]}"
        apt-get update && apt-get install -y "${to_install[@]}"
        rc=$?
        [ "$rc" -eq 0 ] && return 0

        echo "⚠️ APT 未能完成基础依赖安装；将仅为可独立安装的 jq/ipcalc 尝试后备方式。"
        if ! command -v jq >/dev/null 2>&1 && [[ " ${to_install[*]} " == *" jq "* ]]; then
            install_jq_standalone || true
        fi
        if ! command -v ipcalc >/dev/null 2>&1 && [[ " ${to_install[*]} " == *" ipcalc "* ]]; then
            install_ipcalc_deb_fallback || true
        fi

        local -a remaining=()
        for dep in "${deps[@]}"; do
            command -v "$dep" >/dev/null 2>&1 || remaining+=("$dep")
        done
        if [ ${#remaining[@]} -eq 0 ]; then
            echo "✅ 基础依赖安装完成。"
            return 0
        fi
        echo "❌ 仍缺少依赖：${remaining[*]}"
        return "$rc"
    fi

    if [ -x /opt/bin/opkg ]; then
        export PATH=/opt/bin:$PATH
        echo "⬇️ 正在安装缺少的依赖: ${to_install[*]}"
        /opt/bin/opkg update && /opt/bin/opkg install "${to_install[@]}"
        return $?
    fi

    echo "❌ 未识别的系统，无法自动安装依赖"
    echo "👉 请手动安装：${to_install[*]}"
    return 1
}

install_python3() {
    local feature="${1:-此功能}"
    command -v python3 >/dev/null 2>&1 && return 0

    echo "⬇️ ${feature} 需要 python3，正在安装…"
    if is_openwrt; then
        install_openwrt_packages python3 || return $?
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get update && apt-get install -y python3 || return $?
    elif [ -x /opt/bin/opkg ]; then
        export PATH=/opt/bin:$PATH
        /opt/bin/opkg update && /opt/bin/opkg install python3 || return $?
    else
        echo "❌ 未识别的系统，无法自动安装 python3。"
        return 1
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        echo "❌ python3 安装后仍未找到。"
        return 1
    fi
    echo "✅ python3 已安装：$(python3 --version 2>&1)"
}

install_python3_for_dockcheck() {
    install_python3 "Dockcheck"
}

openwrt_dockcheck_xargs_compatible() {
    command -v xargs >/dev/null 2>&1 && printf '%s\n' test | xargs -P 1 -I{} true >/dev/null 2>&1
}

install_openwrt_dockcheck_dependencies() {
    local dep package_manager
    local -a packages=()

    is_openwrt || return 0
    package_manager="$(openwrt_package_manager)" || package_manager=""

    command -v bash >/dev/null 2>&1 || packages+=(bash)
    command -v flock >/dev/null 2>&1 || packages+=(flock)
    if ! openwrt_dockcheck_xargs_compatible; then
        if [ "$package_manager" = apk ]; then
            packages+=(findutils-xargs)
        else
            packages+=(findutils)
        fi
    fi
    [ ${#packages[@]} -eq 0 ] && return 0
    if [ -z "$package_manager" ]; then
        echo "❌ 未找到 apk 或 opkg，无法安装 Dockcheck 缺失依赖：${packages[*]}"
        return 1
    fi

    echo "⬇️ OpenWrt Dockcheck 需要安装（${package_manager}）：${packages[*]}"
    install_openwrt_packages "${packages[@]}" || return 1
    for dep in bash flock; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            echo "❌ ${dep} 安装后仍未找到。"
            return 1
        fi
    done
    if ! openwrt_dockcheck_xargs_compatible; then
        echo "❌ findutils 安装后，xargs 仍不支持 Dockcheck 所需的 -P 和 -I 选项。"
        return 1
    fi
}

echo "⚠️ 请以 root 权限运行 ${APP_TITLE}"

# ========== 主菜单 ==========

function show_menu() {
    clear
    echo "============================"
    echo "${APP_TITLE}"
    echo "版本：${APP_VERSION}"
    echo "平台：${PLATFORM}"
    echo "本脚本提供以下功能："
    echo "----------------------------"
    echo "0）显示菜单"
    echo "1）显示操作系统信息"
    echo "2）显示网卡信息"
    echo "3）显示磁盘信息"
    echo "4）格式化磁盘并挂载"
    echo "6）显示docker信息"
    echo "7）安装/升级docker"
    echo "8）创建macvlan（包括ipv4+ipv6）"
    echo "9）删除macvlan"
    echo "11）安装librespeed"
    echo "14）安装adguardhome"
    echo "19）安装/设置 mosdns"
    echo "20）安装mihomo"
    echo "21）管理 Docker Mihomo 订阅"
    echo "22）管理原生 Mihomo 订阅"
    echo "25）安装ddns-go"
    echo "26）安装lucky"
    echo "60）安装 Portainer Server（管理服务器）"
    echo "61）安装 Portainer Agent（受管节点）"
    echo "62）配置 Portainer AGENT_SECRET"
    echo "65）安装/设置/删除/升级 Dockcheck"
    echo "66）检查/更新docker镜像"
    echo "68）恢复/启动 Docker Compose 容器"
    echo "69）删除 Docker 容器、镜像和 Compose 目录"
    echo "70）迁移 Docker 目录"
    if ! is_openwrt; then
        echo "71）优化 Docker 日志"
        echo "72）优化 journald 日志"
    fi
    echo "80）安装/删除/升级 IPTV（rtp2httpd）"
    echo "89）安装/管理 SOCKS5 代理"
    echo "90）创建macvlan bridge"
    echo "91）删除macvlan bridge"
    echo "99）退出（也可输入 exit / quit / q）"
    echo "999）删除 ${APP_NAME}（也可输入 del / delete / uninstall / remove / rm）"
    echo "============================"
}

# ========== 工具函数 ==========

# 全局保存用户选择的 macvlan 网络名
SELECTED_MACVLAN=""

# 部分 OpenWrt 的 Bash 仍是 3.2；优先使用较新 Bash 的内建能力，
# 仅在缺少时使用兼容 fallback。
bash_supports_mapfile() {
    type mapfile >/dev/null 2>&1
}

bash_supports_associative_arrays() {
    [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]
}

list_macvlan_networks() {
    local net
    MACVLAN_NETWORKS=()
    if bash_supports_mapfile; then
        mapfile -t MACVLAN_NETWORKS < <(docker network ls --format '{{.Name}}' | grep '^macvlan' || true)
    else
        while IFS= read -r net; do
            [ -n "$net" ] && MACVLAN_NETWORKS+=("$net")
        done < <(docker network ls --format '{{.Name}}' | grep '^macvlan' || true)
    fi
}

macvlan_networks_for_parent() {
    local wanted_parent="$1" net parent result=""
    while IFS= read -r net; do
        parent="$(docker network inspect "$net" -f '{{.Options.parent}}' 2>/dev/null)"
        [ "$parent" = "$wanted_parent" ] && result="${result}${net} "
    done < <(docker network ls --filter driver=macvlan --format '{{.Name}}')
    printf '%s' "$result"
}

macvlan_parent_in_use() {
    # 0: referenced; 1: confirmed unused; 2: unknown (never delete).
    local wanted_parent="$1" net parent networks
    networks="$(docker network ls --filter driver=macvlan --format '{{.Name}}' 2>/dev/null)" || return 2
    while IFS= read -r net; do
        [ -n "$net" ] || continue
        parent="$(docker network inspect "$net" -f '{{.Options.parent}}' 2>/dev/null)" || return 2
        [ -n "$parent" ] && [ "$parent" != '<no value>' ] || return 2
        [ "$parent" = "$wanted_parent" ] && return 0
    done <<< "$networks"
    return 1
}

# 显示一个 macvlan 网络的关键地址范围；供所有 macvlan 选择菜单复用。
show_macvlan_network_summary() {
    local index="$1" net="$2" network_info
    local parent subnet4 iprange4 subnet6 iprange6

    network_info="$(docker network inspect "$net" 2>/dev/null)" || {
        echo "  ${index}）${net}（无法读取网络配置）"
        return 1
    }

    parent="$(echo "$network_info" | jq -r '.[0].Options.parent // "未设置"')"
    subnet4="$(echo "$network_info" | jq -r '.[0].IPAM.Config[]? | select((.Subnet // "") | contains(":") | not) | .Subnet // empty' | head -n1)"
    iprange4="$(echo "$network_info" | jq -r '.[0].IPAM.Config[]? | select((.Subnet // "") | contains(":") | not) | .IPRange // empty' | head -n1)"
    subnet6="$(echo "$network_info" | jq -r '.[0].IPAM.Config[]? | select((.Subnet // "") | contains(":")) | .Subnet // empty' | head -n1)"
    iprange6="$(echo "$network_info" | jq -r '.[0].IPAM.Config[]? | select((.Subnet // "") | contains(":")) | .IPRange // empty' | head -n1)"

    [ -n "$subnet4" ] || subnet4="未配置"
    [ -n "$iprange4" ] || iprange4="未设置（使用 Subnet）"
    echo "  ${index}）${net}  [parent: ${parent}]"
    echo "      IPv4 Subnet: ${subnet4}  IPRange: ${iprange4}"
    if [ -n "$subnet6" ]; then
        [ -n "$iprange6" ] || iprange6="未设置（使用 Subnet）"
        echo "      IPv6 Subnet: ${subnet6}  IPRange: ${iprange6}"
    fi
}

# 选择 macvlan；所有容器安装和 macvlan bridge 配置共用。
select_macvlan_or_exit() {
    list_macvlan_networks
    local macvlan_networks=("${MACVLAN_NETWORKS[@]}")
    if [ ${#macvlan_networks[@]} -eq 0 ]; then
        echo "❌ 未发现任何以 macvlan 开头的 Docker 网络，请先创建 macvlan 网络。"
        return 1
    fi

    echo "可用的 macvlan 网络："
    for i in "${!macvlan_networks[@]}"; do
        show_macvlan_network_summary "$((i + 1))" "${macvlan_networks[$i]}"
    done
    echo "  0）返回"

    read -r -p "请输入要操作的序号: " choice
    if [ -z "$choice" ]; then
        echo "✅ 已取消操作。"
        return 2
    fi
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#macvlan_networks[@]}" ]; then
        echo "ℹ️ 已取消操作。"
        return 2
    fi

    SELECTED_MACVLAN="${macvlan_networks[$((choice - 1))]}"
    echo "📡 选中的 macvlan 网络: $SELECTED_MACVLAN"
    return 0
}

# 计算IP地址对应MAC地址
ip_to_mac() {
  # IPv4 -> MAC: 02:<ip1hex>:<ip2hex>:<ip3hex>:<ip4hex>:86
  # 例：10.0.10.254 -> 02:0a:00:0a:fe:86
  local ip1 ip2 ip3 ip4 extra
  IFS='.' read -r ip1 ip2 ip3 ip4 extra <<< "$1"

  # 基本校验（避免空/非数字/多余段）
  if [ -n "$extra" ] || [[ ! "$ip1" =~ ^[0-9]+$ || ! "$ip2" =~ ^[0-9]+$ || ! "$ip3" =~ ^[0-9]+$ || ! "$ip4" =~ ^[0-9]+$ ]]; then
    echo ""
    return 1
  fi
  if (( 10#$ip1 < 0 || 10#$ip1 > 255 || 10#$ip2 < 0 || 10#$ip2 > 255 || 10#$ip3 < 0 || 10#$ip3 > 255 || 10#$ip4 < 0 || 10#$ip4 > 255 )); then
    echo ""
    return 1
  fi

  printf '02:%02x:%02x:%02x:%02x:86\n' "$((10#$ip1))" "$((10#$ip2))" "$((10#$ip3))" "$((10#$ip4))"
}

# 将 IPv4 前三个 octet 映射为确定性的 Docker ULA /64 前缀。
# 例：10.86.8.x → fd00:10:86:8::/64。
ipv4_to_ipv6_prefix() {
  local ip=$1
  local first_octet second_octet third_octet
  IFS='.' read -r first_octet second_octet third_octet _ <<< "$ip"
  echo "fd00:${first_octet}:${second_octet}:${third_octet}"
}

# 将 IPv4 IPRange 的第三段映射到 Docker ULA 的容器地址池，固定使用 /112。
# 例：10.86.9.0/24 + fd00:10:86:8::/64 → fd00:10:86:8::9:0/112。
derive_ipv6_iprange_from_ipv4() {
  local ipv4_range="$1" ipv6_cidr="$2"
  local ipv4_addr first_octet second_octet third_octet fourth_octet extra base6 third_dec

  ipv4_addr="${ipv4_range%/*}"
  IFS='.' read -r first_octet second_octet third_octet fourth_octet extra <<< "$ipv4_addr"
  if [ -n "$extra" ] || [[ ! "$first_octet" =~ ^[0-9]+$ || ! "$second_octet" =~ ^[0-9]+$ || ! "$third_octet" =~ ^[0-9]+$ || ! "$fourth_octet" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  if (( 10#$first_octet > 255 || 10#$second_octet > 255 || 10#$third_octet > 255 || 10#$fourth_octet > 255 )); then
    return 1
  fi
  third_dec=$((10#$third_octet))

  base6="${ipv6_cidr%/*}"
  if [[ "$base6" == *"::" ]]; then
    echo "${base6}${third_dec}:0/112"
  else
    echo "${base6}::${third_dec}:0/112"
  fi
}

# 返回 IPv4 CIDR 的最后一个可用单播地址（broadcast 前一位）。
cidr_last_usable_ipv4() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" <<'PY'
import ipaddress
import sys

network = ipaddress.IPv4Network(sys.argv[1], strict=False)
if network.num_addresses < 4:
    raise SystemExit("IPv4 IPRange 至少需要 4 个地址以分配 bridge 地址")
print(network.broadcast_address - 1)
PY
    return
  fi

  local cidr="$1" address prefix ip1 ip2 ip3 ip4 extra value block network last p
  address="${cidr%/*}"
  prefix="${cidr#*/}"
  IFS='.' read -r ip1 ip2 ip3 ip4 extra <<< "$address"
  [ -z "$extra" ] || return 1
  [[ "$prefix" =~ ^[0-9]+$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 30 )) || return 1
  [[ "$ip1" =~ ^[0-9]+$ && "$ip2" =~ ^[0-9]+$ && "$ip3" =~ ^[0-9]+$ && "$ip4" =~ ^[0-9]+$ ]] || return 1
  (( 10#$ip1 <= 255 && 10#$ip2 <= 255 && 10#$ip3 <= 255 && 10#$ip4 <= 255 )) || return 1
  p=$((10#$prefix))
  value=$((10#$ip1 * 16777216 + 10#$ip2 * 65536 + 10#$ip3 * 256 + 10#$ip4))
  block=$((1 << (32 - p)))
  network=$((value / block * block))
  last=$((network + block - 2))
  printf '%d.%d.%d.%d\n' "$((last / 16777216))" "$(((last / 65536) % 256))" "$(((last / 256) % 256))" "$((last % 256))"
}

# 返回 macvlan IPv4 IPRange 的安全默认值。
# IPv4 Subnet 宽于 /24 时，保留首个 /24 给网关、DHCP 与静态主机，
# 将下一个 /24 作为 Docker 容器专用地址池；/24 或更细时直接使用 CIDR。
# 例：10.86.0.0/22 → 10.86.1.0/24；10.86.8.0/24 → 10.86.8.0/24。
default_macvlan_ipv4_range() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" <<'PY'
import ipaddress
import sys

network = ipaddress.IPv4Network(sys.argv[1], strict=False)
if network.prefixlen >= 24:
    print(network)
else:
    first_24 = ipaddress.IPv4Network((network.network_address, 24))
    candidate = ipaddress.IPv4Network((int(first_24.network_address) + 256, 24))
    if not candidate.subnet_of(network):
        raise SystemExit("CIDR 中没有可用的下一个 /24 IPRange")
    print(candidate)
PY
    return
  fi

  local cidr="$1" address prefix ip1 ip2 ip3 ip4 extra value block network candidate p
  address="${cidr%/*}"
  prefix="${cidr#*/}"
  IFS='.' read -r ip1 ip2 ip3 ip4 extra <<< "$address"
  [ -z "$extra" ] || return 1
  [[ "$prefix" =~ ^[0-9]+$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 32 )) || return 1
  [[ "$ip1" =~ ^[0-9]+$ && "$ip2" =~ ^[0-9]+$ && "$ip3" =~ ^[0-9]+$ && "$ip4" =~ ^[0-9]+$ ]] || return 1
  (( 10#$ip1 <= 255 && 10#$ip2 <= 255 && 10#$ip3 <= 255 && 10#$ip4 <= 255 )) || return 1
  p=$((10#$prefix))
  value=$((10#$ip1 * 16777216 + 10#$ip2 * 65536 + 10#$ip3 * 256 + 10#$ip4))
  block=$((1 << (32 - p)))
  network=$((value / block * block))
  if (( p < 24 )); then
    candidate=$((network + 256))
    (( candidate + 255 < network + block )) || return 1
    printf '%d.%d.%d.0/24\n' "$((candidate / 16777216))" "$(((candidate / 65536) % 256))" "$(((candidate / 256) % 256))"
  else
    printf '%d.%d.%d.%d/%d\n' "$((network / 16777216))" "$(((network / 65536) % 256))" "$(((network / 256) % 256))" "$((network % 256))" "$p"
  fi
}

# 返回 IPv6 CIDR 的最后一个地址。IPv6 没有 broadcast，该地址可用作 host bridge。
cidr_last_ipv6() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" <<'PY'
import ipaddress
import sys

network = ipaddress.IPv6Network(sys.argv[1], strict=False)
print(network[-1])
PY
    return
  fi

  # YehBP 自动生成的 IPv6 IPRange 使用 /112；无 Python 时仅支持该格式。
  # 防止用不完整的 shell IPv6 解析器计算出错误地址。
  local cidr="$1" address prefix
  address="${cidr%/*}"
  prefix="${cidr#*/}"
  [ "$prefix" = "112" ] || return 1
  [[ "$address" == *:* ]] || return 1
  printf '%s:ffff\n' "${address%:*}"
}

# 返回 OpenWrt DHCP 接口的路由器地址，包括 defaultroute=0 时由 netifd
# 放在 inactive.route 中的 DHCP 默认路由。
get_openwrt_iface_gateway_v4() {
  local device="$1" section section_device gateway

  is_openwrt || return 1
  command -v uci >/dev/null 2>&1 || return 1
  command -v ifstatus >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1

  while IFS= read -r section; do
    section_device="$(uci -q get "network.${section}.device" || true)"
    [ "$section_device" = "$device" ] || continue
    gateway="$(ifstatus "$section" 2>/dev/null | jq -r '
      (.route[]?, .inactive.route[]?)
      | select(.target == "0.0.0.0" and .mask == 0 and (.nexthop // "") != "")
      | .nexthop
    ' | head -n1)"
    [ -n "$gateway" ] && { printf '%s\n' "$gateway"; return 0; }
  done < <(uci show network | awk -F'[.=]' '$3 == "interface" {print $2}')

  return 1
}

# 获取网卡子网
get_subnet_v4() {
  local ip=$1
  local iface=$2
  # 只接受该接口的 connected IPv4 路由。DHCP 可能额外注入 DNS、
  # 网关等 host route；不能把它们与实际子网一起返回。
  local cidr
  cidr="$(
    ip -4 route show dev "$iface" proto kernel scope link 2>/dev/null |
      awk -v ip="$ip" '
        $1 ~ /^[0-9.]+\/[0-9]+$/ {
          for (i = 1; i < NF; i++) {
            if ($i == "src" && $(i + 1) == ip) {
              print $1
              exit
            }
          }
        }'
  )"
  
  if [ -z "$cidr" ]; then
    local prefix_len
    prefix_len="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk -v ip="$ip" '$4 ~ ("^" ip "/") {split($4, a, "/"); print a[2]; exit}')"
    [ -n "$prefix_len" ] || prefix_len="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{split($4, a, "/"); print a[2]; exit}')"

    if [ -n "$prefix_len" ] && is_openwrt && command -v python3 >/dev/null 2>&1; then
      cidr=$(python3 - "$ip/$prefix_len" <<'PY'
import ipaddress
import sys
print(ipaddress.IPv4Interface(sys.argv[1]).network)
PY
)
    else
      local ipcalc_out
      # 移除 -n 选项以提高兼容性（Busybox ipcalc 可能不支持，或者输出不同）
      ipcalc_out=$(ipcalc "$ip/$prefix_len" 2>/dev/null)

      # 1. 尝试 Debian 格式 (Network: 192.168.1.0/24)
      cidr=$(echo "$ipcalc_out" | grep "Network:" | awk '{print $2}')

      # 2. 尝试 Busybox/Entware 格式 (NETWORK=192.168.1.0 + PREFIX=24)
      if [ -z "$cidr" ]; then
        local net_val prefix_val
        net_val=$(echo "$ipcalc_out" | grep "NETWORK=" | cut -d= -f2)
        prefix_val=$(echo "$ipcalc_out" | grep "PREFIX=" | cut -d= -f2)
        if [ -n "$net_val" ] && [ -n "$prefix_val" ]; then
          cidr="${net_val}/${prefix_val}"
        fi
      fi
    fi
  fi
  echo $cidr
}

# 获取接口上指定 IPv6 地址对应的 connected 子网。
# 仅接受该接口的 kernel/RA connected route，避免把默认路由或 DNS host route 当作子网。
get_subnet_v6() {
  local ip=$1
  local iface=$2
  local cidr prefix_len

  cidr="$(
    ip -6 route show dev "$iface" 2>/dev/null |
      awk -v ip="$ip" '
        $1 ~ /:.*\/[0-9]+$/ {
          for (i = 1; i < NF; i++) {
            if ($i == "src" && $(i + 1) == ip) {
              print $1
              exit
            }
          }
        }'
  )"

  if [ -z "$cidr" ]; then
    prefix_len="$(ip -6 -o addr show dev "$iface" scope global 2>/dev/null | awk -v ip="$ip" '$4 ~ ("^" ip "/") {split($4, a, "/"); print a[2]; exit}')"
    if [ -n "$prefix_len" ] && command -v python3 >/dev/null 2>&1; then
      cidr="$(python3 - "$ip/$prefix_len" <<'PY'
import ipaddress
import sys
print(ipaddress.IPv6Interface(sys.argv[1]).network)
PY
)"
    fi
  fi

  echo "$cidr"
}

# 返回接口上的首个非 link-local 全局/ULA IPv6 地址（不含前缀长度）。
get_iface_ipv6_addr() {
  local iface=$1
  ip -6 -o addr show dev "$iface" scope global 2>/dev/null |
    awk '$4 !~ /^fe80:/ {split($4, a, "/"); print a[1]; exit}'
}

# 返回接口 IPv6 默认路由的下一跳。
get_iface_ipv6_gateway() {
  local iface=$1
  ip -6 route show default dev "$iface" 2>/dev/null |
    awk '/^default via [0-9a-fA-F:]+/ {print $3; exit}'
}

# ---- IPv4 计算工具 ----
ipv4_to_int() {
  local IFS=. a b c d extra
  read -r a b c d extra <<<"$1"
  [ -z "$extra" ] || return 1
  [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ && "$c" =~ ^[0-9]+$ && "$d" =~ ^[0-9]+$ ]] || return 1
  (( 10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255 )) || return 1
  echo $(( (10#$a<<24)+(10#$b<<16)+(10#$c<<8)+10#$d ))
}

mask_from_len() {
  local l="$1"
  [[ "$l" =~ ^[0-9]+$ ]] && (( 10#$l >= 0 && 10#$l <= 32 )) || return 1
  if (( 10#$l == 0 )); then
    echo 0
  else
    echo $(( (0xFFFFFFFF << (32 - 10#$l)) & 0xFFFFFFFF ))
  fi
}

cidr_contains_ip() {
  local ip="$1" cidr="$2" net="${cidr%/*}" len="${cidr#*/}"
  local ipi neti mask
  ipi=$(ipv4_to_int "$ip") || return 1
  neti=$(ipv4_to_int "$net") || return 1
  mask=$(mask_from_len "$len") || return 1
  (( (ipi & mask) == (neti & mask) ))
}

macvlan_ipv6_enabled() {
  # 用法：macvlan_ipv6_enabled "macvlan_name"  ; 返回 0=启用且有IPv6子网，1=否则
  local net="$1"
  docker network inspect "$net" 2>/dev/null | jq -e \
    '.[0].EnableIPv6==true and (.[0].IPAM.Config[]?.Subnet | contains(":"))' \
    >/dev/null 2>&1
}

write_env_file() {
  local path="$1" line; shift
  # 用法：write_env_file ".env" "k1=v1" "k2=v2" ...
  : > "$path" || return 1
  for line in "$@"; do
    printf '%s\n' "$line" >> "$path" || return 1
  done
}

# 全局保存用户选择的 dockerapps 存储目录
SELECTED_DOCKERAPPS_DIR=""

discover_dockerapps_dirs() {
  # 默认扫描常见挂载点及家目录的最多三层路径；expanded 模式由用户明确确认，
  # 会遍历全盘，因此可能较慢。
  local scope="${1:-quick}"
  local search_roots=()
  local root existing duplicate

  if [ "$scope" = "expanded" ]; then
    find / \
      \( -path /proc -o -path '/proc/*' -o -path /sys -o -path '/sys/*' \
         -o -path /dev -o -path '/dev/*' -o -path /run -o -path '/run/*' \
         -o -path /tmp -o -path '/tmp/*' -o -path '*/.@#local/trash' \
         -o -path '*/.@#local/trash/*' -o -path '*/thumb' -o -path '*/thumb/*' \) \
      -prune -o -type d -name dockerapps -print 2>/dev/null | sort -u
    return 0
  fi

  for root in /data /vol* /volume* /mnt /srv /opt "${HOME:-}" "/home/${SUDO_USER:-}"; do
    [ -n "$root" ] && [ -d "$root" ] || continue

    duplicate=0
    for existing in ${search_roots[@]+"${search_roots[@]}"}; do
      if [ "$existing" = "$root" ]; then
        duplicate=1
        break
      fi
    done
    [ "$duplicate" -eq 1 ] && continue

    search_roots+=("$root")
  done

  [ ${#search_roots[@]} -eq 0 ] && return 0

  find "${search_roots[@]}" -maxdepth 3 \
    \( -path '*/.@#local/trash' -o -path '*/.@#local/trash/*' \
       -o -path '*/thumb' -o -path '*/thumb/*' \) -prune -o \
    -type d -name dockerapps -print 2>/dev/null | sort -u
}

select_dockerapps_dir() {
  # 用法：select_dockerapps_dir "服务名" [操作名]
  # 返回：0=已选择，2=用户回车退出，1=错误
  local app_name="$1"
  local action_name="${2:-安装}"
  local scan_choice expand_choice manual_dir choice dir
  local -a dockerapps_dirs=()

  SELECTED_DOCKERAPPS_DIR=""

  echo "即将${action_name} ${app_name}，请选择存储目录。"
  read -r -p "是否扫描本机已有 dockerapps 目录？[Y/n]: " scan_choice

  case "$scan_choice" in
    ""|"y"|"Y"|"yes"|"YES")
      echo "🔎 正在扫描已有 dockerapps 目录..."
      while IFS= read -r dir; do
        [ -n "$dir" ] && dockerapps_dirs+=("$dir")
      done < <(discover_dockerapps_dirs)

      if [ ${#dockerapps_dirs[@]} -eq 0 ]; then
        echo "⚠️ 未发现已有 dockerapps 目录。"
        read -r -p "是否扩大范围搜索（可能很慢）？[y/N]: " expand_choice
        case "$expand_choice" in
          y|Y|yes|YES)
            echo "🔎 正在扩大范围搜索 dockerapps 目录（可能需要较长时间）..."
            while IFS= read -r dir; do
              [ -n "$dir" ] && dockerapps_dirs+=("$dir")
            done < <(discover_dockerapps_dirs expanded)
            ;;
          ""|n|N|no|NO)
            ;;
          *)
            echo "❌ 无效选择：$expand_choice"
            return 1
            ;;
        esac
      fi

      if [ ${#dockerapps_dirs[@]} -gt 0 ]; then
        echo "发现以下 dockerapps 目录："
        for i in "${!dockerapps_dirs[@]}"; do
          echo "  $((i + 1))）${dockerapps_dirs[$i]}"
        done
        echo "  0）返回"
        echo "  m）手工输入"

        while true; do
          read -r -p "请输入要操作的序号: " choice
          if [ -z "$choice" ]; then
            return 2
          fi
          case "$choice" in
            0)
              return 2
              ;;
            "m"|"M")
              break
              ;;
            *)
              if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#dockerapps_dirs[@]}" ]; then
                SELECTED_DOCKERAPPS_DIR="${dockerapps_dirs[$((choice - 1))]}"
                echo "✅ 使用已有目录：${SELECTED_DOCKERAPPS_DIR}"
                return 0
              fi
              return 2
              ;;
          esac
        done
      fi
      ;;
    "n"|"N"|"no"|"NO")
      ;;
    *)
      echo "❌ 无效选择：$scan_choice"
      return 1
      ;;
  esac

  read -r -p "请输入存储目录（例如 /data/dockerapps），回车退出: " manual_dir
  if [ -z "$manual_dir" ]; then
    return 2
  fi

  SELECTED_DOCKERAPPS_DIR="$manual_dir"
  echo "✅ 使用手工输入目录：${SELECTED_DOCKERAPPS_DIR}"
  return 0
}

calculate_ip_mac() {
  calculated_ip="" calculated_ip6="" calculated_mac=""
  calculated_gateway="" calculated_gateway6=""
  local network_info
  local last_octet=$1
  local net_name="${2:-${SELECTED_MACVLAN:-macvlan}}"

  if [[ ! "$last_octet" =~ ^[0-9]+$ ]]; then
    echo "❌ calculate_ip_mac 输入无效: $last_octet"
    return 1
  fi

  # 1) 获取 docker 网络配置（改为可选网络名）
  network_info=$(docker network inspect "$net_name" 2>/dev/null) || {
    echo "❌ 无法读取网络信息：$net_name"
    return 1
  }

  # 2) IPv4：优先 IPRange，否则 Subnet
  local iprange subnet gateway
  iprange=$(echo "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | (.IPRange // empty)' | head -n1)
  subnet=$(echo  "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | .Subnet' | head -n1)
  gateway=$(echo "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | (.Gateway // empty)' | head -n1)

  local base4
  if [ -n "$iprange" ] && [ "$iprange" != "null" ]; then
    base4=$(echo "$iprange" | cut -d'/' -f1)
  else
    base4=$(echo "$subnet" | cut -d'/' -f1)
  fi
  if [ -z "$base4" ] || [ "$base4" = "null" ]; then
    echo "❌ 网络 $net_name 没有 IPv4 Subnet/IPRange"
    return 1
  fi

  local ip="${base4%.*}.${last_octet}"

  # 3) IPv6：仅当 EnableIPv6=true 且存在 IPv6 Subnet 才生成 ip6（避免 RA-only 网关坑）
  local enable_ipv6 subnet6 gateway6 ip6_prefix ip6
  enable_ipv6=$(echo "$network_info" | jq -r '.[0].EnableIPv6 // false')
  subnet6=$(echo "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":")) | .Subnet' | head -n1)
  gateway6=$(echo "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":")) | (.Gateway // empty)' | head -n1)

  ip6=""
  if [ "$enable_ipv6" = "true" ] && [ -n "$subnet6" ] && [ "$subnet6" != "null" ]; then
    ip6_prefix=$(echo "$subnet6" | cut -d'/' -f1)
    local v4_3 v4_4
    v4_3=$(echo "$ip" | cut -d'.' -f3)
    v4_4=$(echo "$ip" | cut -d'.' -f4)

    if [[ "$ip6_prefix" == *"::" ]]; then
      ip6="${ip6_prefix}${v4_3}:${v4_4}"
    else
      ip6="${ip6_prefix}::${v4_3}:${v4_4}"
    fi
  else
    gateway6=""
  fi

  # 4) MAC
  local mac
  mac=$(ip_to_mac "$ip") || return 1
  [ -n "$mac" ] || return 1

  # 5) 输出/回填
  echo "Network: $net_name"
  echo "IPv4: $ip"
  echo "IPv6: $ip6"
  echo "MAC: $mac"
  echo "Gateway: $gateway"
  echo "Gateway6: $gateway6"

  calculated_ip=$ip
  calculated_ip6=$ip6
  calculated_mac=$mac
  calculated_gateway=$gateway
  calculated_gateway6=$gateway6
}

# ---- 自动探测 mihomo 下一跳 IP（返回一个 IPv4 或空串）----
# 参数1: route4_cidr（如 10.0.1.0/24）
# 参数2: network_info（docker network inspect 的 JSON 字符串）
detect_mihomo_ip() {
  local _route4="$1" _netinfo="$2"

  # 1) 环境变量优先（大写/小写都支持）
  if [ -n "$MIHOMO" ]; then echo "$MIHOMO"; return; fi
  if [ -n "$mihomo" ]; then echo "$mihomo"; return; fi

  # 2) systemd 环境文件（可选）
  if [ -f /etc/default/macvlan_env ]; then
    # shellcheck source=/dev/null
    . /etc/default/macvlan_env
    if [ -n "$MIHOMO" ]; then echo "$MIHOMO"; return; fi
    if [ -n "$mihomo" ]; then echo "$mihomo"; return; fi
  fi

  # 3) Docker 容器：名称含 mihomo/clash/clash-meta 的容器；优先选与 _route4 同网段的 IP
  local ids iplist ip best=""
  ids=$(docker ps --format '{{.ID}} {{.Names}}' | grep -Ei '(^|[ _-])(mihomo|clash-meta|clash)($|[ _-])' | awk '{print $1}')
  for id in $ids; do
    iplist=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$id")
    for ip in $iplist; do
      if [ -n "$ip" ] && [ -n "$_route4" ] && cidr_contains_ip "$ip" "$_route4"; then
        echo "$ip"; return
      fi
      [ -z "$best" ] && best="$ip"
    done
  done
  [ -n "$best" ] && { echo "$best"; return; }

  # 4) 回退到 macvlan 的 IPv4 网关
  local gw4
  gw4=$(echo "$_netinfo" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | .Gateway // empty' | head -n1)
  [ -n "$gw4" ] && { echo "$gw4"; return; }

  # 5) 无可用
  echo ""
}

# ---- 自动探测 mihomo IPv6 地址（返回一个 IPv6 或空串）----
detect_mihomo_ip6() {
  local _netinfo="$1"

  # 1) 环境变量优先
  if [ -n "$MIHOMO6" ]; then echo "$MIHOMO6"; return; fi
  if [ -n "$mihomo6" ]; then echo "$mihomo6"; return; fi

  # 2) systemd 环境文件
  if [ -f /etc/default/macvlan_env ]; then
    . /etc/default/macvlan_env
    if [ -n "$MIHOMO6" ]; then echo "$MIHOMO6"; return; fi
    if [ -n "$mihomo6" ]; then echo "$mihomo6"; return; fi
  fi

  # 3) Docker 容器：取 mihomo 容器的 GlobalIPv6Address
  local ids ip6 best=""
  ids=$(docker ps --format '{{.ID}} {{.Names}}' | grep -Ei '(^|[ _-])(mihomo|clash-meta|clash)($|[ _-])' | awk '{print $1}')
  for id in $ids; do
    ip6=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.GlobalIPv6Address}} {{end}}' "$id" | awk '{print $1}')
    if [ -n "$ip6" ]; then
      echo "$ip6"; return
    fi
  done

  echo ""
}

# 校验参数
env_require_vars() {
    local env_file="$1"; shift
    local missing=0

    for v in "$@"; do
        if ! grep -q "^${v}=" "$env_file"; then
            echo "❌ $env_file 缺少必要变量：$v"
            missing=1
        fi
    done

    [ "$missing" -eq 0 ]
}

remove_compose_endpoint_ra_sysctl() {
  local compose_file="${1:-compose.yaml}" tmp
  [ -f "$compose_file" ] || return 0

  # Endpoint sysctls are a comma-separated list. Remove only the unsupported
  # RA route-information limit and retain compatible settings such as
  # accept_ra=2. YehBP templates place this list directly below driver_opts.
  tmp="$(mktemp "${compose_file}.endpoint-sysctl.XXXXXX")" || return 1
  if ! awk '
    /^[[:space:]]+driver_opts:[[:space:]]*$/ {
      parent = $0
      if ((getline child) <= 0) { print parent; next }
      if (child ~ /com\.docker\.network\.endpoint\.sysctls:/) {
        gsub(/,net\.ipv6\.conf\.IFNAME\.accept_ra_rt_info_max_plen=128/, "", child)
        gsub(/net\.ipv6\.conf\.IFNAME\.accept_ra_rt_info_max_plen=128,/, "", child)
        gsub(/net\.ipv6\.conf\.IFNAME\.accept_ra_rt_info_max_plen=128/, "", child)
        if (child ~ /com\.docker\.network\.endpoint\.sysctls:[[:space:]]*$/) next
      }
      print parent
      print child
      next
    }
    { print }
  ' "$compose_file" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$compose_file"
}

remove_unsupported_compose_endpoint_sysctls() {
  local compose_file="${1:-compose.yaml}"

  # Some kernels, including current OpenWrt 6.6 builds, do not expose this
  # namespace sysctl. Passing it through Docker makes runc fail before the
  # container process starts.
  if ! sysctl -n net.ipv6.conf.default.accept_ra_rt_info_max_plen >/dev/null 2>&1; then
    remove_compose_endpoint_ra_sysctl "$compose_file"
    echo "ℹ️ 宿主机不支持 accept_ra_rt_info_max_plen，已移除该字段并保留兼容的 endpoint sysctl。"
  fi
}

remove_unsupported_compose_network_driver_opts() {
  local compose_file="${1:-compose.yaml}" tmp
  [ -f "$compose_file" ] || return 0

  # Older Compose releases reject the service-network driver_opts field. Keep
  # it in repository templates and remove it only after this host's Compose
  # has positively reported that exact schema incompatibility.
  tmp="$(mktemp "${compose_file}.network-driver-opts.XXXXXX")" || return 1
  if ! awk '
    /^        driver_opts:[[:space:]]*$/ { skip = 1; next }
    skip && /^          / { next }
    skip { skip = 0 }
    { print }
  ' "$compose_file" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$compose_file" || { rm -f "$tmp"; return 1; }
  echo "ℹ️ 当前 Docker Compose 不支持服务网络 driver_opts，已仅在本次部署配置中移除该字段。"
}

remove_incompatible_host_time_mounts() {
  local compose_file="${1:-compose.yaml}"
  [ -f "$compose_file" ] || return 0

  # Containers expect these bind sources to be regular files. Some OpenWrt
  # systems expose /etc/timezone as a directory or a non-bindable localtime
  # symlink; templates already provide TZ, so omit invalid optional mounts.
  if [ ! -f /etc/localtime ] || [ ! -f /etc/timezone ]; then
    sed -i '\|/etc/localtime:/etc/localtime:ro|d; \|/etc/timezone:/etc/timezone:ro|d' "$compose_file"
    echo "ℹ️ 宿主机时区路径不是普通文件，已移除可选 time bind mount。"
  fi
}

docker_server_api_at_least() {
  local required_major="$1" required_minor="$2" api major minor
  api="$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null)" || return 1
  [[ "$api" =~ ^([0-9]+)\.([0-9]+)$ ]] || return 1
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  (( 10#$major > 10#$required_major || (10#$major == 10#$required_major && 10#$minor >= 10#$required_minor) ))
}

# Shared only by the two compatibility entry points below.
convert_compose_single_network_mac() {
  local compose_file="$1" reason="$2" success_message="$3" mac count tmp
  [ -f "$compose_file" ] || return 0
  count="$(awk '/^        mac_address:[[:space:]]*/ {n++} END {print n+0}' "$compose_file")" || return 1
  [ "$count" -eq 0 ] && return 0
  if [ "$count" -ne 1 ]; then
    echo "❌ [$compose_file] $reason 不支持网络级 mac_address，且该模板含 $count 个 MAC；拒绝进行不安全转换。"
    return 1
  fi

  mac="$(awk '/^        mac_address:[[:space:]]*/ {sub(/^[[:space:]]*mac_address:[[:space:]]*/, ""); print; exit}' "$compose_file")" || return 1
  [ -n "$mac" ] || { echo "❌ [$compose_file] 无法读取网络级 mac_address。"; return 1; }

  tmp="$(mktemp "${compose_file}.legacy-mac.XXXXXX")" || return 1
  awk -v mac="$mac" '
    /^    networks:[[:space:]]*$/ && !inserted {
      print "    mac_address: " mac
      inserted = 1
    }
    /^        mac_address:[[:space:]]*/ { next }
    { print }
  ' "$compose_file" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$compose_file" || { rm -f "$tmp"; return 1; }
  echo "$success_message"
}

convert_compose_network_mac_for_legacy_docker() {
  local compose_file="$1" api
  [ -f "$compose_file" ] || return 0
  api="$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null)" || return 0
  if docker_server_api_at_least 1 44; then
    return 0
  fi
  convert_compose_single_network_mac "$compose_file" "Docker API $api" \
    "ℹ️ Docker API $api：已将 $compose_file 的网络级 mac_address 转为旧版兼容的服务级写法。"
}

convert_compose_network_mac_for_legacy_compose() {
  # Only called after the exact network-level MAC schema error.
  convert_compose_single_network_mac "$1" "当前 Docker Compose" \
    "ℹ️ 当前 Docker Compose 不支持网络级 mac_address，已仅在本次部署配置中转为服务级写法。"
}

apply_compose_schema_compatibility_fallback() {
  local compose_error="$1"; shift
  local -a files=("$@") f

  if grep -q 'Additional property driver_opts is not allowed' "$compose_error"; then
    for f in "${files[@]}"; do
      remove_unsupported_compose_network_driver_opts "$f" || return 1
    done
    return 0
  fi
  if grep -q 'Additional property mac_address is not allowed' "$compose_error"; then
    for f in "${files[@]}"; do
      convert_compose_network_mac_for_legacy_compose "$f" || return 1
    done
    return 0
  fi
  return 1
}

remove_compose_ipv6_fields() {
  local compose_file="${1:-compose.yaml}"
  [ -f "$compose_file" ] || return 0

  # 无 IPv6 场景：删除固定 IPv6 地址，避免 compose 校验/启动报错。
  # 按字段名删除，兼容带引号的值、其他变量名和固定地址；保留注释及描述文本。
  sed -i '/^[[:space:]]*ipv6_address[[:space:]]*:/d' "$compose_file"

  # 同时删除仅用于 IPv6 RA 路由学习的 endpoint sysctl；IPv4-only macvlan 不需要它。
  remove_compose_endpoint_ra_sysctl "$compose_file"

  # 删除 IPv6 转发 sysctl；内核禁用 IPv6 时该项会让容器创建失败。保留 IPv4 转发。
  sed -i '/net\.ipv6\.conf\.all\.forwarding=1/d' "$compose_file"
}

remove_config_ipv6_fields() {
  local config_file="${1:-config.yaml}"
  [ -f "$config_file" ] || return 0

  # 无 IPv6 场景：剥掉 mihomo config 的 IPv6 项，避免 TUN 分配 inet6 地址、
  # 以及生成无法路由的 IPv6 fake-ip。
  # 1) 删除 tun.inet6-address: 头及其后的缩进列表项
  # 2) 删除 dns.fake-ip-range6 行
  awk '
    skip_inet6 {
      if ($0 ~ /^[[:space:]]+-/) next
      skip_inet6 = 0
    }
    /^[[:space:]]*inet6-address:[[:space:]]*$/ { skip_inet6 = 1; next }
    /^[[:space:]]*fake-ip-range6:/ { next }
    { print }
  ' "$config_file" > "${config_file}.tmp" && mv "${config_file}.tmp" "$config_file"

  # 3) dns.ipv6: true -> false，避免解析返回无法路由的 AAAA
  sed -i 's/^\([[:space:]]*\)ipv6:[[:space:]]*true/\1ipv6: false/' "$config_file"
}

disable_mosdns_fakeipv6() {
  local config_file="${1:-config.yaml}"
  local tmp

  if ! grep -q '^[[:space:]]*exec:[[:space:]]*\$forward_fakeipv6[[:space:]]*$' "$config_file"; then
    echo "❌ 未找到 mosdns fake IPv6 执行行：$config_file"
    return 1
  fi

  tmp="$(mktemp)" || return 1
  awk '
    /^[[:space:]]*exec:[[:space:]]*\$forward_fakeipv6[[:space:]]*$/ {
      indent = $0
      sub(/exec:.*/, "", indent)
      print indent "exec: reject 0"
      print "      - matches: \"qtype 28\""
      print "        exec: return"
      next
    }
    { print }
  ' "$config_file" > "$tmp" && cat "$tmp" > "$config_file"
  local rc=$?
  rm -f "$tmp"
  return "$rc"
}

prompt_ipv4_last_octet() {
  # 用法：prompt_ipv4_last_octet "提示语" 默认值
  local prompt="$1"
  local def="$2"
  local v

  read -r -p "$prompt" v
  v="${v:-$def}"

  if [[ ! "$v" =~ ^[0-9]+$ ]] || [ "$v" -lt 1 ] || [ "$v" -gt 254 ]; then
    echo "❌ 无效的 IPv4 最后一段：$v"
    return 1
  fi

 echo "📌 使用 IPv4 最后一段：$v" >&2
 echo "$v"
}

# 下载并校验 GitHub 归档。避免将中断的网络流直接交给 tar，导致短暂
# TLS reset 被误报为解压错误。curl 兼容性优先，使用显式循环而非依赖
# --retry-all-errors。
repo_download_archive() {
  local url="$1" archive="$2" attempt=1

  while [ "$attempt" -le 3 ]; do
    rm -f "$archive"
    if yehbp_curl --connect-timeout 15 --max-time 120 --fail --location --silent --show-error "$url" -o "$archive" && \
       tar -tzf "$archive" >/dev/null 2>&1; then
      return 0
    fi
    rm -f "$archive"
    if [ "$attempt" -lt 3 ]; then
      echo "⚠️ 归档下载失败，2 秒后重试（$attempt/3）…"
      sleep 2
    fi
    attempt=$((attempt + 1))
  done
  return 1
}

# BusyBox tar does not support GNU --strip-components. Extract the archive
# into its staging directory and expose the single archive root.
repo_extract_archive() {
  local archive="$1" extract_dir roots root_count
  extract_dir="$2"
  roots="$(tar -tzf "$archive" | awk -F/ 'NF {print $1}' | sort -u)" || return 1
  root_count="$(printf '%s\n' "$roots" | sed '/^$/d' | wc -l | tr -d '[:space:]')"
  [ "$root_count" = "1" ] || return 1
  REPO_ARCHIVE_ROOT="$(printf '%s\n' "$roots" | sed -n '1p')"
  [ -n "$REPO_ARCHIVE_ROOT" ] || return 1
  tar -xzf "$archive" -C "$extract_dir" || return 1
}

# 仓库更新
repo_stage_update() {
  local name="$1"
  local base="$2"
  local repo_url="$3"
  local dir_name="$4"

  local ts; ts="$(date +%Y%m%d-%H%M%S)"

  TARGET_DIR="${base%/}/${dir_name}"
  WORK_DIR=""
  NEED_SWITCH=0
  NEXT_DIR=""
  BAK_DIR=""

  # === 将 .git URL 转成 tar.gz URL ===
  local tar_url
  tar_url="$(echo "$repo_url" | sed 's/\.git$//')/archive/refs/heads/main.tar.gz"

  # === 若默认分支不是 main，可 fallback master ===
  #（可选增强：后面可以自动探测 default branch）

  if [ -d "$TARGET_DIR" ]; then
    echo "🔄 [$name] 检测到现有目录：$TARGET_DIR（使用 tar.gz 方式部署 next）"

    local tmp="${base%/}/${dir_name}.tmp-${ts}"
    NEXT_DIR="${base%/}/${dir_name}.next-${ts}"
    BAK_DIR="${base%/}/${dir_name}.bak-${ts}"

    rm -rf "$tmp" "$NEXT_DIR" 2>/dev/null || true
    mkdir -p "$tmp" || return 1

    local archive="$tmp/.repo.tar.gz"
    if repo_download_archive "$tar_url" "$archive" && \
       repo_extract_archive "$archive" "$tmp" && \
       mv "$tmp/$REPO_ARCHIVE_ROOT" "$NEXT_DIR"; then
      rm -rf "$tmp"
      WORK_DIR="$NEXT_DIR"
      NEED_SWITCH=1
      echo "✅ [$name] next 目录已准备：$NEXT_DIR"
      return 0
    fi

    echo "❌ [$name] next tar 下载失败，保留现状避免断服"
    rm -rf "$tmp" "$NEXT_DIR" 2>/dev/null || true
    return 1
  fi

  # 首次部署（无 next）
  echo "⬇️ [$name] 首次部署，使用 tar.gz 克隆到正式目录：$TARGET_DIR"
  local tmp="${base%/}/${dir_name}.tmp-${ts}"
  local archive
  rm -rf "$tmp" 2>/dev/null || true
  mkdir -p "$tmp" || return 1
  archive="$tmp/.repo.tar.gz"

  if repo_download_archive "$tar_url" "$archive" && \
     repo_extract_archive "$archive" "$tmp" && \
     mv "$tmp/$REPO_ARCHIVE_ROOT" "$TARGET_DIR"; then
    rm -rf "$tmp"
    WORK_DIR="$TARGET_DIR"
    NEED_SWITCH=0
    return 0
  fi

  rm -rf "$tmp" 2>/dev/null || true
  echo "❌ [$name] tar 下载失败"
  return 1
}

# Keep validation output and traps inside a private subshell; rendered config
# and diagnostics may contain interpolated credentials.
validate_compose_config() {
  (
    umask 077
    cd "$WORK_DIR" || exit 1
    check_dir="$(mktemp -d "${TMPDIR:-/tmp}/yehbp-compose.XXXXXX")" || exit 1
    trap 'rm -rf -- "$check_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    schema_retry=0
    while ! "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" config >/dev/null 2>"$check_dir/error"; do
      if [ "$schema_retry" -ge 2 ] || ! apply_compose_schema_compatibility_fallback "$check_dir/error" "${files[@]}"; then
        echo "❌ [$name] compose 校验失败；请检查 Compose 文件和环境变量（诊断可能包含敏感值，未显示）。" >&2
        exit 1
      fi
      schema_retry=$((schema_retry + 1))
      echo "🔎 [$name] 以兼容配置重新校验 docker compose..."
    done
  )
}

# 容器层（停旧 → 起新 → 更新/回滚）
compose_deploy_with_repo_switch() {
  # 用法（推荐）：
  #   compose_deploy_with_repo_switch "mihomo" compose.yaml
  #
  # 依赖 repo_stage_update 已经被调用过，且设置了全局变量：
  #   WORK_DIR NEED_SWITCH TARGET_DIR BAK_DIR

  local name="$1"; shift
  local svc="$name"
  local -a files=("$@")
  local f

  local -a COMPOSE
  if docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose)
  else
    echo "❌ 未找到 docker compose / docker-compose"
    return 1
  fi

  [ ${#files[@]} -eq 0 ] && files=("compose.yaml")

  local -a fargs=()
  for f in "${files[@]}"; do fargs+=("-f" "$f"); done

  # 用户输入的唯一名称同时作为 Compose project 和容器名，确保
  # next/正式两次 up 属于同一个项目。
  local PROJECT
  PROJECT="$name"
  local -a pargs=(-p "$PROJECT")

  # A) 先在 WORK_DIR 做 config 校验（不碰容器，且用子 shell 避免污染主 shell PWD）
  [ -d "$WORK_DIR" ] || { echo "❌ 进入目录失败：$WORK_DIR"; return 1; }

  # 按宿主机内核能力处理 compose endpoint sysctl；不能把不支持的
  # sysctl 传给 runc，否则容器在进程启动前即失败。
  for f in "${files[@]}"; do
    (
      cd "$WORK_DIR" || exit 1
      remove_unsupported_compose_endpoint_sysctls "$f"
      remove_incompatible_host_time_mounts "$f"
      convert_compose_network_mac_for_legacy_docker "$f" || exit 1
    ) || return 1
  done

  echo "🔎 [$name] docker compose config 校验..."
  validate_compose_config || return 1

  # Proxy-fetch all Compose images before touching the existing container.
  (cd "$WORK_DIR" && yehbp_prefetch_compose_images "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}") || return 1

  # B) 备份旧容器（stop + rename）用于回滚
  local ts backup_cname old_running=""
  ts="$(date +%Y%m%d-%H%M%S)"
  backup_cname=""

  if docker ps -a --format '{{.Names}}' | grep -qx "$svc"; then
    backup_cname="${svc}.bak-${ts}"
    old_running="$(docker inspect -f '{{.State.Running}}' "$svc" 2>/dev/null || echo "")"

    echo "🧩 [$name] 发现旧容器 $svc，先停止并重命名为备份：$backup_cname"
    docker stop "$svc" >/dev/null 2>&1 || true

    if docker ps -a --format '{{.Names}}' | grep -qx "$backup_cname"; then
      echo "❌ [$name] 备份容器名已存在：$backup_cname（请手动处理后重试）"
      return 1
    fi

    docker rename "$svc" "$backup_cname" || {
      echo "❌ [$name] 旧容器重命名失败（无法避免 container_name 冲突）"
      return 1
    }
  fi

  rollback_container() {
    # 删除新容器（如果占名）
    if docker ps -a --format '{{.Names}}' | grep -qx "$svc"; then
      docker rm -f "$svc" >/dev/null 2>&1 || true
    fi
    # 还原旧容器
    if [ -n "$backup_cname" ] && docker ps -a --format '{{.Names}}' | grep -qx "$backup_cname"; then
      docker rename "$backup_cname" "$svc" >/dev/null 2>&1 || true
      [ "$old_running" = "true" ] && docker start "$svc" >/dev/null 2>&1 || true
      echo "🔁 [$name] 已回滚恢复旧容器：$svc"
    fi
  }

  rollback_dir() {
    # 仅当我们真的把正式目录备份走了，才尝试回滚目录
    if [ -n "${BAK_DIR:-}" ] && [ -d "$BAK_DIR" ]; then
      rm -rf "$TARGET_DIR" 2>/dev/null || true
      mv "$BAK_DIR" "$TARGET_DIR" 2>/dev/null || true
      WORK_DIR="$TARGET_DIR"
      NEED_SWITCH=0
      echo "🔁 [$name] 已回滚恢复旧目录：$TARGET_DIR"
    fi
  }

  keep_no_tun_mihomo_for_debug() {
    [ "${MIHOMO_TUN_DEVICE_SKIPPED:-}" = "$name" ] || return 1
    docker ps -a --format '{{.Names}}' | grep -qx "$svc" || return 1
    echo "⚠️ [$name] 新容器 $svc 已保留供排查（可能未运行）；旧容器备份：${backup_cname:-无}；当前目录：$WORK_DIR"
    docker logs --tail=80 "$svc" 2>/dev/null || true
    return 0
  }

  # C) 在 WORK_DIR 启动新容器（next 或正式都一样）
  echo "🚀 [$name] 启动新容器（WORK_DIR=$WORK_DIR）..."
  if ! (cd "$WORK_DIR" && yehbp_compose_up "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" up -d --force-recreate); then
    keep_no_tun_mihomo_for_debug && return 1
    echo "❌ [$name] 新容器启动失败，开始回滚..."
    rollback_container
    return 1
  fi

  # D) 如果 NEED_SWITCH=1：切 next -> 正式，并在正式目录再 up 一次（挂载稳定）
  if [ "${NEED_SWITCH:-0}" -eq 1 ]; then
    echo "🔁 [$name] 新容器运行成功，开始切换目录：next -> 正式"

    # 备份旧目录（如果存在）
    if [ -d "$TARGET_DIR" ]; then
      [ -z "${BAK_DIR:-}" ] && BAK_DIR="${TARGET_DIR}.bak-${ts}"
      mv "$TARGET_DIR" "$BAK_DIR" || {
        echo "❌ [$name] 备份旧目录失败：$TARGET_DIR"
        rollback_container
        return 1
      }
    fi

    # next -> 正式
    if ! mv "$WORK_DIR" "$TARGET_DIR"; then
      echo "❌ [$name] next -> 正式目录切换失败，开始回滚..."
      rollback_dir
      rollback_container
      return 1
    fi

    WORK_DIR="$TARGET_DIR"
    NEED_SWITCH=0

    # 在正式目录再强制重建一次，确保挂载源稳定到正式路径
    [ -d "$WORK_DIR" ] || { echo "❌ 进入目录失败：$WORK_DIR"; rollback_dir; rollback_container; return 1; }
    echo "🚀 [$name] 在正式目录再次重建（确保挂载路径稳定）..."
    if ! (cd "$WORK_DIR" && yehbp_compose_up "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" up -d --force-recreate); then
      keep_no_tun_mihomo_for_debug && return 1
      echo "❌ [$name] 正式目录重建失败，开始回滚..."
      rollback_dir
      rollback_container
      return 1
    fi
  fi

  # E) 最终 running 检查
  sleep 1
  if ! docker inspect -f '{{.State.Running}}' "$svc" 2>/dev/null | grep -q true; then
    echo "❌ [$name] 容器未处于 running：$svc"
    docker logs --tail=80 "$svc" 2>/dev/null || true
    keep_no_tun_mihomo_for_debug && return 1
    echo "❌ [$name] running 检查失败，开始回滚..."
    rollback_dir
    rollback_container
    return 1
  fi

  if [ -n "$backup_cname" ] && [ "${MIHOMO_TUN_DEVICE_SKIPPED:-}" != "$name" ]; then
    if docker rm -f "$backup_cname" >/dev/null 2>&1; then
      echo "🗑️ [$name] 新容器启动成功，已删除旧容器备份：$backup_cname"
    else
      # 新容器已通过最终健康检查；删除失败不应将成功部署误报为失败，
      # 但必须给出残留容器名称供用户处理。
      DEPLOY_BACKUP_CONTAINER="$backup_cname"
      echo "⚠️ [$name] 新容器启动成功，但旧容器备份未能删除：$backup_cname"
    fi
  fi

  return 0
}

# 删除备份+检查
repo_offer_delete_backup() {
  # 用法：
  # repo_offer_delete_backup "项目名" "$BAK_DIR" "container_name"

  local name="$1"
  local bak="$2"
  local container="$3"

  [ -z "$bak" ] && return 0
  [ ! -d "$bak" ] && return 0

  # 检查容器是否还在挂载 bak
  if [ -n "$container" ]; then
    local m
    m="$(docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$container" 2>/dev/null | grep -F "$bak" || true)"
    if [ -n "$m" ]; then
      echo "⚠️ [$name] 检测到容器仍挂载备份目录：$bak"
      echo "   为安全起见不允许删除。请确认已在正式目录 --force-recreate 重建后再删。"
      return 0
    fi
  fi

  read -r -p "是否删除旧的 [$name] 目录备份？($bak) [y/N]: " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    rm -rf "$bak"
    echo "🗑️ 已删除：$bak"

    local target cleanup_path mounts_found=0 cleanup_deleted=0
    target="${bak%.bak-*}"
    for cleanup_path in "${target}".tmp-* "${target}".next-*; do
      [ -d "$cleanup_path" ] || continue
      if [ -n "$container" ]; then
        local cleanup_mounts
        cleanup_mounts="$(docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$container" 2>/dev/null | grep -F "$cleanup_path" || true)"
        if [ -n "$cleanup_mounts" ]; then
          echo "⚠️ [$name] 检测到容器仍挂载临时/next目录，跳过删除：$cleanup_path"
          mounts_found=1
          continue
        fi
      fi
      rm -rf "$cleanup_path"
      echo "🗑️ 已删除临时/next目录：$cleanup_path"
      cleanup_deleted=1
    done

    [ "$mounts_found" -eq 1 ] && echo "ℹ️ 挂载中的临时/next目录已保留。"
    [ "$cleanup_deleted" -eq 0 ] && [ "$mounts_found" -eq 0 ] && echo "ℹ️ 未发现同应用临时/next目录：${target}.tmp-* / ${target}.next-*"
  else
    echo "ℹ️ 已保留：$bak"
  fi
}

# ========== 公共 Compose 工具 ==========

validate_compose_app_name() {
    local name="$1"
    if [[ ! "$name" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        echo "❌ 名称无效：'$name'。只能使用小写字母、数字、_、-，且必须以字母或数字开头。"
        return 1
    fi
}

# YehBP templates use one service at two spaces and scalar fields at four.
# Keep image names, nested values, comments and similarly named scalars intact.
rename_compose_app_fields() {
    local file="$1" source_service="$2" source_container="$3" source_host="$4" target="$5" tmp
    [ -f "$file" ] || return 1
    tmp="$(mktemp "${file}.names.XXXXXX")" || return 1
    awk -v service="$source_service" -v container="$source_container" \
        -v host="$source_host" -v target="$target" '
        # Match a complete plain/quoted scalar and preserve its formatting.
        function renamed(line, prefix, old, replacement, key, rest, q, token, tail, n) {
            hit = 0
            if (substr(line, 1, length(prefix)) != prefix) return line
            rest = substr(line, length(prefix) + 1)
            q = substr(rest, 1, 1)
            if (q != "\"" && q != sprintf("%c", 39)) q = ""
            token = q old q
            n = length(token)
            if (substr(rest, 1, n) != token) return line
            tail = substr(rest, n + 1)
            if (key ? tail !~ /^:[[:space:]]*(#.*)?$/ : tail !~ /^([[:space:]]+#.*|[[:space:]]*)$/) return line
            hit = 1
            return prefix q replacement q tail
        }
        /^[^[:space:]#]/ {
            renamed($0, "", "services", "services", 1)
            in_services = hit
            in_app = 0
        }
        in_services && /^  [^[:space:]#]/ {
            $0 = renamed($0, "  ", service, target, 1)
            in_app = hit
        }
        in_app && /^    (container_name|hostname):[[:space:]]*/ {
            match($0, /^    (container_name|hostname):[[:space:]]*/)
            prefix = substr($0, 1, RLENGTH)
            old = ($0 ~ /^    container_name:/) ? container : host
            $0 = renamed($0, prefix, old, target, 0)
        }
        { print }
    ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

find_standard_compose_file() {
    local dir="$1" file
    local -a candidates=(compose.yaml compose.yml docker-compose.yaml docker-compose.yml)
    for file in "${candidates[@]}"; do
        [ -f "$dir/$file" ] && { printf '%s' "$file"; return 0; }
    done
    return 1
}

# ========== 功能模块按需加载 ==========

load_system_ops_module() {
    yehbp_load_module "assets/system/ops.sh" "系统运维模块"
}

load_macvlan_module() {
    yehbp_load_module "assets/macvlan/manage.sh" "macvlan 管理模块"
}

load_docker_apps_module() {
    yehbp_load_module "assets/docker-apps/installers.sh" "Docker 应用安装模块"
}

load_portainer_module() {
    yehbp_load_module "assets/portainer/manage.sh" "Portainer 管理模块"
}

load_dockcheck_module() {
    yehbp_load_module "assets/docker-auto-update/manage.sh" "Dockcheck 自动更新模块"
}

load_docker_ops_module() {
    yehbp_load_module "assets/docker-ops/manage.sh" "Docker 运维管理模块"
}

load_mosdns_schedule_asset() {
    yehbp_load_asset "assets/mosdns/schedule.sh" "mosdns 规则计划脚本"
}

# ========== IPTV rtp2httpd ==========

load_rtp2httpd_asset() {
    yehbp_load_asset "assets/iptv/rtp2httpd.sh" "rtp2httpd 功能脚本"
}

manage_rtp2httpd_menu() {
    local choice

    printf '📺 安装/删除/升级 IPTV（rtp2httpd）\n'
    echo "本菜单用于安装和配置 rtp2httpd 直播、回放转发服务。"
    echo "如需获取频道数据并生成播放列表，请参考："
    echo "https://github.com/perryyeh/yehbp/tree/main/assets/iptv#readme"
    echo "演示代码：https://github.com/perryyeh/yehbp/blob/main/assets/iptv/iptv.py"
    echo "该代码已在上海电信环境下测试通过；其他运营商请参考代码自行适配。"
    echo "1）查看已安装信息"
    echo "2）安装/设置 rtp2httpd"
    echo "3）删除配置"
    echo "4）升级rtp2httpd版本"
    echo "5）重启 rtp2httpd 实例"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " choice
    case "$choice" in
        1) load_rtp2httpd_asset && rtp2httpd_show_config ;;
        2) load_rtp2httpd_asset && rtp2httpd_install ;;
        3) load_rtp2httpd_asset && rtp2httpd_delete ;;
        4) load_rtp2httpd_asset && rtp2httpd_upgrade ;;
        5) load_rtp2httpd_asset && rtp2httpd_restart ;;
        *) return 0 ;;
    esac
}

load_mihomo_subscription_asset() {
    yehbp_load_asset "assets/mihomo/subscription.sh" "Mihomo 外部订阅功能脚本"
}

load_native_mihomo_subscription_asset() {
    yehbp_load_asset "assets/mihomo/native-subscription.sh" "原生 Mihomo 订阅功能脚本"
}

manage_mihomo_subscription_menu() {
    local choice

    echo "🔧 Mihomo 外部订阅配置"
    echo "1）添加/修改外部订阅"
    echo "2）立即更新外部订阅"
    echo "3）删除外部订阅（保留当前配置）"
    echo "4）查看订阅更新日志"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " choice
    case "$choice" in
        0|"") return 0 ;;
        1|2|3|4) ;;
        *) echo "❌ 无效选项。"; return 1 ;;
    esac

    echo "ℹ️ 正在加载 Mihomo 外部订阅功能脚本…"
    load_mihomo_subscription_asset || return 1
    case "$choice" in
        1) mihomo_subscription_add_or_replace ;;
        2) mihomo_subscription_manual_update ;;
        3) mihomo_subscription_delete ;;
        4) mihomo_subscription_show_log ;;
    esac
}

manage_native_mihomo_subscription() {
    echo "ℹ️ 正在加载原生 Mihomo 订阅功能脚本…"
    load_native_mihomo_subscription_asset || return 1
    manage_native_mihomo_subscription_menu
}

# ========== 主循环 ==========

install_dependencies || exit $?
show_menu

while true; do
    if ! read -r -p "请选择功能：" choice; then
        echo
        echo "退出脚本。"
        exit 0
    fi
    case $choice in
        0) show_menu; continue ;;
        1) load_system_ops_module && os_info ;;
        2) load_system_ops_module && nic_info ;;
        3) load_system_ops_module && disk_info ;;
        4) if is_openwrt; then echo "💽 格式化磁盘并挂载"; echo "ℹ️ iStoreOS 请使用系统存储管理格式化和挂载磁盘。"; else load_system_ops_module && format_disk; fi ;;
        6) load_docker_ops_module && docker_info ;;
        7) load_docker_ops_module && install_docker ;;
        8) load_macvlan_module && create_macvlan_network ;;
        9) load_macvlan_module && clean_macvlan_network ;;
        60) load_portainer_module && install_portainer ;;
        61) load_portainer_module && install_portainer_agent ;;
        62) load_portainer_module && configure_portainer_agent_secret ;;
        11) load_docker_apps_module && install_librespeed ;;
        14) load_docker_apps_module && install_adguardhome ;;
        19) load_docker_apps_module && mosdns_menu ;;
        20) load_docker_apps_module && install_mihomo ;;
        21) manage_mihomo_subscription_menu ;;
        22) manage_native_mihomo_subscription ;;
        25) load_docker_apps_module && install_ddnsgo ;;
        26) load_docker_apps_module && install_lucky ;;
        65) load_dockcheck_module && manage_dockcheck_auto_update ;;
        66) load_dockcheck_module && run_dockcheck_auto_update_once ;;
        68) load_docker_ops_module && restore_docker_compose_project ;;
        69) load_docker_ops_module && delete_docker_container_and_image ;;
        80) manage_rtp2httpd_menu ;;
        89) manage_socks5_proxy ;;
        90) load_macvlan_module && create_macvlan_bridge ;;
        91) load_macvlan_module && clean_macvlan_bridge ;;
        70) load_docker_ops_module && migrate_docker_datadir ;;
        71) if is_openwrt; then echo "🪵 优化 Docker 日志"; echo "ℹ️ OpenWrt dockerd 日志配置不使用 daemon.json；该功能当前不适用。"; else load_docker_ops_module && optimize_docker_logs; fi ;;
        72) if is_openwrt; then echo "📜 优化 journald 日志"; echo "ℹ️ OpenWrt 使用 logd/logread，不使用 journald；该功能当前不适用。"; else load_system_ops_module && optimize_journald_to_volatile; fi ;;
        99|exit|quit|q) echo "退出脚本。"; exit 0 ;;
        999|del|delete|uninstall|remove|rm) uninstall_yehbp_cli ;;
        *) echo "无效选项，请重新输入。" ;;
    esac
    echo "============================"
done
