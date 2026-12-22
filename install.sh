#!/bin/bash

APP_NAME="yehbp"
APP_TITLE="Yeh Bypass Gateway"
APP_VERSION="2026.12.23.02"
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

yehbp_is_main() {
    [ "${YEHBP_SOURCE_ONLY:-0}" != "1" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]
}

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
        local pull_py=""
        if ! yehbp_checked_asset_path "assets/docker-image-proxy/pull.py" "$staging/pull.py" pull_py; then
            return 1
        fi
        echo "⬇️ 经 SOCKS5 下载镜像：$image ($platform)"
        python3 "$pull_py" "$proxy" "$image" "$staging/image.tar" "$platform" || return 1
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
    local current input normalized ans rc=0

    while true; do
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
        if ! read -r -p "[89 SOCKS5 代理] 请输入要操作的序号（0 返回主菜单）: " ans; then
            echo
            echo "↩️ 已返回主菜单。"
            return "$rc"
        fi
        case "$ans" in
            1)
                read -r -p "请输入 SOCKS5 地址（例如 127.0.0.1:1080 或 socks5://proxy.example:1080）： " input
                normalized="$(normalize_socks5_proxy "$input" 2>/dev/null || true)"
                if [ -z "$normalized" ]; then
                    echo "❌ 地址无效；仅支持无认证的 IP/域名+端口，端口范围为 1-65535。"
                    rc=1
                    continue
                fi
                printf '%s\n' "$input" > "$SOCKS5_PROXY_CONFIG" || { rc=$?; continue; }
                echo "✅ 已保存 SOCKS5 代理：$normalized"
                ;;
            2)
                if [ -e "$SOCKS5_PROXY_CONFIG" ]; then
                    rm -f "$SOCKS5_PROXY_CONFIG" || { rc=$?; continue; }
                    echo "✅ 已删除 SOCKS5 代理配置。"
                else
                    echo "ℹ️ 未找到 SOCKS5 代理配置。"
                fi
                ;;
            0|"")
                echo "↩️ 已返回主菜单。"
                return 0
                ;;
            *)
                echo "❌ 无效选项，请重新输入。"
                continue
                ;;
        esac
        rc=$?
        echo "----------------------------"
    done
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
        assets/mosdns/schedule.sh) printf '%s\n' "29543c741b0e8735536c1d8ed498fa41abab7cb68e289589d48a1577e72093d7" ;;
        assets/mosdns/isp-upstream.sh) printf '%s\n' "9cfa8ec2c6d7cd0bc4bba1a089c9b85283528cc4e61500b6c1151c2bde75caae" ;;
        assets/iptv/rtp2httpd.sh) printf '%s\n' "487e442f013178182b7c2b1569a76ae0763e895631bea1b52a7646a1befba33e" ;;
        assets/mihomo/subscription.sh) printf '%s\n' "ca4268a3e4f9bf6aac819cca5d61783f98d90019d416eb51500a5d1302467f35" ;;
        assets/mihomo/native-subscription.sh) printf '%s\n' "12c18eaef37037c68ec282ffb17518b36fc1a1dc13c27058a7df02136f1b57fc" ;;
        assets/docker-image-proxy/pull.py) printf '%s\n' "25379117c1b90de3a3321167c0fcfc03ab44984aa2e55e9efd9d4f6037d95d63" ;;
        assets/openwrt/macvlan-bridge.init) printf '%s\n' "370d0892ddf7dd137c24d748e78c18c71d2b858db96d3368324037cca284d12e" ;;
        assets/openwrt/99-macvlan-bridge) printf '%s\n' "bc99d00469f4d0572d710b540ebfe2a9f26f30196907179b528b35cef0a2beb3" ;;
        assets/librespeed/compose.yaml) printf '%s\n' "6b904033ed52c3fcdf7200d75af0cc8682010d5eafb2b9178e12e65430454b41" ;;
        assets/librespeed/.env.example) printf '%s\n' "0acefa599cbd2a1c353075dc997f8ca57091d108d4f319d8ee891fc0fefb92e4" ;;
        assets/ddnsgo/compose.host.yaml) printf '%s\n' "74514fc08dc43d3eaff2be7557c4a4189bbce7c759c5092b01eedf8f4d0a2914" ;;
        assets/ddnsgo/compose.macvlan.yaml) printf '%s\n' "aa3ff4bd679d7613d18113a9ec2cd43e33db5f29b105f0c481e10cbff7293959" ;;
        assets/ddnsgo/.env.example) printf '%s\n' "c696cc1a8241a320e7a1f9d83d6e88328c22953e31ecf472f908adef280be362" ;;
        assets/lucky/compose.host.yaml) printf '%s\n' "453ec3b4c3498303003d39a37314cac014f52deab08177b796f8a702295bf9f7" ;;
        assets/lucky/compose.macvlan.yaml) printf '%s\n' "56a1a46ff9e2d88fb462b764c3e66ba1539287b5567b0ead4def93e6fb3cf064" ;;
        assets/lucky/.env.example) printf '%s\n' "572c09674f4491de21c9906b02a38f0925878da83c49d5cb430ea6e592ad9cee" ;;
        assets/mihomo/template/.env.example) printf '%s\n' "29ebfe7d7494a280e7fe3b66242646165f46d477a8e0a5dc9c82fcccf97a0ac2" ;;
        assets/mihomo/template/compose.host.yaml) printf '%s\n' "c98333cca25317b7ed014f83e757ff2eb9c8d756df3cf7e38f589b2d15d53f77" ;;
        assets/mihomo/template/compose.macvlan.yaml) printf '%s\n' "6afc2d3e534228aadaa96178f7806f6a487596c326516f04b63b32bebfe8514b" ;;
        assets/mihomo/template/config.host.yaml) printf '%s\n' "ff7491daf62f1eb729568dca2b9785b295df2957812bc55434ef3c94ac10e425" ;;
        assets/mihomo/template/config.macvlan.yaml) printf '%s\n' "7aac9c8dfe90a1fe9027648f7c00ae566d3c2e3de65c49b69f321562b9b2abfa" ;;
        assets/mihomo/template/entrypoint.sh) printf '%s\n' "d0d977282d46b6174fcc38004f8f189b297dda86097e6d010d439d52e5741757" ;;
        assets/mihomo/template/entrypoint.d/10-network-policy.sh) printf '%s\n' "481732b31d0b83647ef707358b7a1c8433cfe4e7bb997818abe25f5c4a3a839c" ;;
        assets/mihomo/template/entrypoint.d/30-subscription-schedule.sh) printf '%s\n' "aff4072794ca20bd8b51a547d83dbb1137f8d5e064bbcf861ce50b1547959586" ;;
        assets/mihomo/template/server.crt) printf '%s\n' "b54cb5ef3994c205450ecc2c296e6f815cdce8c37a8256e163a232057e086d99" ;;
        assets/mihomo/template/server.key) printf '%s\n' "b5af36f5da76bbb80231c2b1bafb36068db0d9479a36704c6de574c1d45b1e58" ;;
        assets/mihomo/template/subscription.host.yaml) printf '%s\n' "95195f486d47dd8c859161716e0e0af151f4a2e67b5d55ec82025fd86131c774" ;;
        assets/mihomo/template/subscription.macvlan.yaml) printf '%s\n' "dafb278639a32e22b76d5f47db22984a65ca3262a4363daaace2f347771ab880" ;;
        assets/mihomo/template/subscription.sh) printf '%s\n' "733383351bdb9ab249c0fb447aff572bd3b67448ee63abeef6a6ce20797db70d" ;;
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
        echo "❌ 缺少 sha256sum / shasum，无法校验远程脚本完整性：${rel}" >&2
        return 1
    }
    if [ "$actual" != "$expected" ]; then
        echo "❌ 远程脚本 SHA-256 校验失败：${rel}（期望 ${expected}，实际 ${actual}）" >&2
        return 1
    fi
}

# 取得可 source 或执行的资产路径，写入调用方变量 $3。
# 本地仓库优先；否则下载到 $2，并按清单做 SHA-256 校验。
# 不要删除返回的本地路径。$3 不能与本函数的局部变量同名。
# 返回 1 表示下载失败，返回 2 表示校验失败（目标文件已删除）。
yehbp_checked_asset_path() {
    local rel="$1"
    local dest="$2"
    local outvar="$3"
    local _yehbp_asset_resolved=""
    if _yehbp_asset_resolved="$(yehbp_local_asset_path "$rel")"; then
        printf -v "$outvar" '%s' "$_yehbp_asset_resolved"
        return 0
    fi
    [ -n "$dest" ] || return 1
    if ! download_yehbp_asset "$rel" "$dest"; then
        return 1
    fi
    if declare -F yehbp_verify_asset_sha256 >/dev/null 2>&1; then
        if ! yehbp_verify_asset_sha256 "$rel" "$dest"; then
            rm -f -- "$dest"
            return 2
        fi
    fi
    printf -v "$outvar" '%s' "$dest"
}

# 安装已校验资产：写到目标目录的临时文件，chmod 后原子 mv。
yehbp_install_checked_asset() {
    local rel="$1"
    local dest="$2"
    local mode="${3:-0755}"
    local asset_path=""
    local stage=""
    stage="$(mktemp "$(dirname -- "$dest")/.$(basename -- "$dest").XXXXXX")" || return 1
    if ! yehbp_checked_asset_path "$rel" "$stage" asset_path; then
        rm -f -- "$stage"
        return 1
    fi
    if [ "$asset_path" != "$stage" ]; then
        if ! cp -f -- "$asset_path" "$stage"; then
            rm -f -- "$stage"
            return 1
        fi
    fi
    if ! chmod "$mode" "$stage" || ! mv -f -- "$stage" "$dest"; then
        rm -f -- "$stage"
        return 1
    fi
}

# 优先加载本地仓库对应 assets 文件（开发/测试无网络依赖）；
# 独立安装为 /usr/local/bin/yehbp 时自动通过 RAW_ASSET_BASE 下载并做完整性和语法校验。
yehbp_load_asset() {
    local rel="$1" label="${2:-$1}" asset_path="" asset="" rc=0 status=0
    asset="$(mktemp "${TMPDIR:-/tmp}/yehbp-asset.XXXXXX")" || return 1
    yehbp_checked_asset_path "$rel" "$asset" asset_path
    status=$?
    if [ "$status" -ne 0 ]; then
        rm -f -- "$asset"
        if [ "$status" -eq 1 ]; then
            echo "❌ ${label} 下载失败。"
        fi
        return 1
    fi
    if [ "$asset_path" != "$asset" ]; then
        rm -f -- "$asset"
        if ! bash -n "$asset_path"; then
            echo "❌ ${label} 语法检查失败：$asset_path"
            return 1
        fi
        # shellcheck disable=SC1090
        . "$asset_path"
        return $?
    fi
    if ! bash -n "$asset"; then
        echo "❌ ${label} 语法检查失败。"
        rm -f -- "$asset"
        return 1
    fi
    # shellcheck disable=SC1090
    . "$asset"
    rc=$?
    rm -f -- "$asset"
    return "$rc"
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
if yehbp_is_main && [ -x "$INSTALL_BIN" ]; then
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

if yehbp_is_main; then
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
fi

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

if yehbp_is_main; then
    echo "⚠️ 请以 root 权限运行 ${APP_TITLE}"
fi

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

yehbp_app_asset_files() {
  case "$1" in
    librespeed)
      printf '%s\n' compose.yaml .env.example
      ;;
    ddnsgo|lucky)
      printf '%s\n' compose.host.yaml compose.macvlan.yaml .env.example
      ;;
    mihomo/template)
      printf '%s\n' \
        .env.example \
        compose.host.yaml \
        compose.macvlan.yaml \
        config.host.yaml \
        config.macvlan.yaml \
        entrypoint.sh \
        entrypoint.d/10-network-policy.sh \
        entrypoint.d/30-subscription-schedule.sh \
        server.crt \
        server.key \
        subscription.host.yaml \
        subscription.macvlan.yaml \
        subscription.sh
      ;;
    *)
      return 1
      ;;
  esac
}

yehbp_app_asset_mode() {
  case "$1" in
    *.sh) printf '%s\n' 0755 ;;
    server.key) printf '%s\n' 0600 ;;
    *) printf '%s\n' 0644 ;;
  esac
}

repo_stage_yehbp_assets() {
  local name="$1"
  local base="$2"
  local subdir="$3"
  local dir_name="$4"
  local ts; ts="$(date +%Y%m%d-%H%M%S)"
  local file rel tmp=""
  local -a files=()

  TARGET_DIR="${base%/}/${dir_name}"
  WORK_DIR=""
  NEED_SWITCH=0
  NEXT_DIR=""
  BAK_DIR=""

  while IFS= read -r file; do
    [ -n "$file" ] && files+=("$file")
  done < <(yehbp_app_asset_files "$subdir")

  if [ "${#files[@]}" -eq 0 ]; then
    echo "❌ [$name] 未知内置资产目录：$subdir"
    return 1
  fi

  tmp="${base%/}/${dir_name}.tmp-${ts}"
  rm -rf "$tmp" 2>/dev/null || true
  mkdir -p "$tmp" || return 1

  if [ -d "$TARGET_DIR" ]; then
    echo "🔄 [$name] 检测到现有目录：${TARGET_DIR}（使用内置模板部署 next）"
    NEXT_DIR="${base%/}/${dir_name}.next-${ts}"
    BAK_DIR="${base%/}/${dir_name}.bak-${ts}"
    rm -rf "$NEXT_DIR" 2>/dev/null || true
  else
    echo "⬇️ [$name] 首次部署，使用内置模板初始化目录：${TARGET_DIR}"
  fi

  local mode
  for file in "${files[@]}"; do
    rel="assets/${subdir}/${file}"
    mode="$(yehbp_app_asset_mode "$file")"
    if ! mkdir -p "$(dirname -- "$tmp/${file}")" || \
       ! yehbp_install_checked_asset "$rel" "$tmp/${file}" "$mode"; then
      rm -rf "$tmp" 2>/dev/null || true
      [ -n "$NEXT_DIR" ] && rm -rf "$NEXT_DIR" 2>/dev/null || true
      echo "❌ [$name] 内置模板获取失败（${rel}），保留现状避免断服"
      return 1
    fi
  done

  if [ -d "$TARGET_DIR" ]; then
    if mv "$tmp" "$NEXT_DIR"; then
      WORK_DIR="$NEXT_DIR"
      NEED_SWITCH=1
      echo "✅ [$name] next 目录已准备：$NEXT_DIR"
      return 0
    fi
    rm -rf "$tmp" "$NEXT_DIR" 2>/dev/null || true
    echo "❌ [$name] 准备 next 目录失败，保留现状避免断服"
    return 1
  fi

  if mv "$tmp" "$TARGET_DIR"; then
    WORK_DIR="$TARGET_DIR"
    NEED_SWITCH=0
    return 0
  fi

  rm -rf "$tmp" 2>/dev/null || true
  echo "❌ [$name] 初始化目标目录失败：$TARGET_DIR"
  return 1
}

# 仓库更新
repo_stage_update() {
  local name="$1"
  local base="$2"
  local repo_url="$3"
  local dir_name="$4"

  case "$repo_url" in
    yehbp-assets://*)
      repo_stage_yehbp_assets "$name" "$base" "${repo_url#yehbp-assets://}" "$dir_name"
      return $?
      ;;
  esac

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

# ========== 系统信息、磁盘格式化与 journald 运维 ==========

os_info() { echo "🖥️ 显示操作系统信息"; cat /etc/os-release; }

nic_info() { echo "🌐 显示网卡信息"; ip addr; }

disk_info() { echo "💾 显示磁盘信息"; lsblk -o NAME,SIZE,FSTYPE,UUID,MOUNTPOINT; }

format_disk_is_block_device() {
    [ -b "$1" ]
}

format_disk_partition_path() {
    local disk_path="$1"
    if [[ "$disk_path" =~ [0-9]$ ]]; then
        printf '%sp1\n' "$disk_path"
    else
        printf '%s1\n' "$disk_path"
    fi
}

format_disk() {
    local disk_name disk_path confirm lsblk_out line blk_name blk_type blk_mnt
    local part part_num part_path mountpoint mount_dir uuid i
    local fstab_file="${YEHBP_FSTAB_PATH:-/etc/fstab}"
    local -a mounted_entries=() parts=()

    echo "💽 格式化磁盘并挂载"
    echo "📝 当前磁盘列表："
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT

    read -r -p "请输入需要格式化的磁盘名称（例如 sda 或 nvme0n1，不含 /dev/；回车退出）: " disk_name || return 1
    if [ -z "$disk_name" ]; then
        echo "ℹ️ 已取消格式化。"
        return 0
    fi
    if [[ ! "$disk_name" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$disk_name" == *..* ]]; then
        echo "❌ 无效磁盘名称：$disk_name"
        return 1
    fi
    disk_path="/dev/$disk_name"

    if ! format_disk_is_block_device "$disk_path"; then
        echo "❌ 磁盘 $disk_path 不存在或不是块设备，退出"
        return 1
    fi

    lsblk_out="$(lsblk -rn -o NAME,TYPE,MOUNTPOINT "$disk_path" 2>/dev/null)" || {
        echo "❌ 无法读取磁盘 $disk_path 的分区与挂载信息，退出"
        return 1
    }
    [ -n "$lsblk_out" ] || {
        echo "❌ 未能获取磁盘 $disk_path 的块设备信息，退出"
        return 1
    }

    while IFS= read -r line; do
        [ -n "$line" ] || continue
        blk_name="" blk_type="" blk_mnt=""
        read -r blk_name blk_type blk_mnt <<< "$line"
        if [ -n "$blk_mnt" ]; then
            mounted_entries+=("${blk_name}(${blk_mnt})")
        fi
        if [ "$blk_name" != "$disk_name" ] && [ "$blk_type" = "part" ]; then
            parts+=("$blk_name")
        fi
    done <<< "$lsblk_out"

    if [ "${#mounted_entries[@]}" -gt 0 ]; then
        echo "❌ 检测到磁盘 $disk_path 存在已挂载分区或卷，请先卸载后再格式化：${mounted_entries[*]}"
        return 1
    fi

    echo "🔍 选择的磁盘信息："
    lsblk "$disk_path"

    read -r -p "⚠️ 警告：磁盘 $disk_path 数据将被清除，确认格式化？(y/n): " confirm || return 1
    if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
        echo "❌ 操作取消"
        return 1
    fi

    if [ "${#parts[@]}" -gt 0 ]; then
        echo "🔧 删除磁盘上已有分区..."
        for part in "${parts[@]}"; do
            sudo wipefs -a "/dev/$part" || {
                echo "❌ 清除分区签名失败：/dev/$part"
                return 1
            }
            if [[ "$part" =~ ([0-9]+)$ ]]; then
                part_num="${BASH_REMATCH[1]}"
                sudo parted -s "$disk_path" rm "$part_num" || {
                    echo "❌ 删除分区失败：$part"
                    return 1
                }
            fi
        done
    fi

    echo "💽 创建新分区并格式化 ext4"
    sudo parted -s "$disk_path" mklabel gpt || {
        echo "❌ 创建 GPT 分区表失败：$disk_path"
        return 1
    }
    sudo parted -s "$disk_path" mkpart primary ext4 0% 100% || {
        echo "❌ 创建分区失败：$disk_path"
        return 1
    }

    if command -v partprobe >/dev/null 2>&1; then
        sudo partprobe "$disk_path" 2>/dev/null || true
    fi
    if command -v udevadm >/dev/null 2>&1; then
        sudo udevadm settle 2>/dev/null || true
    fi

    part_path="$(format_disk_partition_path "$disk_path")"
    for i in 1 2 3 4 5; do
        format_disk_is_block_device "$part_path" && break
        sleep 1
    done
    if ! format_disk_is_block_device "$part_path"; then
        echo "❌ 未检测到新建分区设备：$part_path"
        return 1
    fi

    sudo mkfs.ext4 -F "$part_path" || {
        echo "❌ 格式化 ext4 失败：$part_path"
        return 1
    }

    mountpoint="$(lsblk -rn -o MOUNTPOINT "$part_path" 2>/dev/null | head -n1)"
    if [ -n "$mountpoint" ]; then
        echo "✅ 分区已挂载到：$mountpoint"
        return 0
    fi

    read -r -p "📁 请输入挂载目录（例如 /data）： " mount_dir || return 1
    if [ -z "$mount_dir" ] || [[ "$mount_dir" != /* ]] || [ "$mount_dir" = "/" ] || [[ "$mount_dir" == *[[:space:]]* ]]; then
        echo "❌ 挂载目录无效：$mount_dir（需为非根目录、无空白字符的绝对路径；未写入 ${fstab_file}）"
        return 1
    fi

    if [ ! -d "$mount_dir" ]; then
        sudo mkdir -p "$mount_dir" || {
            echo "❌ 创建挂载目录失败：$mount_dir"
            return 1
        }
    fi

    echo "🔗 挂载分区到 $mount_dir"
    sudo mount "$part_path" "$mount_dir" || {
        echo "❌ 挂载分区失败：$part_path -> $mount_dir（未写入 ${fstab_file}）"
        return 1
    }

    uuid="$(sudo blkid -s UUID -o value "$part_path" 2>/dev/null)" || {
        echo "❌ 读取分区 UUID 失败：$part_path（未写入 ${fstab_file}）"
        return 1
    }
    if [ -z "$uuid" ]; then
        echo "❌ 分区 UUID 为空：$part_path（未写入 ${fstab_file}）"
        return 1
    fi

    printf 'UUID=%s %s ext4 defaults,nofail 0 2\n' "$uuid" "$mount_dir" | sudo tee -a "$fstab_file" >/dev/null || {
        echo "❌ 写入 ${fstab_file} 失败。"
        return 1
    }

    echo "✅ 格式化并挂载完成：$part_path -> $mount_dir"
    echo "🔒 永久挂载已添加到 ${fstab_file}，重启后自动挂载"
}

journald_extract_effective_storage() {
    awk '
        /^[[:space:]]*\[/ {
            in_journal = ($0 ~ /^[[:space:]]*\[Journal\][[:space:]]*$/)
            next
        }
        in_journal && /^[[:space:]]*Storage[[:space:]]*=/ {
            val = $0
            sub(/^[[:space:]]*Storage[[:space:]]*=[[:space:]]*/, "", val)
            sub(/[[:space:]]*$/, "", val)
            last = val
        }
        END { if (last != "") print last }
    '
}

# =====================
#  功能 72：优化 systemd-journald（日志只写内存）
# =====================
optimize_journald_to_volatile() {
    local CONF="${YEHBP_JOURNALD_CONF:-/etc/systemd/journald.conf}"
    local DROPIN_DIR="${YEHBP_JOURNALD_DROPIN_DIR:-/etc/systemd/journald.conf.d}"
    local DROPIN_FILE="${DROPIN_DIR}/volatile.conf"
    local JOURNAL_DIR="${YEHBP_JOURNALD_PERSISTENT_DIR:-/var/log/journal}"
    local BACKUP_SUFFIX dropin_existed=0 dropin_backup="" journal_backup=""
    local STORAGE="" DISK_USAGE="" conf_file
    local -a fallback_files=()

    echo "📜 优化 journald 日志"
    if [ -z "${BASH_VERSION:-}" ]; then
        echo "❌ 请使用 bash 运行此功能。"
        return 1
    fi
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "请以 root 权限运行（sudo bash $0）"
        return 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "未检测到 systemctl，无法配置 journald。"
        return 1
    fi
    if ! command -v journalctl >/dev/null 2>&1; then
        echo "未检测到 journalctl，无法检查 journald 状态。"
        return 1
    fi

    BACKUP_SUFFIX="$(date +%Y%m%d-%H%M%S)"

    # 备份主配置（如果存在）
    if [[ -f "$CONF" ]]; then
        cp -a "$CONF" "${CONF}.bak-${BACKUP_SUFFIX}" || return 1
        echo "🧩 已备份 $CONF 为 ${CONF}.bak-${BACKUP_SUFFIX}"
    fi

    # 备份已有 drop-in（用于重启失败回滚）
    if [[ -f "$DROPIN_FILE" ]]; then
        dropin_backup="${DROPIN_FILE}.bak-${BACKUP_SUFFIX}-$$"
        cp -a "$DROPIN_FILE" "$dropin_backup" || return 1
        dropin_existed=1
    fi

    # 写入 drop-in（推荐：避免主配置被包更新覆盖）
    mkdir -p "$DROPIN_DIR" || { [ -n "$dropin_backup" ] && rm -f "$dropin_backup"; return 1; }
    if ! cat > "$DROPIN_FILE" <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=32M
SystemMaxUse=0
EOF
    then
        echo "❌ 写入 $DROPIN_FILE 失败。"
        if [ "$dropin_existed" -eq 1 ]; then
            mv "$dropin_backup" "$DROPIN_FILE" 2>/dev/null || true
        else
            rm -f "$DROPIN_FILE"
        fi
        return 1
    fi
    echo "✅ 已写入 $DROPIN_FILE（Storage=volatile）"

    # 先将持久化日志目录移至临时备份，待 journald 重启成功后再删除
    if [[ -d "$JOURNAL_DIR" ]]; then
        journal_backup="${JOURNAL_DIR}.bak-${BACKUP_SUFFIX}-$$"
        if ! mv "$JOURNAL_DIR" "$journal_backup"; then
            echo "❌ 暂存备份 $JOURNAL_DIR 失败，正在回滚 drop-in。"
            if [ "$dropin_existed" -eq 1 ]; then
                mv "$dropin_backup" "$DROPIN_FILE" 2>/dev/null || true
            else
                rm -f "$DROPIN_FILE"
            fi
            return 1
        fi
    fi

    # 重启 journald 使配置生效；失败则回滚 drop-in 并恢复原持久化目录
    if ! systemctl restart systemd-journald; then
        echo "❌ journald 重启失败，正在回滚配置并恢复原日志目录..."
        if [ "$dropin_existed" -eq 1 ]; then
            mv "$dropin_backup" "$DROPIN_FILE" 2>/dev/null || echo "⚠️ 恢复 $DROPIN_FILE 失败，备份在：$dropin_backup"
        else
            rm -f "$DROPIN_FILE"
        fi
        if [ -n "$journal_backup" ] && [ -d "$journal_backup" ]; then
            rm -rf "$JOURNAL_DIR" 2>/dev/null || true
            mv "$journal_backup" "$JOURNAL_DIR" 2>/dev/null || echo "⚠️ 恢复 $JOURNAL_DIR 失败，备份在：$journal_backup"
        fi
        echo "❌ journald 重启失败，请查看：journalctl -u systemd-journald --no-pager -n 200"
        return 1
    fi

    if [ -n "$journal_backup" ] && [ -d "$journal_backup" ]; then
        rm -rf "$journal_backup" || echo "⚠️ 删除持久化日志临时备份失败：$journal_backup"
        echo "🧹 已删除 ${JOURNAL_DIR}（禁用持久化日志目录）"
    fi
    [ -n "$dropin_backup" ] && rm -f "$dropin_backup"

    # 优先使用 systemd-analyze cat-config 核验最终生效配置，无该工具时回退解析主配置与 drop-in
    if command -v systemd-analyze >/dev/null 2>&1; then
        STORAGE="$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null | journald_extract_effective_storage || true)"
    fi
    if [ -z "$STORAGE" ]; then
        [ -f "$CONF" ] && fallback_files+=("$CONF")
        if [ -d "$DROPIN_DIR" ]; then
            for conf_file in "$DROPIN_DIR"/*.conf; do
                [ -f "$conf_file" ] && fallback_files+=("$conf_file")
            done
        fi
        if [ "${#fallback_files[@]}" -gt 0 ]; then
            STORAGE="$(cat "${fallback_files[@]}" 2>/dev/null | journald_extract_effective_storage || true)"
        fi
    fi
    DISK_USAGE="$(journalctl --disk-usage 2>/dev/null || true)"

    echo "🔎 journald 生效 Storage：${STORAGE:-未知}"
    echo "🔎 journald 当前占用（含内存日志）：${DISK_USAGE:-未知}"

    local ok=1
    if [[ "$STORAGE" != "volatile" ]]; then
        echo "⚠️ 警告：生效 Storage 不是 volatile（当前：${STORAGE:-未知}），可能仍会写盘。请检查 $DROPIN_FILE 是否被更高优先级 drop-in 覆盖。"
        ok=0
    fi
    if [[ -d "$JOURNAL_DIR" ]]; then
        echo "⚠️ 警告：仍检测到持久化日志目录 ${JOURNAL_DIR}，请确认未重新生成。"
        ok=0
    fi
    if [ "$ok" -eq 1 ]; then
        echo "✅ journald 已切换为内存日志（重启后日志会清空）。"
        return 0
    fi
    return 1
}

# ========== macvlan 网络与 bridge 管理 ==========

# ========== 1. 创建 macvlan 网络 ==========
create_macvlan_network() {
  echo "🔧 开始创建 macvlan 网络"

  # 1) 列出所有可能作为 parent 的接口（不过滤 ovs/bridge；只排除明显不可用的）
  local -a interfaces=()
  local iface net parent
  while IFS= read -r iface; do
    case "$iface" in
      # 明确排除：容器/隧道/虚拟/内核专用
      lo|docker0|docker*|br-[0-9a-f][0-9a-f]*|virbr*|veth*|mvbr*|tun*|tap*|wg*|tailscale*|zt*|ifb*|dummy*|gre*|gretap*|ip6gre*|sit*|macvtap*|kube*|cni*|flannel*|calico*|ovs-system* )
        continue
        ;;
      *)
        interfaces+=("$iface")
        ;;
    esac
  done < <(ls /sys/class/net)

  if [ ${#interfaces[@]} -eq 0 ]; then
    echo "❌ 未找到可用的网卡/接口。"
    return 1
  fi

  # 新版 Bash 使用关联数组预先索引；Bash 3.2 使用按接口查询的兼容路径。
  if bash_supports_associative_arrays; then
    declare -A MACVLAN_BY_PARENT
    while IFS= read -r net; do
      parent="$(docker network inspect "$net" -f '{{.Options.parent}}' 2>/dev/null)"
      [ -n "$parent" ] && MACVLAN_BY_PARENT["$parent"]+="$net "
    done < <(docker network ls --filter driver=macvlan --format '{{.Name}}')
  fi

  echo "请选择 parent 接口（可选物理口 / VLAN 子接口 / OVS bridge 口）："
  local i ip4 ip6 macvlans
  for i in "${!interfaces[@]}"; do
    iface="${interfaces[$i]}"

    ip4="$(ip -4 addr show "$iface" 2>/dev/null | awk '/ inet /{print $2}' | head -n1)"
    ip6="$(ip -6 addr show "$iface" 2>/dev/null | awk '/ inet6 / && $2 ~ /^fd/{print $2}' | head -n1)"

    if bash_supports_associative_arrays; then
      macvlans="${MACVLAN_BY_PARENT[$iface]}"
    else
      macvlans="$(macvlan_networks_for_parent "$iface")"
    fi
    echo "$((i + 1))）$iface  IPv4: ${ip4:-无}  ULA: ${ip6:-无}"
    if [ -n "$macvlans" ]; then
      echo "    ↳ 已存在 macvlan: $macvlans"
    fi
  done
  echo "0）返回"

  local netcard_index networkcard
  read -r -p "请输入要操作的序号: " netcard_index

  # 直接回车：退出（不报错）
  if [ -z "$netcard_index" ]; then
    echo "退出 macvlan 创建。"
    return 0
  fi

  if [[ ! "$netcard_index" =~ ^[0-9]+$ ]] || [ "$netcard_index" -lt 1 ] || [ "$netcard_index" -gt "${#interfaces[@]}" ]; then
    echo "退出 macvlan 创建。"
    return 0
  fi
  networkcard="${interfaces[$((netcard_index - 1))]}"
  [ -n "$networkcard" ] || { echo "❌ 未能获取网卡名称"; return 1; }
  echo "选择的 parent 接口: $networkcard"

  # ========= VLAN 处理 =========
  local vlan_id="" vlan_iface="" vlan_suffix="" parent_iface=""
  if [[ "$networkcard" != *.* ]]; then
    read -r -p "是否为 macvlan 使用 VLAN ID？直接回车表示不使用，输入 VLAN ID（例如 88）: " vlan_id
    if [ -n "$vlan_id" ]; then
      if ! [[ "$vlan_id" =~ ^[0-9]+$ ]] || [ "$vlan_id" -lt 1 ] || [ "$vlan_id" -gt 4094 ]; then
        echo "❌ VLAN ID 无效：$vlan_id"
        return 1
      fi

      vlan_iface="${networkcard}.${vlan_id}"
      echo "🔧 将使用 VLAN 子接口: $vlan_iface (parent: $networkcard, VLAN ID: $vlan_id)"

      if ! ip link show "$vlan_iface" >/dev/null 2>&1; then
        sudo ip link add link "$networkcard" name "$vlan_iface" type vlan id "$vlan_id" || {
          echo "❌ 创建 VLAN 接口失败：$vlan_iface"
          return 1
        }
      fi
      sudo ip link set "$vlan_iface" up || true
      networkcard="$vlan_iface"
    fi
  else
    vlan_suffix="${networkcard#*.}"
    if [[ "$vlan_suffix" =~ ^[0-9]+$ ]]; then
      vlan_id="$vlan_suffix"
    fi
    echo "ℹ️ 检测到带 VLAN 的接口: $networkcard (推测 VLAN ID: ${vlan_id:-未知})"
  fi
  # ========= VLAN 处理结束 =========

  # ========= IPv4：先网关，再算 CIDR & range =========
  local ip="" gateway="" cidr="" iprange="" subnet4="" iprangev4="" suggest_gateway="" suggest_prefixlen="" prefixlen="" auto_cidr=""
  ip="$(ip -4 addr show "$networkcard" 2>/dev/null | awk '/ inet /{print $2}' | head -n1 | cut -d'/' -f1)"

  if [ -n "$ip" ]; then
    # 接口本身有 IP：建议用该接口的前缀长度；网关优先取该接口路由到默认的下一跳
    local cidr_from_iface gw_from_iface
    cidr_from_iface="$(get_subnet_v4 "$ip" "$networkcard")"
    gw_from_iface="$(ip -4 route show default dev "$networkcard" 2>/dev/null | awk '{print $3; exit}')"
    if [ -z "$gw_from_iface" ] && is_openwrt; then
      gw_from_iface="$(get_openwrt_iface_gateway_v4 "$networkcard" || true)"
    fi
    suggest_gateway="$gw_from_iface"
    suggest_prefixlen="${cidr_from_iface#*/}"
  else
    echo "⚠️ 未在接口 $networkcard 上检测到 IPv4 地址（VLAN/bridge 接口通常没有 IP）"

    parent_iface="${networkcard%%.*}"
    local parent_ip parent_cidr parent_mask p1 p2 p3 p4 third_octet
    parent_ip="$(ip -4 addr show "$parent_iface" 2>/dev/null | awk '/ inet /{print $2}' | head -n1 | cut -d'/' -f1)"

    if [ -n "$parent_ip" ]; then
      parent_cidr="$(get_subnet_v4 "$parent_ip" "$parent_iface")"
      parent_mask="${parent_cidr#*/}"
      IFS='.' read -r p1 p2 p3 p4 <<< "${parent_cidr%/*}"

      if [ -n "$vlan_id" ]; then
        third_octet="$vlan_id"
        suggest_prefixlen="24"
      else
        third_octet="$p3"
        suggest_prefixlen="$parent_mask"
      fi

      suggest_gateway="${p1}.${p2}.${third_octet}.1"
      echo "👉 已根据 trunk 接口 $parent_iface 推算推荐 IPv4 网关：$suggest_gateway"
      echo "👉 推荐前缀长度：/$suggest_prefixlen"
    else
      echo "❌ trunk 接口 $parent_iface 也没有 IPv4，无法推算，需要手动输入网关和网段。"
    fi
  fi

  if [ -n "$suggest_gateway" ]; then
    read -r -p "请输入 IPv4 网关 (回车使用推荐 $suggest_gateway): " gateway
    [ -z "$gateway" ] && gateway="$suggest_gateway"
  else
    read -r -p "请输入 IPv4 网关 (例如 10.88.0.1): " gateway
  fi

  [ -n "$gateway" ] || { echo "❌ IPv4 网关不能为空。"; return 1; }

  prefixlen="${suggest_prefixlen:-24}"
  auto_cidr="${gateway%.*}.0/${prefixlen}"

  echo "👉 已根据 IPv4 网关 $gateway 推算推荐子网：$auto_cidr"
  read -r -p "请输入 macvlan IPv4 子网CIDR (回车使用推荐 $auto_cidr): " cidr
  [ -z "$cidr" ] && cidr="$auto_cidr"

  local default_iprange
  default_iprange="$(default_macvlan_ipv4_range "$cidr")" || {
    echo "❌ 无法根据 IPv4 CIDR 推算 macvlan IPRange：$cidr"
    return 1
  }
  echo "⚠️ 提示：IPRange 应为 macvlan 专用网段（建议 /24 或更小），不要与 DHCP/静态地址重叠。"
  read -r -p "请输入 macvlan IPv4 range (回车使用 $default_iprange): " iprange
  [ -z "$iprange" ] && iprange="$default_iprange"

  iprangev4="$(echo "$iprange" | cut -d'/' -f1)"
  subnet4="$(echo "$iprange" | cut -d'/' -f2)"

  # ========= IPv6：优先读取选中接口；无完整信息才按 IPv4 网关推导 =========
  local gateway6="" cidr6="" iprange6="" subnet6="" iprangev6_prefix="" iprange6_default=""
  local ipv6_info_iface="" iface6_addr="" iface6_gateway="" iface6_cidr=""

  # VLAN 子接口通常没有地址/默认路由；此时回退其物理 parent。
  ipv6_info_iface="$networkcard"
  iface6_addr="$(get_iface_ipv6_addr "$ipv6_info_iface")"
  iface6_gateway="$(get_iface_ipv6_gateway "$ipv6_info_iface")"
  [ -n "$iface6_addr" ] && iface6_cidr="$(get_subnet_v6 "$iface6_addr" "$ipv6_info_iface")"

  if { [ -z "$iface6_addr" ] || [ -z "$iface6_gateway" ] || [ -z "$iface6_cidr" ]; } && [[ "$networkcard" == *.* ]]; then
    parent_iface="${networkcard%%.*}"
    local parent6_addr parent6_gateway parent6_cidr
    parent6_addr="$(get_iface_ipv6_addr "$parent_iface")"
    parent6_gateway="$(get_iface_ipv6_gateway "$parent_iface")"
    parent6_cidr=""
    [ -n "$parent6_addr" ] && parent6_cidr="$(get_subnet_v6 "$parent6_addr" "$parent_iface")"
    if [ -n "$parent6_addr" ] && [ -n "$parent6_gateway" ] && [ -n "$parent6_cidr" ]; then
      ipv6_info_iface="$parent_iface"
      iface6_addr="$parent6_addr"
      iface6_gateway="$parent6_gateway"
      iface6_cidr="$parent6_cidr"
    fi
  fi

  local interface_ipv6_available=0 derived_gateway6="" derived_cidr6="" ipv6_mode=""
  # Docker IPAM gateway must be an address inside the configured subnet; an RA
  # link-local next hop cannot be passed as --gateway.
  if [ -n "$iface6_addr" ] && [ -n "$iface6_cidr" ] && [ -n "$iface6_gateway" ] && [[ "$iface6_gateway" != fe80:* ]]; then
    interface_ipv6_available=1
  fi

  local prefix6
  prefix6="$(ipv4_to_ipv6_prefix "$gateway")"
  derived_gateway6="${prefix6}::1"
  derived_cidr6="${prefix6}::/64"

  echo "请选择 macvlan IPv6 配置："
  if [ "$interface_ipv6_available" -eq 1 ]; then
    echo "  1）使用接口 $ipv6_info_iface：网关 $iface6_gateway，子网 $iface6_cidr"
  else
    echo "  1）使用接口 IPv6 信息（不可用：未读取到可供 Docker IPAM 使用的非 fe80:: 网关）"
  fi
  echo "  2）按 IPv4 网关推导 Docker ULA：网关 $derived_gateway6，子网 $derived_cidr6"
  echo "  3）手动输入 IPv6 网关、CIDR 与 range"
  echo "  4）不启用 macvlan IPv6"
  echo "  0）返回"
  read -r -p "请输入要操作的序号（回车默认 2）: " ipv6_mode
  case "$ipv6_mode" in
    ""|2)
      gateway6="$derived_gateway6"
      cidr6="$derived_cidr6"
      ;;
    1)
      if [ "$interface_ipv6_available" -ne 1 ]; then
        echo "❌ 未读取到可供 Docker IPAM 使用的接口 IPv6 网关；请使用 2、3 或 4。"
        return 1
      fi
      gateway6="$iface6_gateway"
      cidr6="$iface6_cidr"
      ;;
    3)
      read -r -p "请输入 IPv6 网关: " gateway6
      [ -n "$gateway6" ] && [[ "$gateway6" != fe80:* ]] || { echo "❌ IPv6 网关无效。"; return 1; }
      read -r -p "请输入 IPv6 子网CIDR: " cidr6
      [ -n "$cidr6" ] || { echo "❌ IPv6 子网CIDR不能为空。"; return 1; }
      ;;
    4|n|N)
      gateway6=""
      cidr6=""
      ;;
    0)
      return 0
      ;;
    *)
      echo "❌ 无效的 IPv6 选择：$ipv6_mode"
      return 1
      ;;
  esac

  if [ -z "$gateway6" ]; then
    cidr6=""; iprange6=""; subnet6=""; iprangev6_prefix=""
  else
    iprange6_default="$cidr6"
    if [[ "$ipv6_mode" == "" || "$ipv6_mode" == "2" ]]; then
      iprange6_default="$(derive_ipv6_iprange_from_ipv4 "$iprange" "$cidr6")" || {
        echo "❌ 无法根据 IPv4 IPRange 推导 IPv6 IPRange：$iprange"
        return 1
      }
      echo "👉 根据 IPv4 IPRange $iprange 推导 IPv6 IPRange：$iprange6_default"
    fi
    echo "👉 IPv6 网关：$gateway6"
    echo "👉 IPv6 子网CIDR：$cidr6"
    echo "⚠️ 提示：IPv6 IPRange 将同时作为 Docker 分配范围、bridge IPv6 地址范围和宿主机 bridge 路由范围。"
    echo "⚠️ 手动输入优先；如与 parent 接口现有 RA/on-link 前缀重叠，请确认该路由设计符合预期。"
    read -r -p "请输入 macvlan IPv6 range (回车使用 $iprange6_default): " iprange6
    [ -z "$iprange6" ] && iprange6="$iprange6_default"

    subnet6="$(echo "$iprange6" | cut -d'/' -f2)"
    iprangev6_prefix="$(echo "$iprange6" | cut -d'/' -f1)"
  fi

  # ========== 根据物理网卡 + VLAN ID 生成 macvlan 网络名称 ==========
  local raw_phys safe_phys network_name
  raw_phys="${networkcard%%.*}"
  safe_phys="$(echo "$raw_phys" | sed 's/[^a-zA-Z0-9_-]/_/g')"

  if [ -n "$vlan_id" ]; then
    network_name="macvlan_${safe_phys}_${vlan_id}"
  else
    network_name="macvlan_${safe_phys}"
  fi

  # ========= 最终确认 =========
  echo "macvlan 参数确认："
  [ -n "$vlan_id" ] && echo "VLAN ID     : $vlan_id"
  echo "Parent 接口 : $networkcard"
  echo "IPv4 gateway: $gateway"
  echo "IPv4 CIDR   : $cidr"
  echo "IPv4 range  : $iprange"
  if [ -n "$gateway6" ]; then
    echo "IPv6 gateway: $gateway6"
    echo "IPv6 CIDR   : $cidr6"
    echo "IPv6 range  : $iprange6"
  else
    echo "IPv6        : 不启用"
  fi
  echo "网络名称：$network_name"

  local confirm
  read -r -p "是否正确？(y/n): " confirm
  if [ "$confirm" != "y" ]; then
    echo "退出 macvlan 创建。"
    return 1
  fi

  # 启用 promiscuous mode
  sudo ip link set "$networkcard" promisc on || true

  # 创建 docker macvlan 网络
  echo "🔨 正在创建 docker macvlan 网络：$network_name ..."
  if [ -n "$gateway6" ] && [ -n "$cidr6" ]; then
    if ! docker network create -d macvlan \
      --subnet="$cidr"  --ip-range="$iprange"  --gateway="$gateway" \
      --ipv6 --subnet="$cidr6" --ip-range="$iprange6" --gateway="$gateway6" \
      -o parent="$networkcard" "$network_name"; then
      echo "❌ macvlan 网络创建失败：$network_name"
      echo "ℹ️ 若错误为 gateway/subnet 已被占用，Docker 不支持两个相同 IPv4 Subnet/Gateway 的 macvlan 网络并存；请先迁空并删除旧网络，再以新 parent 重建。"
      return 1
    fi
  else
    if ! docker network create -d macvlan \
      --subnet="$cidr" --ip-range="$iprange" --gateway="$gateway" \
      -o parent="$networkcard" "$network_name"; then
      echo "❌ macvlan 网络创建失败：$network_name"
      echo "ℹ️ 若错误为 gateway/subnet 已被占用，Docker 不支持两个相同 IPv4 Subnet/Gateway 的 macvlan 网络并存；请先迁空并删除旧网络，再以新 parent 重建。"
      return 1
    fi
  fi

  echo "✅ macvlan 网络创建完成：$network_name"
}

install_openwrt_macvlan_persistence() {
    local init_script="/etc/init.d/macvlan-bridge"
    local hotplug_script="/etc/hotplug.d/iface/99-macvlan-bridge"

    mkdir -p /etc/init.d /etc/hotplug.d/iface || return 1
    yehbp_install_checked_asset "assets/openwrt/macvlan-bridge.init" "$init_script" 0755 || return 1
    yehbp_install_checked_asset "assets/openwrt/99-macvlan-bridge" "$hotplug_script" 0755 || return 1
    "$init_script" enable
}

# ========== 2. 配置 macvlan bridge 与持久化服务 ==========
create_macvlan_bridge() {
    local select_status macvlan_name network_info parent_if parent_sysctl_if
    local subnet4_cidr iprange4_cidr base4 route4_cidr prefix4 bridge4 bridge4_cidr bridge_mac
    local subnet6_cidr bridge6_cidr route6_pref iprange6_cidr bridge6_range bridge6
    local vlan_id raw_phys safe_name bridge_try max_len bridge_if bridge_sysctl_if
    local prefix mid suffix keep_len mid_cut core core_cut
    local setup_script service_name mihomo_ip mihomo_ip6 FAKE_IP_GW FAKE_IP6_GW route_prompt yn_mihomo yn
    local script_dir="${YEHBP_BRIDGE_BIN_DIR:-/usr/local/bin}"
    local systemd_dir="${YEHBP_SYSTEMD_DIR:-/etc/systemd/system}"

    echo "🔧 开始创建/更新 macvlan bridge（宿主机 <-> macvlan 网络互通）"

    # 1. 复用所有容器安装项的 macvlan 选择与地址范围展示。
    select_macvlan_or_exit
    select_status=$?
    [ "$select_status" -eq 0 ] || return "$select_status"
    macvlan_name="$SELECTED_MACVLAN"

    # 2. 获取网络配置
    network_info=$(docker network inspect "$macvlan_name" 2>/dev/null)
    if [ -z "$network_info" ]; then
        echo "❌ 无法 inspect Docker 网络：$macvlan_name"
        return 1
    fi

    # parent 接口（例如 eth0.8）
    parent_if=$(echo "$network_info" | jq -r '.[0].Options.parent // empty')
    if [ -z "$parent_if" ] || [ "$parent_if" = "null" ]; then
        echo "❌ 在 $macvlan_name 中未找到 parent 接口(Options.parent)，请检查该网络是否为 macvlan 类型。"
        return 1
    fi
    parent_sysctl_if="${parent_if//.//}"
    echo "🔗 发现 parent 接口: $parent_if"

    # === IPv4 部分：Subnet + IPRange 组合使用 ===
    subnet4_cidr=$(echo "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | .Subnet // empty' | head -n1)
    if [ -z "$subnet4_cidr" ] || [ "$subnet4_cidr" = "null" ]; then
        echo "❌ 无法从 $macvlan_name 中解析 IPv4 Subnet，请确认该网络配置了 IPv4。"
        return 1
    fi
    echo "🌐 IPv4 子网CIDR: $subnet4_cidr"

    iprange4_cidr=$(echo "$network_info" | jq -r --arg s "$subnet4_cidr" '
      .[0].IPAM.Config[]
      | select((.Subnet // "") == $s)
      | (.IPRange // empty)
    ' | head -n1)
    if [ -n "$iprange4_cidr" ] && [ "$iprange4_cidr" != "null" ]; then
        echo "🌐 IPv4 IPRange: $iprange4_cidr"
        base4="${iprange4_cidr%/*}"   # 例如 10.0.2.0
    else
        base4="${subnet4_cidr%/*}"    # 例如 10.0.2.0
    fi
    # ⭐ 路由/掩码：优先 IPRange，缺省退回 Subnet
    route4_cidr="${iprange4_cidr:-$subnet4_cidr}"
    prefix4="${route4_cidr#*/}"

    # bridge IPv4 使用 IPRange（缺省为 Subnet）的最后一个可用地址。
    bridge4="$(cidr_last_usable_ipv4 "$route4_cidr")" || {
      echo "❌ 无法计算 IPv4 bridge 地址：$route4_cidr"
      return 1
    }
    bridge4_cidr="${bridge4}/${prefix4}"
    echo "📍 计划 bridge IPv4: $bridge4_cidr"

    # === 基于 bridge IPv4 生成稳定 MAC ===
    bridge_mac="$(ip_to_mac "$bridge4")"
    if [ -z "$bridge_mac" ]; then
      echo "❌ ip_to_mac 计算失败：bridge4=$bridge4"
      return 1
    fi
    echo "🧷 计划固定 bridge MAC: $bridge_mac"

    # === IPv6 部分：IPRange 优先，没有则用 Subnet；bridge 使用范围最后一个地址 ===
    subnet6_cidr=$(echo "$network_info" | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":")) | .Subnet // empty' | head -n1)
    bridge6_cidr=""
    route6_pref=""

    if [ -n "$subnet6_cidr" ] && [ "$subnet6_cidr" != "null" ]; then
        echo "🌐 IPv6 子网CIDR: $subnet6_cidr"

        iprange6_cidr=$(echo "$network_info" | jq -r --arg s "$subnet6_cidr" '
          .[0].IPAM.Config[]
          | select((.Subnet // "") == $s)
          | (.IPRange // empty)
        ' | head -n1)
        if [ -n "$iprange6_cidr" ] && [ "$iprange6_cidr" != "null" ]; then
            echo "🌐 IPv6 IPRange: $iprange6_cidr"
        else
            echo "ℹ️ IPv6 未设置 IPRange；bridge 将回退使用 IPv6 Subnet。"
        fi

        # IPv6 bridge 严格使用 Docker IPv6 IPRange（缺省为 Subnet）。
        # 不从 IPv4 IPRange 推导，确保手动 IPv6 配置也在 Docker、bridge
        # 地址和宿主机优先路由三处完全一致。
        bridge6_range="${iprange6_cidr:-$subnet6_cidr}"
        route6_pref="$bridge6_range"
        bridge6="$(cidr_last_ipv6 "$bridge6_range")" || {
            echo "❌ 无法计算 IPv6 bridge 地址：$bridge6_range"
            return 1
        }
        bridge6_cidr="${bridge6}/${bridge6_range#*/}"
        echo "  计划 bridge IPv6: $bridge6_cidr"
    fi

    # 3. 生成接口名 / 脚本名 / service 名（mvb 前缀，尽量保留下划线）
    vlan_id=""
    if [[ "$macvlan_name" =~ ^macvlan_([0-9]+)$ || "$macvlan_name" =~ ^macvlan-([0-9]+)$ ]]; then
        vlan_id="${BASH_REMATCH[1]}"
    elif [[ "$parent_if" =~ \.([0-9]+)$ ]]; then
        vlan_id="${BASH_REMATCH[1]}"
    fi

    raw_phys="${parent_if%%.*}"

    if [ -n "$vlan_id" ]; then
        safe_name="macvlan_${raw_phys}_${vlan_id}"
        bridge_try="mvb_${raw_phys}_${vlan_id}"
    else
        safe_name="macvlan_${raw_phys}"
        bridge_try="mvb_${raw_phys}"
    fi

    max_len=15
    if [ ${#bridge_try} -le $max_len ]; then
        bridge_if="$bridge_try"
    else
        prefix="mvb_"
        mid="${raw_phys}"
        if [ -n "$vlan_id" ]; then
            suffix="_${vlan_id}"
        else
            suffix=""
        fi

        keep_len=$(( max_len - ${#prefix} - ${#suffix} ))
        [ $keep_len -lt 0 ] && keep_len=0

        mid_cut="${mid: -$keep_len}"
        bridge_if="${prefix}${mid_cut}${suffix}"

        if [ ${#bridge_if} -gt $max_len ]; then
            prefix="mvb"
            if [ -n "$vlan_id" ]; then
                core="${raw_phys}${vlan_id}"
            else
                core="${raw_phys}"
            fi
            keep_len=$(( max_len - ${#prefix} ))
            core_cut="${core: -$keep_len}"
            bridge_if="${prefix}${core_cut}"
        fi

        if [ ${#bridge_if} -gt $max_len ]; then
            bridge_if="mvb${bridge_if: -$((max_len-3))}"
        fi
    fi
    bridge_sysctl_if="${bridge_if//.//}"

    setup_script="${script_dir}/${safe_name}.sh"
    service_name="${safe_name}.service"

    echo "🧩 bridge 接口: $bridge_if"
    echo "🧩 配置脚本: $setup_script"
    if is_openwrt; then
        echo "🧩 持久化服务: /etc/init.d/macvlan-bridge + hotplug"
    else
        echo "🧩 systemd 服务: $service_name"
    fi

    # —— 在写脚本之前：检测是否安装了 mihomo ——
    mihomo_ip=""
    mihomo_ip6=""
    FAKE_IP_GW=""
    FAKE_IP6_GW=""

    if docker ps -a --format '{{.Names}}' | grep -qi 'mihomo'; then
      mihomo_ip="$(detect_mihomo_ip "$route4_cidr" "$network_info")"
      mihomo_ip6="$(detect_mihomo_ip6 "$network_info")"
      if [ -n "$mihomo_ip" ] || [ -n "$mihomo_ip6" ]; then
        route_prompt=""
        [ -n "$mihomo_ip" ] && route_prompt="198.18.0.0/15"
        if [ -n "$mihomo_ip6" ]; then
          if [ -n "$route_prompt" ]; then
            route_prompt="$route_prompt + 2001:2:0:6152:0:9::/96"
          else
            route_prompt="2001:2:0:6152:0:9::/96"
          fi
        fi
        echo "🔎 检测到 mihomo 相关容器，探测到 IP: ${mihomo_ip:-<无>} / IPv6: ${mihomo_ip6:-<无>}"
        read -r -p "是否将 ${route_prompt} 路由指向 mihomo？(y/n，默认 n): " yn_mihomo
        if [[ "$yn_mihomo" =~ ^[Yy]$ ]]; then
          FAKE_IP_GW="$mihomo_ip"
          FAKE_IP6_GW="$mihomo_ip6"
        fi
      fi
    fi

    if [ -n "$FAKE_IP_GW" ]; then
      echo "✅ 将写入路由规则: 198.18.0.0/15 via $FAKE_IP_GW"
    else
      echo "ℹ️ 不写入 198.18.0.0/15 的静态路由。"
    fi
    if [ -n "$FAKE_IP6_GW" ]; then
      echo "✅ 将写入路由规则: 2001:2:0:6152:0:9::/96 via $FAKE_IP6_GW"
    else
      echo "ℹ️ 不写入 2001:2:0:6152:0:9::/96 的静态路由。"
    fi

    read -r -p "确认创建/更新以上 bridge？(y/n): " yn
    if [[ ! "$yn" =~ ^[Yy]$ ]]; then
        echo "⚠️ 已取消。"
        return 0
    fi

    # 4. 写入桥接脚本
    sudo mkdir -p "$script_dir"

    cat <<EOF | sudo tee "$setup_script" >/dev/null
#!/bin/bash
set -e

SUBNET4_CIDR="$subnet4_cidr"
IPRANGE4_CIDR="$iprange4_cidr"
ROUTE6_PREF="$route6_pref"
BRIDGE6_CIDR="$bridge6_cidr"
FAKE_IP_GW="$FAKE_IP_GW"
FAKE_IP6_GW="$FAKE_IP6_GW"
MIHOMO_IP="$mihomo_ip"

# 1. 物理层清理与创建
ip link del "$bridge_if" 2>/dev/null || true
ip link add "$bridge_if" link "$parent_if" address "$bridge_mac" type macvlan mode bridge

# 🔒 MAC 校验（关键）
ip link show "$bridge_if" | grep -qi "$bridge_mac" || { echo "❌ MAC not set to $bridge_mac"; exit 1; }

# 2. IPv4 地址分配
ip addr replace "$bridge4_cidr" dev "$bridge_if"

# 3. IPv6 地址（有才配置）
if [ -n "\$BRIDGE6_CIDR" ]; then
  sysctl -w "net.ipv6.conf.${bridge_sysctl_if}.accept_dad=0" >/dev/null || true
  ip -6 addr replace "\$BRIDGE6_CIDR" dev "$bridge_if"
fi

# 4. 接口启动与混杂模式
ip link set "$bridge_if" up
ip link set "$bridge_if" promisc on
ip link set "$parent_if" up 2>/dev/null || true
ip link set "$parent_if" promisc on

# 5. IPv4 路由：有 IPRange 才拦 IPRange + metric；否则拦 Subnet 不抢 metric
if [ -n "\$IPRANGE4_CIDR" ]; then
  ip route replace "\$IPRANGE4_CIDR" dev "$bridge_if" metric 10
else
  ip route replace "\$SUBNET4_CIDR" dev "$bridge_if"
fi

# 5.1 198.18.0.0/15（Fake-IP / 代理入口）说明 & 防踩坑
#
# ⚠️ 如果 198.18.x.x 由 Mac mini + surge 承载，Mac mini网卡上dns设为自动，不能指定为路由器网关
#
if [ -n "\$FAKE_IP_GW" ]; then
  ip route replace 198.18.0.0/15 via "\$FAKE_IP_GW" dev "$bridge_if" onlink 2>/dev/null || true
fi

# 6. IPv6 路由：用低 metric 压过 RA 路由，避免走物理口 hairpin 不通
if [ -n "\$ROUTE6_PREF" ]; then
  ip -6 route replace "\$ROUTE6_PREF" dev "$bridge_if" metric 10
fi

# 6.1 2001:2:0:6152:0:9::/96（IPv6 Fake-IP）
# 放在子网路由之后，避免 macvlan bridge 重建后内核拒绝 via 路由
if [ -n "\$FAKE_IP6_GW" ]; then
  ip -6 route replace 2001:2:0:6152:0:9::/96 via "\$FAKE_IP6_GW" dev "$bridge_if" src "\${BRIDGE6_CIDR%/*}" onlink 2>/dev/null || true
fi

# 7. 内核参数调优
# parent 与 macvlan companion 共享二层广播域；限制 ARP 代答和公告，避免网关
# 将 parent 的 IPv4 误学到 companion MAC（ARP flux）。
# Linux sysctl 键中 VLAN 接口名（如 eth0.88）的 "." 必须替换为 "/"（eth0/88）。
sysctl -w "net.ipv4.conf.${bridge_sysctl_if}.arp_ignore=1" >/dev/null || true
sysctl -w "net.ipv4.conf.${parent_sysctl_if}.arp_ignore=1" >/dev/null || true
sysctl -w "net.ipv4.conf.${bridge_sysctl_if}.arp_announce=2" >/dev/null || true
sysctl -w "net.ipv4.conf.${parent_sysctl_if}.arp_announce=2" >/dev/null || true
sysctl -w "net.ipv4.conf.${bridge_sysctl_if}.rp_filter=0" >/dev/null || true
sysctl -w "net.ipv4.conf.${parent_sysctl_if}.rp_filter=0" >/dev/null || true
sysctl -w "net.ipv4.conf.all.rp_filter=0" >/dev/null || true
sysctl -w "net.ipv4.conf.default.rp_filter=0" >/dev/null || true
EOF

    sudo chmod +x "$setup_script"

    if is_openwrt; then
        install_openwrt_macvlan_persistence || return 1
        /etc/init.d/macvlan-bridge restart || {
            echo "❌ macvlan bridge 持久化服务启动失败。"
            return 1
        }
    else
        # 写入 systemd 服务
        sudo mkdir -p "$systemd_dir"
        cat <<EOF | sudo tee "${systemd_dir}/${service_name}" >/dev/null
[Unit]
Description=macvlan bridge for $macvlan_name ($bridge_if)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$setup_script
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

        sudo systemctl daemon-reload 2>/dev/null || true
        sudo systemctl enable "$service_name" 2>/dev/null || true

        # 群晖 systemctl 可能无法 start，兜底直接执行一次脚本
        if ! sudo systemctl start "$service_name" 2>/dev/null; then
            echo "⚠️ systemctl start 不可用，直接执行 bridge 脚本"
            sudo "$setup_script" || return 1
        fi
    fi

    echo "✅ 已为 macvlan 网络 $macvlan_name 创建/更新 bridge 接口: $bridge_if"
    echo "   IPv4: $bridge4_cidr"
    if [ -n "$bridge6_cidr" ]; then
        echo "   IPv6: $bridge6_cidr"
    fi
}

# ========== 删除 docker macvlan 网络 ==========
clean_macvlan_network() {
    local i net containers choice yn phys_safe vid parent_status phys vlan_if has_addr4 has_addr6 delv
    local -a macvlan_networks=() to_delete=()

    echo "🧹 删除 Docker macvlan 网络"

    # 找出所有以 macvlan 开头的 Docker 网络
    list_macvlan_networks
    macvlan_networks=("${MACVLAN_NETWORKS[@]}")

    if [ ${#macvlan_networks[@]} -eq 0 ]; then
        echo "ℹ️ 当前没有任何以 macvlan 开头的 Docker 网络。"
        return 0
    fi

    # 列表展示（地址范围与是否使用中）
    echo "检测到以下 macvlan 网络："
    for i in "${!macvlan_networks[@]}"; do
        net="${macvlan_networks[$i]}"
        show_macvlan_network_summary "$((i + 1))" "$net"
        containers=$(docker network inspect -f '{{range $id,$c := .Containers}}{{printf "%s " $c.Name}}{{end}}' "$net" 2>/dev/null)
        if [ -n "$containers" ]; then
            echo "      使用中的容器: $containers"
        fi
    done
    echo "  0）返回"
    echo "  a）全部"

    read -r -p "请输入要操作的序号: " choice
    [ -n "$choice" ] || return 0

    if [[ "$choice" =~ ^[0-9]+$ ]]; then
        if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#macvlan_networks[@]}" ]; then
            return 0
        fi
        to_delete=("${macvlan_networks[$((choice - 1))]}")
    elif [[ "$choice" =~ ^[Aa]$ ]]; then
        to_delete=("${macvlan_networks[@]}")
    else
        return 0
    fi

    for net in "${to_delete[@]}"; do
        echo
        echo "🧻 准备删除 macvlan 网络: $net"

        containers=$(docker network inspect -f '{{range $id,$c := .Containers}}{{printf "%s " $c.Name}}{{end}}' "$net" 2>/dev/null)
        if [ -n "$containers" ]; then
            echo "⚠️ 该网络仍有容器在使用：$containers"
            read -r -p "是否强制删除该网络？相关容器将失去该网络连接。(y/N): " yn
            if [[ ! "$yn" =~ ^[Yy]$ ]]; then
                echo "⏭ 已跳过 $net"
                continue
            fi
            local cid
            while IFS= read -r cid; do
                [ -n "$cid" ] || continue
                docker network disconnect -f "$net" "$cid" 2>/dev/null || true
            done < <(docker network inspect -f '{{range $id,$c := .Containers}}{{printf "%s\n" $id}}{{end}}' "$net" 2>/dev/null)
        fi

        if docker network rm "$net"; then
            echo "✅ 已删除 macvlan 网络: $net"
        else
            echo "❌ 删除 macvlan 网络失败: $net"
            continue
        fi

        # —— 尝试同步删除当初创建的 VLAN 子接口（如 eth0.88）——
        if [[ "$net" =~ ^macvlan_([A-Za-z0-9_-]+)_([0-9]+)$ ]]; then
            phys_safe="${BASH_REMATCH[1]}"
            vid="${BASH_REMATCH[2]}"

            macvlan_parent_in_use "${phys_safe}.${vid}"
            parent_status=$?
            case "$parent_status" in
                1) ;; # Only confirmed absence permits the existing VLAN prompt.
                0)
                    echo "ℹ️ 仍有其它 macvlan 使用 ${phys_safe}.${vid}，跳过删除该 VLAN 子接口。"
                    continue
                    ;;
                *)
                    echo "⚠️ 无法确认 ${phys_safe}.${vid} 的网络引用，保留该 VLAN 子接口。"
                    continue
                    ;;
            esac

            phys="$phys_safe"
            vlan_if="${phys}.${vid}"

            if ip link show "$vlan_if" >/dev/null 2>&1; then
                echo "🔎 检测到同名 VLAN 子接口：$vlan_if"
                has_addr4=$(ip -4 addr show "$vlan_if" | awk '/ inet /{print $2}' | wc -l)
                has_addr6=$(ip -6 addr show "$vlan_if" | awk '/ inet6 /{print $2}' | wc -l)

                if [ "$has_addr4" -gt 0 ] || [ "$has_addr6" -gt 0 ]; then
                    echo "⚠️ 注意：$vlan_if 当前仍有 IP 地址：IPv4=$has_addr4, IPv6=$has_addr6"
                fi

                read -r -p "是否一并删除 VLAN 子接口 $vlan_if ？(y/N): " delv
                if [[ "$delv" =~ ^[Yy]$ ]]; then
                    sudo ip link set "$vlan_if" down 2>/dev/null || true
                    if sudo ip link delete "$vlan_if"; then
                        echo "✅ 已删除 VLAN 子接口：$vlan_if"
                    else
                        echo "❌ 删除 VLAN 子接口失败：$vlan_if"
                    fi
                else
                    echo "⏭ 已保留 VLAN 子接口：$vlan_if"
                fi
            fi
        fi
    done
}

# ========== 删除 docker macvlan bridge ==========
clean_macvlan_bridge_openwrt() {
    local -a scripts=() to_clean=()
    local script bridge_if choice i

    for script in /usr/local/bin/macvlan_*.sh /usr/local/bin/yehbp-macvlan_*.sh; do
        [ -f "$script" ] && scripts+=("$script")
    done
    if [ ${#scripts[@]} -eq 0 ]; then
        echo "ℹ️ 未发现 OpenWrt macvlan bridge 脚本。"
        return 0
    fi

    echo "检测到以下 OpenWrt macvlan bridge 脚本："
    for i in "${!scripts[@]}"; do
        script="${scripts[$i]}"
        bridge_if="$(grep -E 'ip link add "[^"]+"' "$script" | head -n1 | sed -E 's/.*add "([^"]+)".*/\1/')"
        echo "  $((i + 1))）接口: ${bridge_if:-未知}   脚本: $script"
    done
    echo "  0）返回"
    echo "  a）全部"

    read -r -p "请输入要操作的序号: " choice
    [ -n "$choice" ] || return 0
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#scripts[@]}" ]; then
        to_clean=("${scripts[$((choice - 1))]}")
    elif [[ "$choice" =~ ^[Aa]$ ]]; then
        to_clean=("${scripts[@]}")
    else
        return 0
    fi

    for script in "${to_clean[@]}"; do
        bridge_if="$(grep -E 'ip link add "[^"]+"' "$script" | head -n1 | sed -E 's/.*add "([^"]+)".*/\1/')"
        echo "🧻 删除: $script（接口：${bridge_if:-未知}）"
        [ -n "$bridge_if" ] && ip link del "$bridge_if" 2>/dev/null || true
        rm -f "$script"
    done

    if ! compgen -G "/usr/local/bin/macvlan_*.sh" >/dev/null; then
        /etc/init.d/macvlan-bridge disable 2>/dev/null || true
        rm -f /etc/init.d/macvlan-bridge /etc/hotplug.d/iface/99-macvlan-bridge
    fi
    if ! compgen -G "/usr/local/bin/yehbp-macvlan_*.sh" >/dev/null; then
        /etc/init.d/yehbp-macvlan-bridge disable 2>/dev/null || true
        rm -f /etc/init.d/yehbp-macvlan-bridge /etc/hotplug.d/iface/99-yehbp-macvlan-bridge
    fi
    echo "✅ 删除完成。"
}

clean_macvlan_bridge() {
    local -a svc_files=() to_clean=()
    local f i choice svc_path svc_name safe_name setup_script bridge_if

    echo "🧹 删除 macvlan bridge"
    if is_openwrt; then
        clean_macvlan_bridge_openwrt
        return $?
    fi

    echo "ℹ️ 支持多个 macvlan bridge。"

    if compgen -G "/etc/systemd/system/macvlan*.service" > /dev/null; then
        for f in /etc/systemd/system/macvlan*.service; do
            svc_files+=("$f")
        done
    fi

    if [ ${#svc_files[@]} -eq 0 ]; then
        echo "ℹ️ 未发现 macvlan bridge service。"
        return 0
    fi

    echo "检测到以下 macvlan bridge 服务："
    for i in "${!svc_files[@]}"; do
        svc_path="${svc_files[$i]}"
        svc_name="$(basename "$svc_path")"
        safe_name="${svc_name%.service}"
        setup_script="/usr/local/bin/${safe_name}.sh"

        bridge_if=""
        if [ -f "$setup_script" ]; then
            bridge_if=$(grep -E 'ip link add "[^"]+"' "$setup_script" | \
                        head -n1 | sed -E 's/.*add "([^"]+)".*/\1/')
        fi

        echo "  $((i + 1))）服务: $svc_name   接口: ${bridge_if:-未知}   脚本: $setup_script"
    done
    echo "  0）返回"
    echo "  a）全部"

    read -r -p "请输入要操作的序号: " choice
    [ -n "$choice" ] || return 0

    if [[ "$choice" =~ ^[0-9]+$ ]]; then
        if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#svc_files[@]}" ]; then
            return 0
        fi
        to_clean=("${svc_files[$((choice - 1))]}")
    elif [[ "$choice" =~ ^[Aa]$ ]]; then
        to_clean=("${svc_files[@]}")
    else
        return 0
    fi

    for svc_path in "${to_clean[@]}"; do
        svc_name="$(basename "$svc_path")"
        safe_name="${svc_name%.service}"
        setup_script="/usr/local/bin/${safe_name}.sh"

        bridge_if=""
        if [ -f "$setup_script" ]; then
            bridge_if=$(grep -E 'ip link add "[^"]+"' "$setup_script" | \
                        head -n1 | sed -E 's/.*add "([^"]+)".*/\1/')
        fi

        echo "🧻 删除: $svc_name"
        echo "   bridge_if: ${bridge_if:-未知}"
        echo "   脚本: $setup_script"

        systemctl disable --now "$svc_name" 2>/dev/null || true
        [ -n "$bridge_if" ] && ip link del "$bridge_if" 2>/dev/null || true
        [ -f "$setup_script" ] && rm -f "$setup_script"
        rm -f "$svc_path"
    done

    systemctl daemon-reload
    echo "✅ 删除完成。"
}

# ========== Docker Compose 应用安装公共骨架与 6 个应用安装器 ==========

yehbp_app_detect_host_ip() {
    local host_ip
    host_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    [ -z "$host_ip" ] && host_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    printf '%s' "$host_ip"
}

yehbp_app_select_network_mode() {
    local app_title="$1" default_mode="$2" host_desc="$3" macvlan_desc="$4"
    local choice

    echo "请选择 ${app_title} 网络模式："
    echo "  1）host（${host_desc}）"
    echo "  2）macvlan（${macvlan_desc}）"
    echo "  0）返回"
    read -r -p "请输入要操作的序号（回车默认 ${default_mode}）: " choice || return 1
    case "$choice" in
        "")
            YEHBP_APP_SELECTED_MODE="$default_mode"
            ;;
        "1"|"host"|"HOST")
            YEHBP_APP_SELECTED_MODE="host"
            ;;
        "2"|"macvlan"|"MACVLAN")
            YEHBP_APP_SELECTED_MODE="macvlan"
            ;;
        "0")
            return 2
            ;;
        *)
            echo "❌ 无效选择：$choice"
            return 1
            ;;
    esac
    echo "📡 ${app_title} 网络模式：$YEHBP_APP_SELECTED_MODE"
    return 0
}

# 6 个 Docker 应用（LibreSpeed / AdGuardHome / MosDNS / Mihomo / ddns-go / Lucky）的
# 统一参数化安装骨架：所有状态均使用 local 变量，且不执行污染主 shell PWD 的 cd。
yehbp_install_compose_app() {
    local APP_ID="${APP_ID:-}"
    local APP_TITLE="${APP_TITLE:-$APP_ID}"
    local APP_BANNER="${APP_BANNER:-🔧 安装 ${APP_TITLE}}"
    local APP_REPO_URL="${APP_REPO_URL:-}"
    local APP_NETWORK_MODES="${APP_NETWORK_MODES:-macvlan}"
    local APP_DEFAULT_NETWORK_MODE="${APP_DEFAULT_NETWORK_MODE:-macvlan}"
    local APP_HOST_DESC="${APP_HOST_DESC:-使用宿主机网络}"
    local APP_MACVLAN_DESC="${APP_MACVLAN_DESC:-独立 LAN IP/MAC}"
    local APP_HOST_WARN="${APP_HOST_WARN:-}"
    local APP_OCTET_PROMPT="${APP_OCTET_PROMPT:-}"
    local APP_OCTET_DEFAULT="${APP_OCTET_DEFAULT:-}"
    local APP_DEFAULT_NAME_MACVLAN="${APP_DEFAULT_NAME_MACVLAN:-$APP_ID}"
    local APP_DEFAULT_NAME_HOST="${APP_DEFAULT_NAME_HOST:-$APP_ID}"
    local APP_TEMPLATE_SERVICE="${APP_TEMPLATE_SERVICE:-$APP_ID}"
    local APP_TEMPLATE_CONTAINER="${APP_TEMPLATE_CONTAINER:-$APP_ID}"
    local APP_TEMPLATE_HOST="${APP_TEMPLATE_HOST:-$APP_ID}"
    local APP_MODE_COMPOSE_TEMPLATE="${APP_MODE_COMPOSE_TEMPLATE:-0}"
    local APP_ENV_INCLUDE_GATEWAY="${APP_ENV_INCLUDE_GATEWAY:-0}"
    local APP_IPV6_MODE="${APP_IPV6_MODE:-macvlan}"
    local APP_VALIDATE_ENV="${APP_VALIDATE_ENV:-1}"
    local APP_REQUIRE_IPV6_VALUE="${APP_REQUIRE_IPV6_VALUE:-0}"
    local APP_ENV_FAIL_NOTE="${APP_ENV_FAIL_NOTE:-避免影响现有 ${APP_TITLE}}"
    local APP_EXTRA_DOCKERAPPS_SUBDIR="${APP_EXTRA_DOCKERAPPS_SUBDIR:-}"
    local APP_HOOK_AFTER_MACVLAN="${APP_HOOK_AFTER_MACVLAN:-}"
    local APP_HOOK_BEFORE_TEMPLATE_COPY="${APP_HOOK_BEFORE_TEMPLATE_COPY:-}"
    local APP_HOOK_PREPARE_FILES="${APP_HOOK_PREPARE_FILES:-}"
    local APP_HOOK_AFTER_RENAME="${APP_HOOK_AFTER_RENAME:-}"
    local APP_HOOK_AFTER_ENV="${APP_HOOK_AFTER_ENV:-}"
    local APP_HOOK_AFTER_DEPLOY="${APP_HOOK_AFTER_DEPLOY:-}"

    local app_mode="macvlan" app_last_octet=""
    local app_ip="" app_ip6="" app_mac="" app_gateway="" app_use_ipv6=0
    local dockerapps="" default_container_name="" CONTAINER_NAME=""
    local compose_template="" hook_rc=0
    local -a env_entries=() required_vars=() compose_files=(compose.yaml)

    echo "$APP_BANNER"

    # 1) 网络模式选择
    if [ "$APP_NETWORK_MODES" = "host_macvlan" ]; then
        YEHBP_APP_SELECTED_MODE=""
        yehbp_app_select_network_mode "$APP_TITLE" "$APP_DEFAULT_NETWORK_MODE" "$APP_HOST_DESC" "$APP_MACVLAN_DESC"
        hook_rc=$?
        case "$hook_rc" in
            0) app_mode="$YEHBP_APP_SELECTED_MODE" ;;
            2) return 0 ;;
            *) return 1 ;;
        esac
    else
        app_mode="macvlan"
    fi

    # 2) macvlan 选择 + 前置扩展钩子 + IP/MAC 计算
    if [ "$app_mode" = "macvlan" ]; then
        select_macvlan_or_exit
        case $? in
            0) ;;
            2) return 0 ;;
            *) return 1 ;;
        esac

        if [ -n "$APP_HOOK_AFTER_MACVLAN" ]; then
            "$APP_HOOK_AFTER_MACVLAN"
            hook_rc=$?
            case "$hook_rc" in
                0) ;;
                2) return 0 ;;
                *) return 1 ;;
            esac
        fi

        app_last_octet="$(prompt_ipv4_last_octet "$APP_OCTET_PROMPT" "$APP_OCTET_DEFAULT")" || return 1
        calculate_ip_mac "$app_last_octet" || return 1
        app_ip="$calculated_ip"
        app_ip6="$calculated_ip6"
        app_mac="$calculated_mac"
        app_gateway="$calculated_gateway"

        if [ "$APP_IPV6_MODE" = "calculated" ]; then
            [ -n "$app_ip6" ] && app_use_ipv6=1 || app_use_ipv6=0
        elif macvlan_ipv6_enabled "$SELECTED_MACVLAN"; then
            app_use_ipv6=1
        fi
    else
        [ -n "$APP_HOST_WARN" ] && echo "$APP_HOST_WARN"
    fi

    # 3) 选择存储目录
    select_dockerapps_dir "$APP_TITLE"
    case $? in
        0) dockerapps="$SELECTED_DOCKERAPPS_DIR" ;;
        2) echo "✅ 已退出 ${APP_TITLE} 安装。"; return 0 ;;
        *) return 1 ;;
    esac

    if [ -n "$APP_EXTRA_DOCKERAPPS_SUBDIR" ]; then
        mkdir -p "${dockerapps}/${APP_EXTRA_DOCKERAPPS_SUBDIR}" "$dockerapps" || return 1
    else
        mkdir -p "$dockerapps" || return 1
    fi

    # 4) 自定义容器/目录名称
    if [ "$app_mode" = "host" ]; then
        default_container_name="$APP_DEFAULT_NAME_HOST"
    else
        default_container_name="$APP_DEFAULT_NAME_MACVLAN"
    fi
    read -r -p "请输入容器名称（回车默认使用 '$default_container_name'）: " CONTAINER_NAME || return 1
    CONTAINER_NAME="${CONTAINER_NAME:-$default_container_name}"
    validate_compose_app_name "$CONTAINER_NAME" || return 1

    # 5) 仓库分阶段暂存（repo_stage_update 设置 WORK_DIR / NEED_SWITCH / TARGET_DIR / BAK_DIR）
    repo_stage_update "$APP_ID" "$dockerapps" "$APP_REPO_URL" "$CONTAINER_NAME" || return 1
    [ -d "$WORK_DIR" ] || { echo "❌ 进入目录失败：$WORK_DIR"; return 1; }

    # 6) 按模式选择并复制 compose 模板（若适用）
    if [ "$APP_MODE_COMPOSE_TEMPLATE" -eq 1 ]; then
        compose_template="compose.${app_mode}.yaml"
        if [ ! -f "$WORK_DIR/$compose_template" ]; then
            echo "❌ 缺少 compose 模板：$compose_template"
            return 1
        fi
        if [ -n "$APP_HOOK_BEFORE_TEMPLATE_COPY" ]; then
            "$APP_HOOK_BEFORE_TEMPLATE_COPY" || return 1
        fi
        cp "$WORK_DIR/$compose_template" "$WORK_DIR/compose.yaml" || return 1
        echo "✅ 已选择 compose 模板：$compose_template -> compose.yaml"
    fi

    # 7) 应用文件准备钩子（例如 LibreSpeed config 迁移、Mihomo 配置模板/TUN/UI）
    if [ -n "$APP_HOOK_PREPARE_FILES" ]; then
        "$APP_HOOK_PREPARE_FILES" || return 1
    fi

    # 8) 替换 compose 配置中的容器相关字段（在子 shell 中执行避免污染 PWD）
    if [ "$CONTAINER_NAME" != "$APP_TEMPLATE_CONTAINER" ]; then
        (cd "$WORK_DIR" && rename_compose_app_fields compose.yaml \
            "$APP_TEMPLATE_SERVICE" "$APP_TEMPLATE_CONTAINER" "$APP_TEMPLATE_HOST" "$CONTAINER_NAME") || return 1
        echo "✅ 已自定义容器名称/目录为：$CONTAINER_NAME"
    fi

    # 9) 重命名后的配置钩子（例如 MosDNS dns.yaml/fakeipv6/ISP/规则初始化、Mihomo 网关替换）
    if [ -n "$APP_HOOK_AFTER_RENAME" ]; then
        "$APP_HOOK_AFTER_RENAME" || return 1
    fi

    # 10) 生成/校验 .env 与无 IPv6 清理
    if [ "$app_mode" = "macvlan" ]; then
        env_entries=(
            "MACVLAN=${SELECTED_MACVLAN}"
            "ipv4=${app_ip}"
            "ipv6=${app_ip6}"
            "macaddress=${app_mac}"
        )
        [ "$APP_ENV_INCLUDE_GATEWAY" -eq 1 ] && env_entries+=("gateway=${app_gateway}")
        write_env_file "$WORK_DIR/.env" "${env_entries[@]}" || return 1

        echo "✅ 已生成 .env："
        cat "$WORK_DIR/.env"
        echo

        if [ "$APP_REQUIRE_IPV6_VALUE" -eq 1 ] && [ "$app_use_ipv6" -eq 1 ] && [ -z "$app_ip6" ]; then
            echo "❌ 该 macvlan 网络启用了 IPv6，但未能计算出 ${APP_ID} IPv6 地址（可能 IPv6 子网解析失败）"
            return 1
        fi

        if [ "$APP_VALIDATE_ENV" -eq 1 ]; then
            required_vars=(MACVLAN ipv4 macaddress)
            [ "$app_use_ipv6" -eq 1 ] && required_vars+=(ipv6)
            env_require_vars "$WORK_DIR/.env" "${required_vars[@]}" || {
                echo "⚠️ .env 校验失败，取消启动，${APP_ENV_FAIL_NOTE}"
                return 1
            }
        fi

        if [ "$app_use_ipv6" -eq 0 ]; then
            (cd "$WORK_DIR" && remove_compose_ipv6_fields compose.yaml)
        fi
    else
        rm -f "$WORK_DIR/.env"
    fi

    # 11) 写完 .env 后的配置钩子（例如 AdGuardHome 上游替换、Mihomo config IPv6 清理）
    if [ -n "$APP_HOOK_AFTER_ENV" ]; then
        "$APP_HOOK_AFTER_ENV" || return 1
    fi

    # 12) 一步部署：校验 -> 停旧备份 -> 起新 -> next->正式 -> 正式再up -> 失败回滚
    compose_deploy_with_repo_switch "$CONTAINER_NAME" "${compose_files[@]}" || return 1

    # 13) 启动成功摘要及后置钩子
    if [ -n "$APP_HOOK_AFTER_DEPLOY" ]; then
        "$APP_HOOK_AFTER_DEPLOY" || return 1
    fi

    # 14) 可选删除备份（带挂载检查，统一传入实际容器名 "$CONTAINER_NAME"）
    repo_offer_delete_backup "$APP_ID" "$BAK_DIR" "$CONTAINER_NAME"
}

# ==================== LibreSpeed ====================

librespeed_prepare_files() {
    # The upstream archive has no config/ directory, but Compose bind-mounts
    # ./config. Synology requires the source to exist before starting. Preserve
    # the old config (including a symlink) while the old container is running.
    if [ -L "$TARGET_DIR/config" ]; then
        if [ -e "$WORK_DIR/config" ] || [ -L "$WORK_DIR/config" ]; then
            echo "❌ 新目录已存在 config，不能覆盖原有配置链接。"
            return 1
        fi
        cp -a "$TARGET_DIR/config" "$WORK_DIR/config" || return 1
    elif [ -d "$TARGET_DIR/config" ]; then
        mkdir -p "$WORK_DIR/config" || return 1
        cp -a "$TARGET_DIR/config/." "$WORK_DIR/config/" || return 1
    elif [ -e "$TARGET_DIR/config" ]; then
        echo "❌ 原 config 不是目录或符号链接：$TARGET_DIR/config"
        return 1
    else
        mkdir -p "$WORK_DIR/config" || return 1
    fi
}

librespeed_after_deploy() {
    echo "✅ LibreSpeed 已启动"
    echo "容器名称：${CONTAINER_NAME}"
    echo "访问地址：http://${app_ip}"
    if [ -n "$app_ip6" ]; then
        echo "IPv6 地址：http://[${app_ip6}]"
    else
        echo "IPv6：未启用（所选 macvlan 未开启 IPv6 或无 IPv6 子网）"
    fi
}

install_librespeed() {
    local APP_ID="librespeed"
    local APP_TITLE="LibreSpeed"
    local APP_BANNER="🔧 安装 LibreSpeed（需要选择 macvlan 网络）"
    local APP_REPO_URL="yehbp-assets://librespeed"
    local APP_NETWORK_MODES="macvlan"
    local APP_OCTET_PROMPT="请输入 LibreSpeed IPv4 最后一段（1-254，回车默认 111）: "
    local APP_OCTET_DEFAULT="111"
    local APP_DEFAULT_NAME_MACVLAN="librespeed"
    local APP_TEMPLATE_SERVICE="librespeed"
    local APP_TEMPLATE_CONTAINER="librespeed"
    local APP_TEMPLATE_HOST="librespeed"
    local APP_IPV6_MODE="calculated"
    local APP_VALIDATE_ENV="0"
    local APP_HOOK_PREPARE_FILES="librespeed_prepare_files"
    local APP_HOOK_AFTER_DEPLOY="librespeed_after_deploy"

    yehbp_install_compose_app
}

# ==================== AdGuard Home ====================

# 只替换 dns.upstream_dns 列表，其他 YAML 内容保持原样。
adguardhome_replace_upstreams() {
    local config_file="$1" tmp upstream yaml="" escaped_quote="''"
    shift
    [ "$#" -gt 0 ] || return 1
    for upstream in "$@"; do
        [ -n "$upstream" ] && [[ "$upstream" != *$'\n'* && "$upstream" != *$'\r'* ]] || return 1
        upstream="${upstream//\'/$escaped_quote}"
        yaml="${yaml}    - '${upstream}'"$'\n'
    done
    tmp="$(mktemp "${config_file}.tmp.XXXXXX")" || return 1
    if UPSTREAM_YAML="$yaml" awk '
        /^  upstream_dns:[[:space:]]*$/ {
            if (found++) exit 1
            print
            printf "%s", ENVIRON["UPSTREAM_YAML"]
            replacing = 1
            next
        }
        replacing && /^[[:space:]]*$/ { next }
        replacing && /^    / { next }
        { replacing = 0; print }
        END { if (found != 1) exit 1 }
    ' "$config_file" > "$tmp"; then
        # 保留原配置文件权限。
        cat "$tmp" > "$config_file"
        local status=$?
        rm -f "$tmp"
        return "$status"
    fi
    rm -f "$tmp"
    echo "❌ 无法替换 AdGuard Home 上游 DNS 列表" >&2
    return 1
}

adguardhome_select_upstreams() {
    local dns_input mosdns_last
    dns_mode=""
    mosdns=""
    mosdns6=""
    adguard_upstreams=()

    echo "请选择 AdGuard Home 上游 DNS："
    echo "1）配合 mosdns 使用（默认）"
    echo "2）不使用 mosdns，使用阿里 + 腾讯 DNS"
    echo "3）不使用 mosdns，自定义 DNS"
    while true; do
        read -r -p "请选择 [1-3，回车默认 1]: " dns_mode || return 1
        dns_mode="${dns_mode:-1}"
        case "$dns_mode" in
            1)
                mosdns_last="$(prompt_ipv4_last_octet \
                  "请输入 mosdns IPv4 最后一段（1-254，回车默认 119）: " \
                  119
                )" || return 1
                calculate_ip_mac "$mosdns_last" || return 1
                mosdns="$calculated_ip"
                mosdns6="$calculated_ip6"
                break
                ;;
            2)
                adguard_upstreams=(223.5.5.5 119.29.29.29)
                break
                ;;
            3)
                echo "输入一个或多个上游 DNS，以空格分隔（支持 IP、IP:端口、DoH/DoT 地址）。"
                echo "请勿输入会转发回本 AdGuard Home 的 DNS 地址，以免形成循环。"
                while true; do
                    read -r -p "上游 DNS: " dns_input || return 1
                    read -r -a adguard_upstreams <<< "$dns_input"
                    [ "${#adguard_upstreams[@]}" -gt 0 ] && break
                    echo "❌ 请至少输入一个上游 DNS"
                done
                break
                ;;
            *) echo "❌ 请选择 1、2 或 3" ;;
        esac
    done
}

adguardhome_configure_yaml() {
    if [ -f "${WORK_DIR}/AdGuardHome.yaml" ]; then
        if [ "$dns_mode" = 1 ]; then
            sed -i "s/10.0.1.119/${mosdns}/g" "${WORK_DIR}/AdGuardHome.yaml"
            if [ -n "$mosdns6" ]; then
                sed -E -i "s|#\[[0-9A-Fa-f:]+:119\]|[${mosdns6}]|g" "${WORK_DIR}/AdGuardHome.yaml"
            fi
        else
            adguardhome_replace_upstreams "${WORK_DIR}/AdGuardHome.yaml" "${adguard_upstreams[@]}" || return 1
        fi
        if [ -n "$app_gateway" ] && [ "$app_gateway" != "null" ]; then
            sed -E -i \
                -e "s/(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)/\1${app_gateway}\2/g" \
                -e "s/(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)/\1${app_gateway}\2/g" \
                "${WORK_DIR}/AdGuardHome.yaml"
        fi
    else
        echo "ℹ️ 未找到 AdGuardHome.yaml：首次启动后可在 WebUI 配置上游 DNS（或你之后再替换）。"
    fi
}

adguardhome_after_deploy() {
    echo "✅ AdGuardHome 已启动"
    echo "  容器名称   : ${CONTAINER_NAME}"
    echo "  IPv4 地址  : ${app_ip}"
    echo "  管理地址   : http://${app_ip}/"
    if [ "$app_use_ipv6" -eq 1 ]; then
        echo "  IPv6 管理  : http://[${app_ip6}]/"
    else
        echo "  IPv6       : 未启用（所选 macvlan 未开启 IPv6 或无 IPv6 子网）"
    fi
    echo "  macvlan 网络: ${SELECTED_MACVLAN}"
    echo "  MAC        : ${app_mac}"
    case "$dns_mode" in
        1) echo "  上游 mosdns : ${mosdns}" ;;
        2) echo "  上游 DNS    : 阿里 223.5.5.5 + 腾讯 119.29.29.29（普通 UDP）" ;;
        3) echo "  上游 DNS    : 自定义（${#adguard_upstreams[@]} 个）" ;;
    esac
    echo "ℹ️ 备用 DNS 及其他设置保持模板原样，请在 AdGuard Home 管理页面自行调整。"
}

install_adguardhome() {
    local dns_mode="" mosdns="" mosdns6=""
    local -a adguard_upstreams=()

    local APP_ID="adguardhome"
    local APP_TITLE="AdGuardHome"
    local APP_BANNER="🔧 安装 AdGuardHome（需要选择 macvlan 网络）"
    local APP_REPO_URL="https://github.com/perryyeh/adguardhome.git"
    local APP_NETWORK_MODES="macvlan"
    local APP_OCTET_PROMPT="请输入 adguard IPv4 最后一段（1-254，回车默认 114）: "
    local APP_OCTET_DEFAULT="114"
    local APP_DEFAULT_NAME_MACVLAN="adguardhome"
    local APP_TEMPLATE_SERVICE="adguardhome"
    local APP_TEMPLATE_CONTAINER="adguardhome"
    local APP_TEMPLATE_HOST="adguardhome"
    local APP_EXTRA_DOCKERAPPS_SUBDIR="adguardwork"
    local APP_ENV_FAIL_NOTE="避免影响现有 adguardhome"
    local APP_HOOK_AFTER_MACVLAN="adguardhome_select_upstreams"
    local APP_HOOK_AFTER_ENV="adguardhome_configure_yaml"
    local APP_HOOK_AFTER_DEPLOY="adguardhome_after_deploy"

    yehbp_install_compose_app
}

# ==================== MosDNS ====================

detect_mihomo_macvlan_candidates() {
    MIHOMO_CANDIDATE_COUNT=0
    unset MIHOMO_CANDIDATE_NAME MIHOMO_CANDIDATE_NET MIHOMO_CANDIDATE_IP4 MIHOMO_CANDIDATE_IP6

    local line id name networks net driver ip4 ip6
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        id="${line%% *}"
        name="${line#* }"
        networks="$(docker inspect -f '{{json .NetworkSettings.Networks}}' "$id" 2>/dev/null)"
        [ -n "$networks" ] && [ "$networks" != "null" ] || continue
        for net in $(echo "$networks" | jq -r 'keys[]' 2>/dev/null); do
            driver="$(docker network inspect -f '{{.Driver}}' "$net" 2>/dev/null)"
            [ "$driver" = "macvlan" ] || continue
            ip4="$(echo "$networks" | jq -r --arg n "$net" '.[$n].IPAddress // empty')"
            ip6="$(echo "$networks" | jq -r --arg n "$net" '.[$n].GlobalIPv6Address // empty')"
            # MosDNS 的模板始终需要 IPv4 上游；IPv6-only 容器不能作为候选。
            [ -n "$ip4" ] || continue
            MIHOMO_CANDIDATE_COUNT=$((MIHOMO_CANDIDATE_COUNT + 1))
            MIHOMO_CANDIDATE_NAME[$MIHOMO_CANDIDATE_COUNT]="$name"
            MIHOMO_CANDIDATE_NET[$MIHOMO_CANDIDATE_COUNT]="$net"
            MIHOMO_CANDIDATE_IP4[$MIHOMO_CANDIDATE_COUNT]="$ip4"
            MIHOMO_CANDIDATE_IP6[$MIHOMO_CANDIDATE_COUNT]="$ip6"
        done
    done <<EOF
$(docker ps --format '{{.ID}} {{.Names}}' 2>/dev/null | grep -Ei '(^|[ _-])(mihomo|clash-meta|clash)($|[ _-])')
EOF
}

normalize_mihomo_ipv6_endpoint() {
    local value="$1"
    if [[ "$value" =~ ^\[.*\](:[0-9]+)?$ ]]; then
        echo "$value"
    elif [[ "$value" == *:* ]]; then
        echo "[$value]"
    else
        echo "$value"
    fi
}

# 将裸 IP 规范为带端口的上游端点；已显式指定端口时原样保留。
normalize_mihomo_endpoint_port() {
    local value="$1"
    if [[ "$value" =~ ^\[.*\]:[0-9]+$ ]] || [[ "$value" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+$ ]]; then
        echo "$value"
    else
        echo "${value}:53"
    fi
}

read_mihomo_manual_endpoint() {
    local input="$1" label="$2" ip port o1 o2 o3 o4 extra
    read -r -p "$label（可带端口，回车取消）: " input
    [ -n "$input" ] || return 1
    if [[ "$input" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]+)?$ ]]; then
        ip="${input%%:*}"
        port=""
        [[ "$input" == *:* ]] && port="${input#*:}"
        IFS='.' read -r o1 o2 o3 o4 extra <<< "$ip"
        if [ -z "$extra" ] &&
           (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 )); then
            if [ -n "$port" ]; then
                if [[ ! "$port" =~ ^[0-9]+$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
                    echo "❌ 无效端口：$port（必须为 1-65535）" >&2
                    return 1
                fi
            fi
            echo "$input"
            return 0
        fi
    fi
    echo "❌ 无效的 IPv4 地址：$input" >&2
    return 1
}

select_mihomo_upstream() {
    local choice i derived6 port input6
    detect_mihomo_macvlan_candidates

    if [ "$MIHOMO_CANDIDATE_COUNT" -gt 0 ]; then
        echo "请选择 MosDNS 的上游 DNS："
        echo "检测到以下可用的 Mihomo DNS 服务，可作为 MosDNS 上游："
        for i in $(seq 1 "$MIHOMO_CANDIDATE_COUNT"); do
            echo "${i}）${MIHOMO_CANDIDATE_NAME[$i]}（${MIHOMO_CANDIDATE_NET[$i]}）"
            echo "   IPv4：${MIHOMO_CANDIDATE_IP4[$i]:-无}:53"
            echo "   IPv6：${MIHOMO_CANDIDATE_IP6[$i]:-无}:53"
        done
        echo "0）返回"
        echo "m）手动输入 Mihomo 或 Surge 的 DNS 地址"
        read -r -p "请输入要操作的序号: " choice
        if [ "$choice" = "0" ]; then return 2; fi
        if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && [ "$choice" -le "$MIHOMO_CANDIDATE_COUNT" ]; then
            MIHOMO_ENDPOINT4="$(normalize_mihomo_endpoint_port "${MIHOMO_CANDIDATE_IP4[$choice]}")"
            MIHOMO_ENDPOINT6="$(normalize_mihomo_ipv6_endpoint "${MIHOMO_CANDIDATE_IP6[$choice]}")"
            [ -n "$MIHOMO_ENDPOINT6" ] && MIHOMO_ENDPOINT6="$(normalize_mihomo_endpoint_port "$MIHOMO_ENDPOINT6")"
            return 0
        fi
        [ "$choice" = "m" ] || { echo "❌ 无效选择"; return 1; }
    fi

    MIHOMO_ENDPOINT4="$(read_mihomo_manual_endpoint "" "请输入 Mihomo 或 Surge 的 DNS 地址（IPv4）")" || return 1
    MIHOMO_IP4="${MIHOMO_ENDPOINT4%%:*}"
    MIHOMO_ENDPOINT4="$(normalize_mihomo_endpoint_port "$MIHOMO_ENDPOINT4")"
    derived6=""
    if [ "$MIHOMO_IP4" = "198.18.0.2" ]; then
        derived6="2001:2:0:6152::2"
    else
        if calculate_ip_mac "${MIHOMO_IP4##*.}"; then
            [ "$calculated_ip" = "$MIHOMO_IP4" ] && derived6="$calculated_ip6"
        fi
    fi
    port=""
    [[ "$MIHOMO_ENDPOINT4" == *:* ]] && port="${MIHOMO_ENDPOINT4#*:}"
    [ -n "$derived6" ] && [ -n "$port" ] && derived6="[$derived6]:$port"
    if [ -n "$derived6" ]; then
        if [ "$MIHOMO_IP4" = "198.18.0.2" ]; then
            echo "Surge 预设 DNS 地址（IPv6）：$derived6（未验证连通性）"
        else
            echo "按所选 macvlan 地址规划推导的 Mihomo DNS 地址（IPv6）：$derived6（未验证连通性）"
        fi
        if [ "$MIHOMO_IP4" = "198.18.0.2" ]; then
            read -r -p "请输入 Surge 的 DNS 地址（IPv6，回车采用上述地址；带端口请写 [IPv6]:端口）: " input6
        else
            read -r -p "请输入 Mihomo 或 Surge 的 DNS 地址（IPv6，回车采用上述地址；带端口请写 [IPv6]:端口）: " input6
        fi
    else
        read -r -p "请输入 Mihomo 或 Surge 的 DNS 地址（IPv6，无 IPv6 可直接回车跳过；带端口请写 [IPv6]:端口）: " input6
    fi
    MIHOMO_ENDPOINT6="${input6:-$derived6}"
    if [ -n "$MIHOMO_ENDPOINT6" ]; then
        MIHOMO_ENDPOINT6="$(normalize_mihomo_ipv6_endpoint "$MIHOMO_ENDPOINT6")"
        [ -n "$MIHOMO_ENDPOINT6" ] || return 1
        MIHOMO_ENDPOINT6="$(normalize_mihomo_endpoint_port "$MIHOMO_ENDPOINT6")"
    fi
    return 0
}

mosdns_menu() {
    local choice rc=0
    while true; do
        echo "🔧 mosdns"
        echo "1）安装 mosdns"
        echo "2）设置规则更新"
        echo "0）返回"
        if ! read -r -p "[19 mosdns] 请输入要操作的序号（0 返回主菜单）: " choice; then
            echo
            echo "↩️ 已返回主菜单。"
            return "$rc"
        fi
        case "$choice" in
            0|"")
                echo "↩️ 已返回主菜单。"
                return 0
                ;;
            1) install_mosdns ;;
            2)
                load_mosdns_schedule_asset || {
                    rc=$?
                    echo "❌ 外部脚本加载失败。"
                    continue
                }
                mosdns_configure_existing
                ;;
            *)
                echo "❌ 无效选项，请重新输入。"
                continue
                ;;
        esac
        rc=$?
        echo "----------------------------"
    done
}

mosdns_prompt_isp_upstream() {
    local work_dir="$1"
    local isp_input ip isp_valid
    local -a isp_upstreams=()

    # 运营商 DNS 可选；默认保持原阿里/腾讯行为。
    enable_isp=""
    read -r -p "是否添加运营商 DNS 作为国内优先上游？[y/N]: " enable_isp || return 1
    if [[ "$enable_isp" =~ ^[Yy]$ ]]; then
        yehbp_load_asset "assets/mosdns/isp-upstream.sh" "运营商 DNS 上游脚本" || return 1
        echo "请输入实际运营商 IPv4 / IPv6 DNS，多个地址用空格分隔。"
        echo "请勿输入会转发回 AdGuard Home / mosdns 的路由器地址，以免形成循环。"
        while true; do
            read -r -p "运营商 DNS: " isp_input || return 1
            read -r -a isp_upstreams <<< "$isp_input"
            isp_valid=1
            [ "${#isp_upstreams[@]}" -gt 0 ] || isp_valid=0
            for ip in "${isp_upstreams[@]}"; do
                mosdns_validate_isp_ip "$ip" || isp_valid=0
            done
            [ "$isp_valid" -eq 1 ] && break
            echo "❌ 请至少输入一个有效 IPv4 / IPv6 DNS 地址"
        done
        mosdns_add_isp_upstream "$work_dir" "${isp_upstreams[@]}" || return 1
        echo "✅ 国内运营商优先，原阿里/腾讯同时待命；失败或超过 25 ms 时可采用备用结果"
    fi
}

mosdns_select_upstream_hook() {
    select_mihomo_upstream
    local rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    mihomo="$MIHOMO_ENDPOINT4"
    mihomo6="$MIHOMO_ENDPOINT6"
    mihomo_ip4="${mihomo%%:*}"
    echo "📌 上游 IPv4：$mihomo"
    echo "📌 上游 IPv6：$mihomo6"
}

mosdns_configure_files() {
    local enable_fakeipv6

    # 替换 dns.yaml 里上游 mihomo / gateway
    if [ -f "$WORK_DIR/dns.yaml" ]; then
        sed -i "s#udp://198.18.0.2:53#udp://${mihomo}#g" "$WORK_DIR/dns.yaml"
        sed -i "s#198.18.0.2#${mihomo_ip4}#g" "$WORK_DIR/dns.yaml"
        if [ -n "$mihomo6" ]; then
            sed -i "s#udp://\[2001:2:0:6152::2\]:53#udp://${mihomo6}#g" "$WORK_DIR/dns.yaml"
        fi
        if [ -n "$app_gateway" ] && [ "$app_gateway" != "null" ]; then
            sed -E -i \
                -e "s#(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)#\1${app_gateway}\2#g" \
                -e "s#(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)#\1${app_gateway}\2#g" \
                "$WORK_DIR/dns.yaml"
        fi
    else
        echo "❌ 未找到 ${WORK_DIR}/dns.yaml"
        return 1
    fi

    # fake IPv6 开关：不开时 AAAA 返回 NODATA，避免落到 fake IPv4 造成 AAAA 伪装成 A 链路
    if [ -f "$WORK_DIR/config.yaml" ]; then
        if [ "$mihomo_ip4" = "198.18.0.2" ]; then
            echo "⚠️ Surge fake IPv6 需要确认链路可用，坑较多。"
            read -r -p "是否开启 fake IPv6 解析？[y/N]: " enable_fakeipv6
            if [[ ! "$enable_fakeipv6" =~ ^[Yy]$ ]]; then
                disable_mosdns_fakeipv6 "$WORK_DIR/config.yaml" || return 1
                echo "✅ 已关闭 fake IPv6 解析：AAAA 将返回 NODATA"
            else
                echo "✅ 已开启 fake IPv6 解析：AAAA 将走 forward_fakeipv6"
            fi
        elif [ -z "$mihomo6" ]; then
            echo "⚠️ mihomo 无 IPv6，关闭 fake IPv6 解析。"
            disable_mosdns_fakeipv6 "$WORK_DIR/config.yaml" || return 1
            echo "✅ 已关闭 fake IPv6 解析：AAAA 将返回 NODATA"
        else
            echo "⚠️ mihomo 有 IPv6，是否开启 fake IPv6 解析？"
            read -r -p "是否开启 fake IPv6 解析？[y/N]: " enable_fakeipv6
            if [[ ! "$enable_fakeipv6" =~ ^[Yy]$ ]]; then
                disable_mosdns_fakeipv6 "$WORK_DIR/config.yaml" || return 1
                echo "✅ 已关闭 fake IPv6 解析：AAAA 将返回 NODATA"
            else
                echo "✅ 已开启 fake IPv6 解析：AAAA 将走 forward_fakeipv6"
            fi
        fi
    else
        echo "❌ 未找到 ${WORK_DIR}/config.yaml"
        return 1
    fi

    mosdns_prompt_isp_upstream "$WORK_DIR" || return 1

    # 安装时先关闭规则自动处理，启动成功后再选择是否配置。
    load_mosdns_schedule_asset || return 1
    mosdns_apply_rules_enabled "$WORK_DIR" 0 || return 1
    mosdns_apply_my_mode "$WORK_DIR" 0 || return 1
}

mosdns_after_deploy() {
    echo "✅ mosdns 已启动"
    echo "  容器名称   : ${CONTAINER_NAME}"
    echo "  IPv4 地址  : ${app_ip}"
    if [ "$app_use_ipv6" -eq 1 ]; then
        echo "  IPv6       : ${app_ip6}"
    else
        echo "  IPv6       : 未启用（所选 macvlan 未开启 IPv6 或无 IPv6 子网）"
    fi
    echo "  上游 mihomo / surge : ${mihomo}"
    if [[ "$enable_isp" =~ ^[Yy]$ ]]; then
        echo "  国内上游   : 运营商优先 → 原阿里/腾讯备用"
    else
        echo "  国内上游   : 原阿里/腾讯组合"
    fi
    echo "  macvlan 网络: ${SELECTED_MACVLAN}"
    echo "  MAC        : ${app_mac}"

    # 安装成功后复用已有容器的规则配置流程，无需重新选择容器。
    mosdns_offer_rule_configuration "$dockerapps/$CONTAINER_NAME" "$CONTAINER_NAME" || return 1
}

install_mosdns() {
    local mihomo="" mihomo6="" mihomo_ip4="" enable_isp=""

    local APP_ID="mosdns"
    local APP_TITLE="mosdns"
    local APP_BANNER="🔧 安装 mosdns（需要选择 macvlan 网络）"
    local APP_REPO_URL="https://github.com/perryyeh/mosdns.git"
    local APP_NETWORK_MODES="macvlan"
    local APP_OCTET_PROMPT="请输入 mosdns IPv4 最后一段（1-254，回车默认 119）: "
    local APP_OCTET_DEFAULT="119"
    local APP_DEFAULT_NAME_MACVLAN="mosdns"
    local APP_TEMPLATE_SERVICE="mosdns"
    local APP_TEMPLATE_CONTAINER="mosdns"
    local APP_TEMPLATE_HOST="mosdns"
    local APP_REQUIRE_IPV6_VALUE="1"
    local APP_ENV_FAIL_NOTE="避免影响现有 mosdns"
    local APP_HOOK_AFTER_MACVLAN="mosdns_select_upstream_hook"
    local APP_HOOK_AFTER_RENAME="mosdns_configure_files"
    local APP_HOOK_AFTER_DEPLOY="mosdns_after_deploy"

    yehbp_install_compose_app
}

# ==================== Mihomo ====================

read_mihomo_template_scalar() {
    local template="$1" key="$2" value

    [ -r "$template" ] || return 1
    value="$(awk -v key="$key" '
        $0 ~ "^[[:space:]]*" key ":[[:space:]]*" {
            line = $0
            sub("^[[:space:]]*" key ":[[:space:]]*", "", line)
            sub(/[[:space:]]+#.*/, "", line)
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            quote = substr(line, 1, 1)
            if ((quote == "\"" || quote == sprintf("%c", 39)) && substr(line, length(line), 1) == quote) {
                line = substr(line, 2, length(line) - 2)
            }
            print line
            exit
        }
    ' "$template")"
    [ -n "$value" ] || return 1
    printf '%s\n' "$value"
}

install_mihomo_external_ui() {
    local config_template="$1" ui_dir ui_url archive stage content target backup

    ui_dir="$(read_mihomo_template_scalar "$config_template" "external-ui")" || {
        echo "❌ 无法从 $config_template 读取 external-ui。"
        return 1
    }
    ui_url="$(read_mihomo_template_scalar "$config_template" "external-ui-url")" || {
        echo "❌ 无法从 $config_template 读取 external-ui-url。"
        return 1
    }
    case "$ui_dir" in
        ""|/*|.|..|../*|*/../*|*/..)
            echo "❌ external-ui 必须是安装目录内的相对路径：$ui_dir"
            return 1
            ;;
    esac

    require_curl_for_configured_proxy || return 1
    archive="$(mktemp "$WORK_DIR/.mihomo-ui.XXXXXX")" || return 1
    stage="$(mktemp -d "$WORK_DIR/.mihomo-ui.XXXXXX")" || {
        rm -f "$archive"
        return 1
    }
    content="$stage/content"

    echo "⬇️ 正在从模板 external-ui-url 下载 Mihomo UI…"
    local ui_attempt ui_download_ok=0
    for ui_attempt in 1 2 3; do
        if yehbp_curl --connect-timeout 15 --max-time 120 --fail --location --silent --show-error "$ui_url" -o "$archive"; then
            ui_download_ok=1
            break
        fi
        [ "$ui_attempt" -lt 3 ] && sleep "$ui_attempt"
    done
    if [ "$ui_download_ok" -ne 1 ]; then
        echo "❌ Mihomo UI 下载失败，取消安装。"
        rm -rf "$stage" "$archive"
        return 1
    fi
    if ! tar -tzf "$archive" >/dev/null 2>&1; then
        echo "❌ external-ui-url 未返回有效的 tar.gz 归档，取消安装。"
        rm -rf "$stage" "$archive"
        return 1
    fi
    if ! repo_extract_archive "$archive" "$stage"; then
        echo "❌ Mihomo UI 归档必须只有一个顶层目录，取消安装。"
        rm -rf "$stage" "$archive"
        return 1
    fi

    mkdir -p "$content" || { rm -rf "$stage" "$archive"; return 1; }
    if ! mv "$stage/$REPO_ARCHIVE_ROOT"/* "$content"/ 2>/dev/null || [ ! -f "$content/index.html" ]; then
        echo "❌ Mihomo UI 解压或内容校验失败（缺少 index.html），取消安装。"
        rm -rf "$stage" "$archive"
        return 1
    fi

    target="$WORK_DIR/$ui_dir"
    backup="$WORK_DIR/.mihomo-ui.previous-$$"
    mkdir -p "$(dirname "$target")" || { rm -rf "$stage" "$archive"; return 1; }
    if [ -e "$target" ]; then
        mv "$target" "$backup" || { rm -rf "$stage" "$archive"; return 1; }
    fi
    if ! mv "$content" "$target"; then
        echo "❌ Mihomo UI 替换失败。"
        [ -e "$backup" ] && mv "$backup" "$target" || true
        rm -rf "$stage" "$archive"
        return 1
    fi
    rm -rf "$backup" "$stage" "$archive"
    echo "✅ 已将最新 Mihomo UI 安装到：${ui_dir}（来源：模板 external-ui-url）"
}

mihomo_check_templates() {
    mihomo_config_template="config.${app_mode}.yaml"
    if [ ! -f "$WORK_DIR/$mihomo_config_template" ]; then
        echo "❌ 缺少 mihomo 配置模板：$mihomo_config_template"
        return 1
    fi
    if [ "$app_mode" = "macvlan" ] && [ ! -f "$WORK_DIR/subscription.macvlan.yaml" ]; then
        echo "❌ 缺少 Mihomo macvlan 订阅覆盖模板：subscription.macvlan.yaml"
        return 1
    fi
}

mihomo_prepare_files() {
    cp "$WORK_DIR/$mihomo_config_template" "$WORK_DIR/config.yaml" || return 1
    echo "✅ 已选择 mihomo 配置模板：$mihomo_config_template -> config.yaml"

    if [ ! -c /dev/net/tun ]; then
        # Only adjust the generated compose.yaml. Keep both upstream templates
        # and the generated Mihomo config unchanged for later TUN debugging.
        local compose_tmp awk_rc=0
        compose_tmp="$(mktemp "$WORK_DIR/.compose.tun.XXXXXX")" || return 1
        awk '
            { lines[NR] = $0 }
            END {
                matches = 0
                for (i = 1; i <= NR; i++) {
                    if (lines[i] == "    devices:" && i < NR && lines[i + 1] == "      - /dev/net/tun:/dev/net/tun") {
                        matches++
                        skip[i] = 1
                        skip[i + 1] = 1
                        i++
                    }
                }
                unmatched = 0
                for (i = 1; i <= NR; i++) {
                    if (!skip[i] && index(lines[i], "/dev/net/tun") > 0) {
                        unmatched = 1
                    }
                }
                if (matches > 1 || unmatched) {
                    exit 2
                }
                for (i = 1; i <= NR; i++) {
                    if (!skip[i]) print lines[i]
                }
            }
        ' "$WORK_DIR/compose.yaml" > "$compose_tmp" || awk_rc=$?
        if [ "$awk_rc" -ne 0 ]; then
            rm -f -- "$compose_tmp"
            if [ "$awk_rc" -eq 2 ]; then
                echo "❌ 未识别的 TUN 设备映射，未修改 Compose。"
            fi
            return 1
        fi
        mv -f -- "$compose_tmp" "$WORK_DIR/compose.yaml" || { rm -f -- "$compose_tmp"; return 1; }
        if [ "$app_mode" = "macvlan" ]; then
            MIHOMO_TUN_DEVICE_SKIPPED="$CONTAINER_NAME"
            echo "⚠️ 宿主机无 TUN：仅从生成的 compose.yaml 移除了设备映射；Mihomo 配置仍启用 TUN，需自行调试。"
        else
            echo "ℹ️ 宿主机无 TUN：host 模板无设备映射。"
        fi
    fi

    install_mihomo_external_ui "$WORK_DIR/$mihomo_config_template" || return 1
    install_mihomo_geodata "$WORK_DIR/$mihomo_config_template" || return 1
}

read_mihomo_geox_url() {
    local file="$1" key="$2" value
    value="$(awk -v key="$key" '
        /^geox-url:[[:space:]]*(#.*)?$/ { in_block = 1; next }
        in_block && /^[^[:space:]#]/ { in_block = 0 }
        in_block && $0 ~ "^[[:space:]]+" key ":[[:space:]]*" {
            sub("^[[:space:]]+" key ":[[:space:]]*", "")
            sub(/[[:space:]]+#.*$/, "")
            sub(/[[:space:]]+$/, "")
            print
            exit
        }
    ' "$file")"
    local sq="'"
    case "$value" in
        \"*\") value="${value#\"}" ; value="${value%\"}" ;;
        "$sq"*"$sq") value="${value#"$sq"}" ; value="${value%"$sq"}" ;;
    esac
    [ -n "$value" ] || return 1
    printf '%s\n' "$value"
}

install_mihomo_geodata() {
    local config_template="$1"
    local entry key filename url target tmp_file attempt ok

    for entry in "geoip:geoip.dat" "geosite:geosite.dat" "mmdb:country.mmdb"; do
        key="${entry%%:*}"
        filename="${entry#*:}"
        url="$(read_mihomo_geox_url "$config_template" "$key")" || continue
        target="$WORK_DIR/$filename"

        if [ -f "$target" ] && [ ! -L "$target" ] && [ -s "$target" ]; then
            continue
        fi
        if [ -n "${TARGET_DIR:-}" ] && [ "$TARGET_DIR" != "$WORK_DIR" ] && [ -f "$TARGET_DIR/$filename" ] && [ ! -L "$TARGET_DIR/$filename" ] && [ -s "$TARGET_DIR/$filename" ]; then
            if cp -p "$TARGET_DIR/$filename" "$target"; then
                echo "ℹ️ 复用已有 Mihomo 数据库：${filename}"
                continue
            fi
        fi

        require_curl_for_configured_proxy || return 1
        tmp_file="$(mktemp "$WORK_DIR/.${filename}.XXXXXX")" || return 1
        echo "⬇️ 正在下载 Mihomo 数据库：${filename}…"
        ok=0
        for attempt in 1 2 3; do
            if yehbp_curl --connect-timeout 15 --max-time 180 --fail --location --silent --show-error "$url" -o "$tmp_file" && [ -s "$tmp_file" ]; then
                ok=1
                break
            fi
            [ "$attempt" -lt 3 ] && sleep "$attempt"
        done
        if [ "$ok" -ne 1 ]; then
            rm -f -- "$tmp_file"
            echo "❌ Mihomo 数据库下载失败（${filename}），取消安装。"
            return 1
        fi
        if ! chmod 0644 "$tmp_file" || ! mv -f -- "$tmp_file" "$target"; then
            rm -f -- "$tmp_file"
            echo "❌ Mihomo 数据库写入失败（${filename}）。"
            return 1
        fi
    done
}

mihomo_after_rename() {
    # macvlan 模式替换 config.yaml 里的网关；host 模式保持仓库默认配置
    if [ "$app_mode" = "macvlan" ] && [ -f "$WORK_DIR/config.yaml" ] && [ -n "$app_gateway" ] && [ "$app_gateway" != "null" ]; then
        sed -E -i \
            -e "s/(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)/\1${app_gateway}\2/g" \
            -e "s/(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)/\1${app_gateway}\2/g" \
            "$WORK_DIR/config.yaml" "$WORK_DIR/subscription.macvlan.yaml"
    fi
}

mihomo_after_env() {
    if [ "$app_mode" = "macvlan" ] && [ "$app_use_ipv6" -eq 0 ]; then
        remove_config_ipv6_fields "$WORK_DIR/config.yaml"
        remove_config_ipv6_fields "$WORK_DIR/subscription.macvlan.yaml"
    fi
}

mihomo_after_deploy() {
    local host_ip
    echo "✅ mihomo 已启动"
    echo "容器名称：${CONTAINER_NAME}"
    echo "网络模式：${app_mode}"
    if [ "$app_mode" = "macvlan" ]; then
        echo "macvlan 网络：${SELECTED_MACVLAN}"
        echo "IPv4 地址：${app_ip}"
        echo "MAC 地址：${app_mac}"
        echo "访问地址：http://${app_ip}:9090/ui/  密码：admin"
        if [ "$app_use_ipv6" -eq 1 ] && [ -n "$app_ip6" ]; then
            echo "IPv6：${app_ip6}"
            echo "IPv6 访问：http://[${app_ip6}]:9090/ui/  密码：admin"
        else
            echo "IPv6：未启用（所选 macvlan 未开启 IPv6 或无 IPv6 子网）"
        fi
    else
        host_ip="$(yehbp_app_detect_host_ip)"
        if [ -n "$host_ip" ]; then
            echo "访问地址：http://${host_ip}:9090/ui/  密码：admin"
        else
            echo "访问地址：http://<宿主机IP>:9090/ui/  密码：admin"
        fi
        echo "⚠️ host 模式会直接占用宿主机端口，请确认 7890/7891/7892/9090 等端口没有冲突。"
    fi
}

install_mihomo() {
    local MIHOMO_TUN_DEVICE_SKIPPED="" mihomo_config_template=""

    local APP_ID="mihomo"
    local APP_TITLE="mihomo"
    local APP_BANNER="🔧 安装 mihomo"
    local APP_REPO_URL="yehbp-assets://mihomo/template"
    local APP_NETWORK_MODES="host_macvlan"
    local APP_DEFAULT_NETWORK_MODE="macvlan"
    local APP_HOST_DESC="使用宿主机网络，适合在外回家"
    local APP_MACVLAN_DESC="独立 LAN IP/MAC，适合旁路由"
    local APP_HOST_WARN="⚠️ host 模式会直接占用宿主机端口，请确认 7890/7891/7892/9090 等端口没有冲突。"
    local APP_OCTET_PROMPT="请输入 mihomo IPv4 最后一段（1-254，回车默认 120）: "
    local APP_OCTET_DEFAULT="120"
    local APP_DEFAULT_NAME_MACVLAN="mihomo"
    local APP_DEFAULT_NAME_HOST="mihomoin"
    local APP_TEMPLATE_SERVICE="mihomo"
    local APP_TEMPLATE_CONTAINER="mihomo"
    local APP_TEMPLATE_HOST="mihomo"
    local APP_MODE_COMPOSE_TEMPLATE="1"
    local APP_ENV_INCLUDE_GATEWAY="1"
    local APP_REQUIRE_IPV6_VALUE="1"
    local APP_ENV_FAIL_NOTE="避免断网"
    local APP_HOOK_BEFORE_TEMPLATE_COPY="mihomo_check_templates"
    local APP_HOOK_PREPARE_FILES="mihomo_prepare_files"
    local APP_HOOK_AFTER_RENAME="mihomo_after_rename"
    local APP_HOOK_AFTER_ENV="mihomo_after_env"
    local APP_HOOK_AFTER_DEPLOY="mihomo_after_deploy"

    yehbp_install_compose_app
}

# ==================== ddns-go ====================

ddnsgo_after_deploy() {
    local ddns_port=9876 host_ip
    echo "✅ ddns-go 已启动"
    echo "容器名称：${CONTAINER_NAME}"
    echo "网络模式：${app_mode}"

    if [ "$app_mode" = "macvlan" ]; then
        echo "macvlan 网络：${SELECTED_MACVLAN}"
        echo "IPv4 地址：${app_ip}"
        echo "MAC 地址：${app_mac}"
        echo "访问地址：http://${app_ip}:${ddns_port}/"
        if [ "$app_use_ipv6" -eq 1 ] && [ -n "$app_ip6" ]; then
            echo "IPv6 地址：${app_ip6}"
            echo "IPv6 访问：http://[${app_ip6}]:${ddns_port}/"
        else
            echo "IPv6：未启用（所选 macvlan 未开启 IPv6 或无 IPv6 子网）"
        fi
    else
        host_ip="$(yehbp_app_detect_host_ip)"
        if [ -n "$host_ip" ]; then
            echo "访问地址：http://${host_ip}:${ddns_port}/"
        else
            echo "访问地址：http://<宿主机IP>:${ddns_port}/"
        fi
        echo "⚠️ host 模式会直接占用宿主机端口，请确认 9876 及 ddns-go 内部配置的端口没有冲突。"
    fi
}

install_ddnsgo() {
    local APP_ID="ddnsgo"
    local APP_TITLE="ddns-go"
    local APP_BANNER="🔧 安装 ddns-go"
    local APP_REPO_URL="yehbp-assets://ddnsgo"
    local APP_NETWORK_MODES="host_macvlan"
    local APP_DEFAULT_NETWORK_MODE="host"
    local APP_HOST_DESC="使用宿主机网络，适合有 IPv4 + IPv6 的环境"
    local APP_MACVLAN_DESC="独立 LAN IP/MAC，适合只有 IPv4 的环境"
    local APP_HOST_WARN="⚠️ host 模式会直接占用宿主机端口，请确认 9876 及 ddns-go 内部配置的端口没有冲突。"
    local APP_OCTET_PROMPT="请输入 ddns-go IPv4 最后一段（1-254，回车默认 198）: "
    local APP_OCTET_DEFAULT="198"
    local APP_DEFAULT_NAME_MACVLAN="ddnsgo"
    local APP_DEFAULT_NAME_HOST="ddnsgo"
    local APP_TEMPLATE_SERVICE="ddns-go"
    local APP_TEMPLATE_CONTAINER="ddnsgo"
    local APP_TEMPLATE_HOST="ddnsgo"
    local APP_MODE_COMPOSE_TEMPLATE="1"
    local APP_ENV_FAIL_NOTE="避免影响现有 ddns-go"
    local APP_HOOK_AFTER_DEPLOY="ddnsgo_after_deploy"

    yehbp_install_compose_app
}

# ==================== Lucky ====================

lucky_after_deploy() {
    local lucky_port=16601 host_ip
    echo "✅ Lucky 已启动"
    echo "容器名称：${CONTAINER_NAME}"
    echo "网络模式：${app_mode}"

    if [ "$app_mode" = "macvlan" ]; then
        echo "macvlan 网络：${SELECTED_MACVLAN}"
        echo "IPv4 地址：${app_ip}"
        echo "MAC 地址：${app_mac}"
        echo "访问地址：http://${app_ip}:${lucky_port}/"
        if [ "$app_use_ipv6" -eq 1 ] && [ -n "$app_ip6" ]; then
            echo "IPv6 地址：${app_ip6}"
            echo "IPv6 访问：http://[${app_ip6}]:${lucky_port}/"
        else
            echo "IPv6：未启用（所选 macvlan 未开启 IPv6 或无 IPv6 子网）"
        fi
    else
        host_ip="$(yehbp_app_detect_host_ip)"
        if [ -n "$host_ip" ]; then
            echo "访问地址：http://${host_ip}:${lucky_port}/"
        else
            echo "访问地址：http://<宿主机IP>:${lucky_port}/"
        fi
        echo "⚠️ host 模式会直接占用宿主机端口，请确认 16601 及 Lucky 内部配置的端口没有冲突。"
    fi
}

install_lucky() {
    local APP_ID="lucky"
    local APP_TITLE="Lucky"
    local APP_BANNER="🔧 安装 Lucky"
    local APP_REPO_URL="yehbp-assets://lucky"
    local APP_NETWORK_MODES="host_macvlan"
    local APP_DEFAULT_NETWORK_MODE="host"
    local APP_HOST_DESC="使用宿主机网络，适合有 IPv4 + IPv6 的环境"
    local APP_MACVLAN_DESC="独立 LAN IP/MAC，适合只有 IPv4 的环境"
    local APP_HOST_WARN="⚠️ host 模式会直接占用宿主机端口，请确认 16601 及 Lucky 内部配置的端口没有冲突。"
    local APP_OCTET_PROMPT="请输入 Lucky IPv4 最后一段（1-254，回车默认 166）: "
    local APP_OCTET_DEFAULT="166"
    local APP_DEFAULT_NAME_MACVLAN="lucky"
    local APP_DEFAULT_NAME_HOST="lucky"
    local APP_TEMPLATE_SERVICE="lucky"
    local APP_TEMPLATE_CONTAINER="lucky"
    local APP_TEMPLATE_HOST="lucky"
    local APP_MODE_COMPOSE_TEMPLATE="1"
    local APP_ENV_FAIL_NOTE="避免影响现有 lucky"
    local APP_HOOK_AFTER_DEPLOY="lucky_after_deploy"

    yehbp_install_compose_app
}

# ========== Portainer 与 Portainer Agent 管理 ==========

_portainer_deploy_staged_compose() {
    local label="$1" svc="$2" target_dir="$3" stage_dir="$4" ts="$5"
    shift 5
    local -a compose_cmd=("$@")
    local backup_cname="" old_running="" bak_dir=""

    echo "🔎 ${label} compose 校验..."
    if ! (cd "$stage_dir" && "${compose_cmd[@]}" -p "$svc" -f compose.yaml config >/dev/null); then
        echo "❌ ${label} compose 校验失败，未修改现役容器与目录。"
        rm -rf -- "$stage_dir"
        return 1
    fi

    if docker ps -a --format '{{.Names}}' | grep -qx "$svc"; then
        backup_cname="${svc}.bak-${ts}"
        old_running="$(docker inspect -f '{{.State.Running}}' "$svc" 2>/dev/null || echo "")"
        if docker ps -a --format '{{.Names}}' | grep -qx "$backup_cname"; then
            echo "❌ 备份容器名已存在：$backup_cname（请手动处理后重试）"
            rm -rf -- "$stage_dir"
            return 1
        fi
        echo "🧩 发现旧 ${label} 容器，先停止并重命名为备份：$backup_cname"
        docker stop "$svc" >/dev/null 2>&1 || true
        if ! docker rename "$svc" "$backup_cname"; then
            echo "❌ 旧 ${label} 容器重命名失败，正在恢复旧容器状态..."
            [ "$old_running" = "true" ] && docker start "$svc" >/dev/null 2>&1 || true
            rm -rf -- "$stage_dir"
            return 1
        fi
    fi

    _portainer_rollback_container() {
        if docker ps -a --format '{{.Names}}' | grep -qx "$svc"; then
            docker rm -f "$svc" >/dev/null 2>&1 || true
        fi
        if [ -n "$backup_cname" ] && docker ps -a --format '{{.Names}}' | grep -qx "$backup_cname"; then
            docker rename "$backup_cname" "$svc" >/dev/null 2>&1 || true
            [ "$old_running" = "true" ] && docker start "$svc" >/dev/null 2>&1 || true
            echo "🔁 已回滚恢复旧 ${label} 容器：$svc"
        fi
    }

    if [ -d "$target_dir" ]; then
        bak_dir="${target_dir}.bak-${ts}"
        echo "🔄 检测到现有 ${label} 目录，替换安装：$target_dir -> $bak_dir"
        if ! mv "$target_dir" "$bak_dir"; then
            echo "❌ 备份旧 ${label} 目录失败，正在回滚..."
            _portainer_rollback_container
            rm -rf -- "$stage_dir"
            return 1
        fi
    else
        echo "⬇️ 首次安装 ${label}：$target_dir"
    fi

    if ! mv "$stage_dir" "$target_dir"; then
        echo "❌ 切换 ${label} 目录失败，正在回滚..."
        if [ -n "$bak_dir" ] && [ -d "$bak_dir" ]; then
            mv "$bak_dir" "$target_dir" 2>/dev/null || true
            echo "🔁 已回滚恢复旧 ${label} 目录：$target_dir"
        fi
        _portainer_rollback_container
        rm -rf -- "$stage_dir"
        return 1
    fi

    echo "🚀 使用 compose 启动 ${label}..."
    if ! (cd "$target_dir" && yehbp_compose_up "${compose_cmd[@]}" -p "$svc" -f compose.yaml up -d); then
        echo "❌ ${label} 启动失败，正在回滚..."
        if [ -n "$bak_dir" ] && [ -d "$bak_dir" ]; then
            rm -rf -- "$target_dir" 2>/dev/null || true
            mv "$bak_dir" "$target_dir" 2>/dev/null || true
            echo "🔁 已回滚恢复旧 ${label} 目录：$target_dir"
        else
            rm -rf -- "$target_dir" 2>/dev/null || true
        fi
        _portainer_rollback_container
        return 1
    fi

    if [ -n "$backup_cname" ] && docker ps -a --format '{{.Names}}' | grep -qx "$backup_cname"; then
        docker rm -f "$backup_cname" >/dev/null 2>&1 || true
    fi
    return 0
}

install_portainer() {
    local dockerapps portainer_dir stage_dir compose_file stage_compose stage_env ts host_ip
    local -a COMPOSE

    echo "🧩 安装 Portainer Server"
    select_dockerapps_dir "portainer"
    case $? in
      0) dockerapps="$SELECTED_DOCKERAPPS_DIR" ;;
      2) echo "✅ 已退出 portainer 安装。"; return 0 ;;
      *) return 1 ;;
    esac
    portainer_agent_secret
    case $? in 0) ;; 2) return 0 ;; *) return 1 ;; esac

    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE=(docker-compose)
    else
        echo "❌ 未找到 docker compose / docker-compose，无法用 compose 管理 Portainer。"
        return 1
    fi
    if configured_socks5_proxy >/dev/null; then
        yehbp_require_compose_pull_never "${COMPOSE[@]}" || return 1
    fi

    portainer_dir="${dockerapps}/portainer"
    compose_file="${portainer_dir}/compose.yaml"
    ts="$(date +%Y%m%d-%H%M%S)"

    yehbp_prefetch_image 'portainer/portainer-ce:lts' "$dockerapps" || return 1

    stage_dir="$(mktemp -d "${dockerapps}/.portainer.next.XXXXXX")" || return 1
    stage_compose="${stage_dir}/compose.yaml"
    stage_env="${stage_dir}/.env"

    if ! {
        printf '%s\n' 'services:' '  portainer:' '    image: portainer/portainer-ce:lts' '    container_name: portainer' '    restart: always'
        if [ -n "$PORTAINER_AGENT_SECRET" ]; then
            printf '%s\n' '    env_file:' '      - .env'
        fi
        printf '%s\n' '    ports:' '      - "9443:9443"' '    volumes:' '      - /var/run/docker.sock:/var/run/docker.sock' '      - ./:/data'
    } > "$stage_compose"; then
        rm -rf -- "$stage_dir"
        return 1
    fi
    if [ -n "$PORTAINER_AGENT_SECRET" ]; then
        if ! (umask 077 && printf 'AGENT_SECRET=%s\n' "$PORTAINER_AGENT_SECRET" > "$stage_env") || ! chmod 0600 "$stage_env"; then
            rm -rf -- "$stage_dir"
            return 1
        fi
    fi

    _portainer_deploy_staged_compose "Portainer" "portainer" "$portainer_dir" "$stage_dir" "$ts" "${COMPOSE[@]}" || return 1

    host_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    [ -z "$host_ip" ] && host_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    echo "✅ Portainer 已用 compose 启动"
    echo "  容器名称：portainer"
    echo "  compose 文件：$compose_file"
    if [ -n "$host_ip" ]; then
        echo "  访问地址：https://${host_ip}:9443"
    else
        echo "  访问地址：https://<宿主机IP>:9443"
    fi
}

portainer_agent_secret() {
    local choice secret
    while true; do
        echo "Portainer Agent 认证方式："
        echo "  1）不设置 AGENT_SECRET（默认）"
        echo "  2）生成随机 AGENT_SECRET"
        echo "  3）输入现有 AGENT_SECRET"
        echo "  0）返回"
        read -r -p "请输入要操作的序号: " choice
        choice="${choice:-1}"
        case "$choice" in
            1)
                PORTAINER_AGENT_SECRET=""
                PORTAINER_AGENT_SECRET_SOURCE="none"
                return 0
                ;;
            2)
                if command -v openssl >/dev/null 2>&1; then
                    secret="$(openssl rand -hex 32)" || return 1
                elif command -v python3 >/dev/null 2>&1; then
                    secret="$(python3 -c 'import secrets; print(secrets.token_hex(32))')" || return 1
                else
                    echo "❌ 生成 AGENT_SECRET 需要 openssl 或 python3。"
                    return 1
                fi
                PORTAINER_AGENT_SECRET="$secret"
                PORTAINER_AGENT_SECRET_SOURCE="generated"
                return 0
                ;;
            3)
                read -r -s -p "请输入现有 AGENT_SECRET: " secret
                echo
                if [[ ! "$secret" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || [ "${#secret}" -gt 256 ]; then
                    echo "❌ AGENT_SECRET 仅可包含字母、数字和 . _ ~ + / = -，长度为 1–256。"
                    continue
                fi
                PORTAINER_AGENT_SECRET="$secret"
                PORTAINER_AGENT_SECRET_SOURCE="existing"
                return 0
                ;;
            0) return 2 ;;
            *) echo "❌ 请输入 0、1、2 或 3。" ;;
        esac
    done
}

# 仅处理 YehBP 生成的单服务 Compose 文件：若尚未使用 .env，则在
# container_name 后插入 env_file。不会猜测或改写其他 YAML 结构。
portainer_enable_agent_secret_env_file() {
    local compose_file="$1" service="$2" tmp

    [[ "$service" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
    if awk -v service="$service" '
        $0 == "  " service ":" { in_service=1; next }
        in_service && $0 ~ /^  [A-Za-z0-9_.-]+:$/ { in_service=0 }
        in_service && $0 ~ /^    env_file:[[:space:]]*$/ { found=1 }
        END { exit !found }
    ' "$compose_file"; then
        if awk -v service="$service" '
            $0 == "  " service ":" { in_service=1; next }
            in_service && $0 ~ /^  [A-Za-z0-9_.-]+:$/ { in_service=0 }
            in_service && $0 ~ /^      -[[:space:]]*\.env[[:space:]]*$/ { found=1 }
            END { exit !found }
        ' "$compose_file"; then
            return 0
        fi
        echo "❌ $compose_file 的 $service 已使用非 .env 的 env_file；为避免错误改写，未修改配置。"
        return 1
    fi

    tmp="$(mktemp "${compose_file}.tmp.XXXXXX")" || return 1
    if ! awk -v service="$service" '
        $0 == "  " service ":" { in_service=1 }
        in_service && $0 ~ /^  [A-Za-z0-9_.-]+:$/ && $0 != "  " service ":" { in_service=0 }
        { print }
        in_service && !inserted && $0 ~ /^    container_name:[[:space:]]/ {
            print "    env_file:"
            print "      - .env"
            inserted=1
        }
        END { exit !inserted }
    ' "$compose_file" > "$tmp"; then
        rm -f "$tmp"
        echo "❌ 未找到 $service 的 container_name；仅支持 YehBP 生成的 Portainer Compose 配置。"
        return 1
    fi
    mv "$tmp" "$compose_file" || { rm -f "$tmp"; return 1; }
}

configure_portainer_agent_secret_one() {
    local id="$1" name="$2" compose_dir compose_file service project env_file
    local compose_backup env_backup env_tmp ts old_env_exists actual_env
    local -a COMPOSE

    compose_dir="$(docker inspect -f '{{with index .Config.Labels "com.docker.compose.project.working_dir"}}{{.}}{{end}}' "$id" 2>/dev/null || true)"
    compose_file="$(docker inspect -f '{{with index .Config.Labels "com.docker.compose.project.config_files"}}{{.}}{{end}}' "$id" 2>/dev/null || true)"
    service="$(docker inspect -f '{{with index .Config.Labels "com.docker.compose.service"}}{{.}}{{end}}' "$id" 2>/dev/null || true)"
    project="$(docker inspect -f '{{with index .Config.Labels "com.docker.compose.project"}}{{.}}{{end}}' "$id" 2>/dev/null || true)"
    [ -n "$compose_file" ] || compose_file="$(find_standard_compose_file "$compose_dir" || true)"
    if [[ "$compose_dir" != /* ]] || [ ! -d "$compose_dir" ] || [[ "$compose_file" != "$compose_dir"/* ]] || [ ! -f "$compose_file" ] || [ -z "$service" ] || [ -z "$project" ]; then
        echo "❌ 选中的容器不是具有完整 Compose 标签的本地部署；为确保 Secret 可持久化，未修改。"
        return 1
    fi
    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE=(docker-compose)
    else
        echo "❌ 未找到 docker compose / docker-compose。"
        return 1
    fi


    ts="$(date +%Y%m%d-%H%M%S)"
    env_file="${compose_dir}/.env"
    compose_backup="${compose_file}.bak-${ts}"
    env_backup="${env_file}.bak-${ts}"
    cp -a "$compose_file" "$compose_backup" || return 1
    old_env_exists=0
    if [ -f "$env_file" ]; then
        cp -a "$env_file" "$env_backup" || return 1
        old_env_exists=1
    fi
    portainer_enable_agent_secret_env_file "$compose_file" "$service" || return 1
    env_tmp="$(mktemp "${env_file}.tmp.XXXXXX")" || return 1
    if ! (
        umask 077
        if [ -f "$env_file" ]; then
            grep -v '^AGENT_SECRET=' "$env_file" > "$env_tmp" || true
        else
            : > "$env_tmp"
        fi
        printf 'AGENT_SECRET=%s\n' "$PORTAINER_AGENT_SECRET" >> "$env_tmp"
        chmod 0600 "$env_tmp"
        mv "$env_tmp" "$env_file"
    ); then
        rm -f "$env_tmp"
        cp -a "$compose_backup" "$compose_file"
        [ "$old_env_exists" -eq 1 ] && cp -a "$env_backup" "$env_file" || rm -f "$env_file"
        echo "❌ 写入 .env 失败，已恢复 Compose 配置。"
        return 1
    fi
    if ! (cd "$compose_dir" && "${COMPOSE[@]}" -p "$project" -f "$compose_file" config >/dev/null); then
        cp -a "$compose_backup" "$compose_file"
        [ "$old_env_exists" -eq 1 ] && cp -a "$env_backup" "$env_file" || rm -f "$env_file"
        echo "❌ Compose 校验失败，已恢复配置文件。"
        return 1
    fi
    echo "🔄 正在重建 $name 以应用 AGENT_SECRET..."
    if ! (cd "$compose_dir" && "${COMPOSE[@]}" -p "$project" -f "$compose_file" up -d --force-recreate "$service"); then
        cp -a "$compose_backup" "$compose_file"
        [ "$old_env_exists" -eq 1 ] && cp -a "$env_backup" "$env_file" || rm -f "$env_file"
        echo "❌ 重建失败，已恢复配置文件；请检查容器状态。"
        return 1
    fi
    actual_env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$name" 2>/dev/null || true)"
    if ! docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null | grep -qx true || ! printf '%s\n' "$actual_env" | grep -q '^AGENT_SECRET='; then
        echo "❌ 容器重建后未运行或未检测到 AGENT_SECRET；配置备份保留在 ${compose_backup}。"
        return 1
    fi
    echo "✅ 已为 $name 配置 AGENT_SECRET 并重建容器。"
    echo "🧩 已备份 Compose 配置：$compose_backup"
    if [ "$old_env_exists" -eq 1 ]; then
        echo "🧩 已备份原 .env：$env_backup"
    fi
}

configure_portainer_agent_secret() {
    local -a ids=() names=()
    local id name image status role choice index

    echo "🔐 配置 Portainer AGENT_SECRET"
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
        echo "❌ Docker 服务不可用或当前用户无权访问。"
        return 1
    fi
    echo "检测到以下 Portainer 容器："
    while IFS=$'\t' read -r id name image status; do
        case "$image" in
            *portainer/portainer-ce*|*portainer/portainer-ee*) role="Server" ;;
            *portainer/agent*) role="Agent" ;;
            *) continue ;;
        esac
        ids+=("$id")
        names+=("$name")
        printf '  %d）%s | %s | 镜像：%s | 状态：%s\n' "${#ids[@]}" "$name" "$role" "$image" "$status"
    done < <(docker ps -a --no-trunc --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}')
    if [ ${#ids[@]} -eq 0 ]; then
        echo "ℹ️ 未发现 Portainer Server 或 Agent 容器。"
        return 0
    fi
    echo "  0）返回"
    read -r -p "请输入要操作的序号: " choice
    if [ -z "$choice" ] || [ "$choice" = "0" ]; then
        echo "已取消配置。"
        return 0
    elif [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#ids[@]}" ]; then
        index=$((choice - 1))
    else
        echo "❌ 无效序号。"
        return 1
    fi

    portainer_agent_secret
    case $? in
        0) ;;
        2) echo "已取消配置。"; return 0 ;;
        *) return 1 ;;
    esac
    if [ -z "$PORTAINER_AGENT_SECRET" ]; then
        echo "ℹ️ 未设置 AGENT_SECRET，未修改容器。"
        return 0
    fi
    configure_portainer_agent_secret_one "${ids[$index]}" "${names[$index]}" || return 1
    if [ "$PORTAINER_AGENT_SECRET_SOURCE" = "generated" ]; then
        echo "⚠️ 请保存此 AGENT_SECRET，并在同一 Portainer Server 管理的全部 Server/Agent 上配置相同值：$PORTAINER_AGENT_SECRET"
    fi
}

install_portainer_agent() {
    local dockerapps agent_dir stage_dir compose_file stage_compose stage_env ts docker_root host_ip
    local -a COMPOSE

    echo "🧩 安装 Portainer Agent"
    select_dockerapps_dir "portainer agent"
    case $? in
      0) dockerapps="$SELECTED_DOCKERAPPS_DIR" ;;
      2) echo "✅ 已退出 portainer agent 安装。"; return 0 ;;
      *) return 1 ;;
    esac
    portainer_agent_secret
    case $? in 0) ;; 2) return 0 ;; *) return 1 ;; esac

    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE=(docker-compose)
    else
        echo "❌ 未找到 docker compose / docker-compose，无法用 compose 管理 Portainer Agent。"
        return 1
    fi
    if configured_socks5_proxy >/dev/null; then
        yehbp_require_compose_pull_never "${COMPOSE[@]}" || return 1
    fi
    docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)"
    if [ -z "$docker_root" ] || [ ! -d "${docker_root}/volumes" ]; then
        echo "❌ 无法识别 Docker volume 目录。"
        return 1
    fi

    agent_dir="${dockerapps}/portainer_agent"
    compose_file="${agent_dir}/compose.yaml"
    ts="$(date +%Y%m%d-%H%M%S)"
    yehbp_prefetch_image 'portainer/agent:lts' "$dockerapps" || return 1

    stage_dir="$(mktemp -d "${dockerapps}/.portainer_agent.next.XXXXXX")" || return 1
    stage_compose="${stage_dir}/compose.yaml"
    stage_env="${stage_dir}/.env"
    if ! mkdir -p "${stage_dir}/data"; then
        rm -rf -- "$stage_dir"
        return 1
    fi

    if ! {
        printf '%s\n' 'services:' '  portainer_agent:' '    image: portainer/agent:lts' '    container_name: portainer_agent' '    restart: always' '    ports:' '      - "9001:9001"'
        if [ -n "$PORTAINER_AGENT_SECRET" ]; then
            printf '%s\n' '    env_file:' '      - .env'
        fi
        printf '%s\n' '    volumes:' '      - /var/run/docker.sock:/var/run/docker.sock' "      - ${docker_root}/volumes:/var/lib/docker/volumes" '      - ./data:/data'
    } > "$stage_compose"; then
        rm -rf -- "$stage_dir"
        return 1
    fi
    if [ -n "$PORTAINER_AGENT_SECRET" ]; then
        if ! (umask 077 && printf 'AGENT_SECRET=%s\n' "$PORTAINER_AGENT_SECRET" > "$stage_env") || ! chmod 0600 "$stage_env"; then
            rm -rf -- "$stage_dir"
            return 1
        fi
    fi

    _portainer_deploy_staged_compose "Portainer Agent" "portainer_agent" "$agent_dir" "$stage_dir" "$ts" "${COMPOSE[@]}" || return 1

    host_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    [ -z "$host_ip" ] && host_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    echo "✅ Portainer Agent 已用 compose 启动"
    echo "  容器名称：portainer_agent"
    echo "  compose 文件：$compose_file"
    echo "  Agent 地址：${host_ip:-<宿主机IP>}:9001"
    if [ "$PORTAINER_AGENT_SECRET_SOURCE" = "generated" ]; then
        echo "  AGENT_SECRET：$PORTAINER_AGENT_SECRET"
        echo "  ⚠️ 请将此值同步到 Portainer Server 及同一 Server 管理的全部 Agent。"
    elif [ "$PORTAINER_AGENT_SECRET_SOURCE" = "existing" ]; then
        echo "  AGENT_SECRET：已使用现有值。"
    else
        echo "  AGENT_SECRET：未设置。"
    fi
}

# ========== Dockcheck 自动更新管理 ==========

OPENWRT_DOCKCHECK_CRON_TAG="# yehbp-docker-auto-update"

configure_openwrt_dockcheck_cron() {
    local base_dir="$1" enable="$2" update_time="$3"
    local cron_file="/etc/crontabs/root" tmp minute hour changed=0

    [ -x /etc/init.d/cron ] || {
        echo "❌ 未找到 OpenWrt cron 服务。"
        return 1
    }
    case "$update_time" in
        [0-1][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
        *) echo "❌ 时间格式错误，应为 HH:MM。"; return 1 ;;
    esac

    tmp="$(mktemp /tmp/${APP_NAME}.dockcheck-cron.XXXXXX)" || return 1
    trap 'rm -f "$tmp"' RETURN
    if [ -f "$cron_file" ]; then
        local grep_rc=0
        grep -F -v "$OPENWRT_DOCKCHECK_CRON_TAG" "$cron_file" > "$tmp" || grep_rc=$?
        if [ "$grep_rc" -gt 1 ]; then
            echo "❌ 读取或过滤 crontab 失败（grep 退出码：${grep_rc}）。"
            return 1
        fi
    fi

    if [[ "$enable" =~ ^[Yy]$ ]]; then
        hour="${update_time%:*}"
        minute="${update_time#*:}"
        printf '%s %s * * * %s %s\n' "$minute" "$hour" "$base_dir/docker-auto-update.sh" "$OPENWRT_DOCKCHECK_CRON_TAG" >> "$tmp" || return 1
    fi

    if [ ! -f "$cron_file" ] || ! cmp -s "$tmp" "$cron_file"; then
        if command -v install >/dev/null 2>&1; then
            install -m 0600 "$tmp" "$cron_file" || return 1
        else
            cp "$tmp" "$cron_file" && chmod 0600 "$cron_file" || return 1
        fi
        changed=1
    fi
    if [ "$changed" -eq 1 ]; then
        /etc/init.d/cron restart || return 1
    fi

    if [[ "$enable" =~ ^[Yy]$ ]]; then
        echo "✅ 已启用 OpenWrt 每日自动更新：${update_time}"
    else
        echo "ℹ️ 已停用 OpenWrt Dockcheck 定时任务。"
    fi
}

cleanup_dockcheck_auto_update() {
    echo "🧹 删除 Dockcheck"

    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 需要 root 权限，请使用 sudo 运行。"
        return 1
    fi

    local root_dir base_dir delete_dir_ans rc
    select_dockerapps_dir "Dockcheck" "删除"
    rc=$?
    case "$rc" in
        0) ;;
        2) echo "✅ 已退出 Dockcheck 删除。"; return 0 ;;
        *) return 1 ;;
    esac

    root_dir="$SELECTED_DOCKERAPPS_DIR"
    base_dir="${root_dir%/}/_auto_update"

    if is_openwrt; then
        configure_openwrt_dockcheck_cron "$base_dir" n "05:00" || return 1
    elif command -v systemctl >/dev/null 2>&1; then
        echo "🛑 停用 docker-auto-update.timer ..."
        systemctl disable --now docker-auto-update.timer yehbp-docker-auto-update.timer >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/docker-auto-update.service
        rm -f /etc/systemd/system/docker-auto-update.timer
        rm -f /etc/systemd/system/yehbp-docker-auto-update.service
        rm -f /etc/systemd/system/yehbp-docker-auto-update.timer
        systemctl daemon-reload || true
        systemctl reset-failed docker-auto-update.service docker-auto-update.timer \
            yehbp-docker-auto-update.service yehbp-docker-auto-update.timer >/dev/null 2>&1 || true
        echo "✅ 已移除 systemd service/timer。"
    else
        echo "ℹ️ 未检测到 systemctl，跳过 systemd service/timer 删除。"
    fi

    if [ -d "$base_dir" ]; then
        echo "发现目录：$base_dir"
        read -r -p "是否同时删除该目录？会删除配置、脚本、日志。[y/N]: " delete_dir_ans
        if [[ "$delete_dir_ans" =~ ^[Yy]$ ]]; then
            case "$base_dir" in
                */_auto_update)
                    rm -rf -- "$base_dir"
                    echo "✅ 已删除目录：$base_dir"
                    ;;
                *)
                    echo "❌ 安全检查失败，拒绝删除非 _auto_update 目录：$base_dir"
                    return 1
                    ;;
            esac
        else
            echo "ℹ️ 已保留目录：$base_dir"
        fi
    else
        echo "ℹ️ 未找到目录：$base_dir"
    fi

    echo "✅ Dockcheck 删除完成。"
}

install_dockcheck_auto_update() {
    echo "🔧 安装/设置 Dockcheck（保留 Docker 网络/MAC 配置）"

    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 需要 root 权限，请使用 sudo 运行。"
        return 1
    fi
    if ! command -v docker >/dev/null 2>&1; then
        echo "❌ 未检测到 Docker，请先安装 Docker。"
        return 1
    fi
    if ! docker compose version >/dev/null 2>&1; then
        echo "❌ 未检测到 docker compose plugin。"
        return 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        echo "❌ 未检测到 curl。"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo "❌ 未检测到 jq，请先安装依赖。"
        return 1
    fi
    if is_openwrt; then
        install_openwrt_dockcheck_dependencies || return 1
    fi
    if ! command -v flock >/dev/null 2>&1; then
        echo "❌ 未检测到 flock。"
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        install_python3_for_dockcheck || return 1
    fi

    local root_dir base_dir log_dir enable_timer update_time delay_days prune_ans auto_prune timer_calendar check_now rc
    select_dockerapps_dir "Dockcheck"
    rc=$?
    case "$rc" in
        0) ;;
        2) echo "✅ 已退出 Dockcheck 安装。"; return 0 ;;
        *) return 1 ;;
    esac

    root_dir="$SELECTED_DOCKERAPPS_DIR"
    base_dir="${root_dir%/}/_auto_update"
    log_dir="$base_dir/logs"

    mkdir -p "$root_dir" "$base_dir/bin" "$log_dir" || return 1

    echo "📁 安装目录：$base_dir"
    echo "⬇️ 下载 Dockcheck（上游 mag37/dockcheck）..."
    local dockcheck_tmp
    dockcheck_tmp="$(mktemp "$base_dir/.dockcheck.sh.XXXXXX")" || return 1
    if ! yehbp_curl --connect-timeout 10 --max-time 60 -fsSL "$DOCKCHECK_URL" -o "$dockcheck_tmp" || [ ! -s "$dockcheck_tmp" ]; then
        rm -f -- "$dockcheck_tmp"
        echo "❌ 上游 Dockcheck 下载失败。"
        return 1
    fi
    if ! bash -n "$dockcheck_tmp"; then
        rm -f -- "$dockcheck_tmp"
        echo "❌ 上游 Dockcheck 语法校验失败。"
        return 1
    fi
    if ! chmod 0755 "$dockcheck_tmp" || ! mv -f -- "$dockcheck_tmp" "$base_dir/dockcheck.sh"; then
        rm -f -- "$dockcheck_tmp"
        echo "❌ 写入 Dockcheck 失败。"
        return 1
    fi

    if ! command -v regctl >/dev/null 2>&1 && [ ! -x "$base_dir/bin/regctl" ]; then
        local arch reg_arch regctl_name regctl_url regctl_tmp checksum_tmp expected_sha actual_sha
        arch="$(uname -m)"
        case "$arch" in
            x86_64|amd64) reg_arch=amd64 ;;
            aarch64|arm64) reg_arch=arm64 ;;
            *) echo "❌ 不支持的 CPU 架构：$arch"; return 1 ;;
        esac
        regctl_name="regctl-linux-${reg_arch}"
        regctl_url="https://github.com/regclient/regclient/releases/latest/download/${regctl_name}"
        echo "⬇️ 下载 regctl ($reg_arch)..."
        regctl_tmp="$(mktemp "$base_dir/bin/.regctl.XXXXXX")" || return 1
        if ! yehbp_curl --connect-timeout 20 --max-time 180 -fL "$regctl_url" -o "$regctl_tmp" || [ ! -s "$regctl_tmp" ]; then
            rm -f -- "$regctl_tmp"
            echo "❌ regctl 下载失败或文件为空。"
            return 1
        fi
        checksum_tmp="$(mktemp "$base_dir/bin/.regctl-checksums.XXXXXX" 2>/dev/null || true)"
        if [ -n "$checksum_tmp" ]; then
            expected_sha=""
            if yehbp_curl --connect-timeout 15 --max-time 30 -fsSL \
                "https://github.com/regclient/regclient/releases/latest/download/checksums.txt" \
                -o "$checksum_tmp" 2>/dev/null; then
                expected_sha="$(awk -v target="$regctl_name" '$2 == target || $2 == ("*" target) || $2 == ("./" target) {print $1; exit}' "$checksum_tmp" 2>/dev/null || true)"
            fi
            rm -f -- "$checksum_tmp"
            if [[ "$expected_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
                actual_sha=""
                if command -v sha256sum >/dev/null 2>&1; then
                    actual_sha="$(sha256sum "$regctl_tmp" | awk '{print $1}')"
                elif command -v shasum >/dev/null 2>&1; then
                    actual_sha="$(shasum -a 256 "$regctl_tmp" | awk '{print $1}')"
                fi
                if [ -n "$actual_sha" ]; then
                    if [ "$(printf '%s' "$actual_sha" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$expected_sha" | tr '[:upper:]' '[:lower:]')" ]; then
                        rm -f -- "$regctl_tmp"
                        echo "❌ regctl SHA-256 校验失败（预期：$expected_sha，实际：$actual_sha）。"
                        return 1
                    fi
                else
                    echo "⚠️ 未检测到 sha256sum/shasum，跳过 regctl SHA-256 校验。"
                fi
            else
                echo "⚠️ 未能从上游获取 regctl checksums，跳过 SHA-256 校验。"
            fi
        fi
        if ! chmod 0755 "$regctl_tmp" || ! "$regctl_tmp" version >/dev/null 2>&1; then
            rm -f -- "$regctl_tmp"
            echo "❌ 下载的 regctl 不可执行或已损坏。"
            return 1
        fi
        if ! mv -f -- "$regctl_tmp" "$base_dir/bin/regctl"; then
            rm -f -- "$regctl_tmp"
            echo "❌ 安装 regctl 失败。"
            return 1
        fi
    fi

    echo "⬇️ 下载 Dockcheck 配套组件..."
    download_yehbp_asset "assets/docker-auto-update/docker-auto-update.sh" "$base_dir/docker-auto-update.sh" || return 1
    download_yehbp_asset "assets/docker-auto-update/check-compose-macs.py" "$base_dir/check-compose-macs.py" || return 1
    download_yehbp_asset "assets/docker-auto-update/auto-update.conf.tpl" "$base_dir/auto-update.conf.tpl" || return 1
    download_yehbp_asset "assets/docker-auto-update/docker-auto-update.service.tpl" "$base_dir/docker-auto-update.service.tpl" || return 1
    download_yehbp_asset "assets/docker-auto-update/docker-auto-update.timer.tpl" "$base_dir/docker-auto-update.timer.tpl" || return 1

    read -r -p "新镜像发布后延迟 N 天再更新 [0]: " delay_days
    delay_days="${delay_days:-0}"
    if ! [[ "$delay_days" =~ ^[0-9]+$ ]]; then
        echo "❌ 延迟天数必须是数字。"
        return 1
    fi

    read -r -p "更新成功后，是否自动删除旧的无用镜像？[y/N]: " prune_ans
    if [[ "$prune_ans" =~ ^[Yy]$ ]]; then
        auto_prune=true
    else
        auto_prune=false
    fi

    if is_openwrt; then
        read -r -p "是否启用每日自动更新 cron？[y/N]: " enable_timer
        if [[ "$enable_timer" =~ ^[Yy]$ ]]; then
            read -r -p "每天检查时间 HH:MM [05:00]: " update_time
            update_time="${update_time:-05:00}"
            if ! [[ "$update_time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                echo "❌ 时间格式错误，应为 HH:MM。"
                return 1
            fi
        else
            update_time="05:00"
        fi
        timer_calendar="*-*-* ${update_time}:00"
    else
        read -r -p "是否启用每日自动更新 timer？[y/N]: " enable_timer
        if [[ "$enable_timer" =~ ^[Yy]$ ]]; then
            read -r -p "每天检查时间 HH:MM [05:00]: " update_time
            update_time="${update_time:-05:00}"
            if ! [[ "$update_time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
                echo "❌ 时间格式错误，应为 HH:MM。"
                return 1
            fi
            timer_calendar="*-*-* ${update_time}:00"
        else
            timer_calendar="*-*-* 05:00:00"
        fi
    fi

    render_template_file "$base_dir/auto-update.conf.tpl" "$base_dir/auto-update.conf" \
        "$root_dir" "$base_dir" "$log_dir" "$auto_prune" "$delay_days" "$timer_calendar" || return 1
    render_template_file "$base_dir/docker-auto-update.service.tpl" "$base_dir/docker-auto-update.service" \
        "$root_dir" "$base_dir" "$log_dir" "$auto_prune" "$delay_days" "$timer_calendar" || return 1
    render_template_file "$base_dir/docker-auto-update.timer.tpl" "$base_dir/docker-auto-update.timer" \
        "$root_dir" "$base_dir" "$log_dir" "$auto_prune" "$delay_days" "$timer_calendar" || return 1

    chmod 0755 "$base_dir/check-compose-macs.py" "$base_dir/docker-auto-update.sh"
    python3 -m py_compile "$base_dir/check-compose-macs.py" || return 1
    bash -n "$base_dir/docker-auto-update.sh" || return 1

    if is_openwrt; then
        configure_openwrt_dockcheck_cron "$base_dir" "$enable_timer" "$update_time" || return 1
    elif command -v systemctl >/dev/null 2>&1; then
        cp "$base_dir/docker-auto-update.service" /etc/systemd/system/docker-auto-update.service
        cp "$base_dir/docker-auto-update.timer" /etc/systemd/system/docker-auto-update.timer
        if command -v systemd-analyze >/dev/null 2>&1; then
            systemd-analyze verify /etc/systemd/system/docker-auto-update.service /etc/systemd/system/docker-auto-update.timer >/dev/null 2>&1 || {
                echo "❌ systemd unit 校验失败："
                systemd-analyze verify /etc/systemd/system/docker-auto-update.service /etc/systemd/system/docker-auto-update.timer
                return 1
            }
        else
            echo "⚠️ 未检测到 systemd-analyze，跳过 systemd unit 校验。"
        fi
        systemctl daemon-reload
        if [[ "$enable_timer" =~ ^[Yy]$ ]]; then
            systemctl enable --now docker-auto-update.timer
            echo "✅ 已启用每日自动更新：$timer_calendar"
        else
            systemctl disable --now docker-auto-update.timer >/dev/null 2>&1 || true
            echo "ℹ️ 已安装 systemd unit，但未启用 timer。"
        fi
    else
        echo "⚠️ 未检测到 systemctl，仅写入脚本；请自行定时调用：$base_dir/docker-auto-update.sh"
    fi

    echo "✅ Dockcheck 安装完成。"
    echo "   手动检查：$base_dir/docker-auto-update.sh --check-only"
    echo "   手动更新：$base_dir/docker-auto-update.sh"
    echo "   日志目录：$log_dir"
}


find_dockcheck_auto_update_base() {
    local service_path script choice candidate
    local -a candidates=()

    if is_openwrt; then
        while IFS= read -r candidate; do
            [ -x "$candidate/_auto_update/docker-auto-update.sh" ] && candidates+=("$candidate/_auto_update")
        done < <(discover_dockerapps_dirs)

        case ${#candidates[@]} in
            0) return 1 ;;
            1) printf '%s\n' "${candidates[0]}"; return 0 ;;
        esac

        [ -t 0 ] || return 1
        echo "发现多个 Dockcheck 安装目录：" >&2
        for choice in "${!candidates[@]}"; do
            echo "  $((choice + 1))）${candidates[$choice]}" >&2
        done
        echo "  0）返回" >&2
        read -r -p "请选择 Dockcheck 安装目录: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#candidates[@]}" ]; then
            printf '%s\n' "${candidates[$((choice - 1))]}"
            return 0
        fi
        if [ -z "$choice" ] || [ "$choice" = "0" ]; then
            return 2
        fi
        return 1
    fi

    service_path="/etc/systemd/system/docker-auto-update.service"
    if [ ! -f "$service_path" ]; then
        return 1
    fi

    script="$(grep -E '^ExecStart=' "$service_path" | head -n1 | cut -d= -f2-)"
    script="${script%% *}"
    script="${script%\"}"
    script="${script#\"}"

    if [ -z "$script" ] || [ ! -x "$script" ]; then
        return 1
    fi

    dirname "$script"
    return 0
}

sync_dockcheck_auto_update_components() {
    local base_dir tmp_dir dockcheck_source dockcheck_update local_version remote_version rc dockcheck_stage

    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 需要 root 权限，请使用 sudo 运行。"
        return 1
    fi
    base_dir="$(find_dockcheck_auto_update_base)"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        echo "❌ 未找到 Dockcheck 组件。"
        echo "👉 请先执行 65 → 2 安装/设置 Dockcheck。"
        return 1
    fi

    local_version="$(read_dockcheck_version "$base_dir/dockcheck.sh")"
    if [ -z "$local_version" ]; then
        echo "❌ 无法识别本地 Dockcheck 版本：$base_dir/dockcheck.sh"
        echo "ℹ️ 为避免未知版本被覆盖，未执行更新。"
        return 1
    fi

    echo "🔍 检查 Dockcheck 版本"
    echo "安装目录：$base_dir"
    echo "本地版本：$local_version"
    remote_version="$(fetch_remote_dockcheck_version)"
    tmp_dir="$(mktemp -d /tmp/${APP_NAME}.dockcheck-sync.XXXXXX)" || return 1
    trap 'rm -rf "$tmp_dir"' RETURN
    dockcheck_source=""
    dockcheck_update=false

    if [ -z "$remote_version" ]; then
        echo "⚠️ 无法识别上游 Dockcheck 版本；保留当前 Dockcheck，仅同步 Dockcheck 配套组件。"
    else
        echo "上游版本：$remote_version"
        if dockcheck_version_gt "$remote_version" "$local_version"; then
            echo "⬇️ 检测到新 Dockcheck：$local_version -> $remote_version"
            dockcheck_source="上游 mag37/dockcheck"
            yehbp_curl --connect-timeout 10 --max-time 60 -fsSL "$DOCKCHECK_URL" -o "$tmp_dir/dockcheck.sh" || {
                echo "❌ 上游 Dockcheck 下载失败。"
                return 1
            }
            bash -n "$tmp_dir/dockcheck.sh" || return 1
            dockcheck_update=true
        else
            echo "ℹ️ Dockcheck 未发现更高版本，保留当前版本：$local_version"
        fi
    fi

    echo "🔄 更新 Dockcheck 配套组件"
    echo "  ⬇ docker-auto-update.sh"
    download_yehbp_asset "assets/docker-auto-update/docker-auto-update.sh" "$tmp_dir/docker-auto-update.sh" || return 1
    echo "  ⬇ check-compose-macs.py"
    download_yehbp_asset "assets/docker-auto-update/check-compose-macs.py" "$tmp_dir/check-compose-macs.py" || return 1
    echo "  ⬇ auto-update.conf.tpl"
    download_yehbp_asset "assets/docker-auto-update/auto-update.conf.tpl" "$tmp_dir/auto-update.conf.tpl" || return 1
    echo "  ⬇ docker-auto-update.service.tpl"
    download_yehbp_asset "assets/docker-auto-update/docker-auto-update.service.tpl" "$tmp_dir/docker-auto-update.service.tpl" || return 1
    echo "  ⬇ docker-auto-update.timer.tpl"
    download_yehbp_asset "assets/docker-auto-update/docker-auto-update.timer.tpl" "$tmp_dir/docker-auto-update.timer.tpl" || return 1

    bash -n "$tmp_dir/docker-auto-update.sh" || return 1
    python3 -m py_compile "$tmp_dir/check-compose-macs.py" || return 1

    if [ "$dockcheck_update" = true ]; then
        dockcheck_stage="$(mktemp "$base_dir/.dockcheck.sh.XXXXXX")" || return 1
        if ! cp -f -- "$tmp_dir/dockcheck.sh" "$dockcheck_stage" \
            || ! chmod 0755 "$dockcheck_stage" \
            || ! mv -f -- "$dockcheck_stage" "$base_dir/dockcheck.sh"; then
            rm -f -- "$dockcheck_stage"
            return 1
        fi
    fi
    cp -f "$tmp_dir/docker-auto-update.sh" "$base_dir/docker-auto-update.sh" && chmod 0755 "$base_dir/docker-auto-update.sh" || return 1
    cp -f "$tmp_dir/check-compose-macs.py" "$base_dir/check-compose-macs.py" && chmod 0755 "$base_dir/check-compose-macs.py" || return 1
    cp -f "$tmp_dir/auto-update.conf.tpl" "$base_dir/auto-update.conf.tpl" && chmod 0644 "$base_dir/auto-update.conf.tpl" || return 1
    cp -f "$tmp_dir/docker-auto-update.service.tpl" "$base_dir/docker-auto-update.service.tpl" && chmod 0644 "$base_dir/docker-auto-update.service.tpl" || return 1
    cp -f "$tmp_dir/docker-auto-update.timer.tpl" "$base_dir/docker-auto-update.timer.tpl" && chmod 0644 "$base_dir/docker-auto-update.timer.tpl" || return 1

    if [ "$dockcheck_update" = true ]; then
        echo "✅ Dockcheck 已更新（来源：$dockcheck_source）。"
    else
        echo "ℹ️ Dockcheck 保持版本：$local_version。"
    fi
    echo "✅ Dockcheck 配套组件已更新："
    echo "  - docker-auto-update.sh"
    echo "  - check-compose-macs.py"
    echo "  - auto-update.conf.tpl"
    echo "  - docker-auto-update.service.tpl"
    echo "  - docker-auto-update.timer.tpl"
}

show_dockcheck_auto_update_status() {
    local base_dir local_version timer_enabled timer_active cron_line rc

    base_dir="$(find_dockcheck_auto_update_base)"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        echo "ℹ️ Dockcheck 尚未安装。"
        return 0
    fi

    local_version="$(read_dockcheck_version "$base_dir/dockcheck.sh")"
    echo "📋 Dockcheck 状态"
    echo "安装目录：$base_dir"
    if [ -n "$local_version" ]; then
        echo "Dockcheck 版本：$local_version"
    else
        echo "Dockcheck 版本：无法识别"
    fi

    if is_openwrt; then
        cron_line="$(grep -F "$OPENWRT_DOCKCHECK_CRON_TAG" /etc/crontabs/root 2>/dev/null || true)"
        if [ -n "$cron_line" ]; then
            echo "自动更新 cron：$cron_line"
        else
            echo "自动更新 cron：未启用"
        fi
    elif command -v systemctl >/dev/null 2>&1; then
        timer_enabled="$(systemctl is-enabled docker-auto-update.timer 2>/dev/null || true)"
        timer_active="$(systemctl is-active docker-auto-update.timer 2>/dev/null || true)"
        echo "自动更新 timer：${timer_enabled:-未安装} / ${timer_active:-未运行}"
    fi
}

manage_dockcheck_auto_update() {
    local choice rc=0

    while true; do
        echo "🛠️ 安装/设置/删除/升级 Dockcheck"
        echo "1）查看 Dockcheck 状态/版本"
        echo "2）安装/设置 Dockcheck"
        echo "3）删除 Dockcheck"
        echo "4）升级Dockcheck版本"
        echo "0）返回"
        if ! read -r -p "[65 Dockcheck] 请输入要操作的序号（0 返回主菜单）: " choice; then
            echo
            echo "↩️ 已返回主菜单。"
            return "$rc"
        fi
        case "$choice" in
            0|"")
                echo "↩️ 已返回主菜单。"
                return 0
                ;;
            1) show_dockcheck_auto_update_status ;;
            2) install_dockcheck_auto_update ;;
            3) cleanup_dockcheck_auto_update ;;
            4) sync_dockcheck_auto_update_components ;;
            *)
                echo "❌ 无效选项，请重新输入。"
                continue
                ;;
        esac
        rc=$?
        echo "----------------------------"
    done
}

run_dockcheck_manual_action() {
    local base_dir="$1" rc
    shift

    echo "▶️ 正在执行 Dockcheck，请等待完成..."
    "$base_dir/docker-auto-update.sh" "$@"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "✅ Dockcheck 任务完成。"
    else
        echo "❌ Dockcheck 任务失败（退出码：${rc}）。"
    fi
    return "$rc"
}

run_dockcheck_auto_update_once() {
    echo "🚀 检查/更新docker镜像"

    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 需要 root 权限，请使用 sudo 运行。"
        return 1
    fi

    local base_dir mode confirm label non_compose_names name names_csv rc
    base_dir="$(find_dockcheck_auto_update_base)"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        echo "❌ 未找到 Dockcheck 组件。"
        echo "👉 请先执行 65 → 2 安装/设置 Dockcheck。"
        return 1
    fi

    while true; do
        echo "安装目录：$base_dir"
        echo "1）检查并更新docker compose 容器"
        echo "2）只检查全部容器，不更新"
        echo "3）检查/拉取非 compose 容器镜像（不重建容器）"
        echo "0）返回"
        if ! read -r -p "[66 Dockcheck 手动检查] 请输入要操作的序号（0 返回主菜单）: " mode; then
            echo
            echo "↩️ 已返回主菜单。"
            return "$rc"
        fi
        case "$mode" in
            1)
                echo "⚠️ 更新会拉取新镜像并重建相关 compose 容器；对应服务网络可能短暂中断。"
                read -r -p "确认立即更新有新镜像的 compose 容器？[y/N]: " confirm
                if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                    echo "ℹ️ 已取消更新。"
                    continue
                fi
                run_dockcheck_manual_action "$base_dir" --ignore-delay --fix-mac-interactive
                ;;
            2)
                run_dockcheck_manual_action "$base_dir" --check-only --docker-run --fix-mac-interactive
                ;;
            3)
                non_compose_names=""
                while IFS= read -r name; do
                    [ -n "$name" ] || continue
                    label="$(docker inspect "$name" --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true)"
                    if [ -z "$label" ] || [ "$label" = "<no value>" ]; then
                        non_compose_names="${non_compose_names}${name}"$'\n'
                    fi
                done < <(docker ps --format '{{.Names}}')

                if [ -z "$non_compose_names" ]; then
                    echo "ℹ️ 当前没有运行中的非 compose 容器。"
                    continue
                fi

                echo "将检查这些非 compose 容器："
                printf '%s' "$non_compose_names" | sed 's/^/  - /'
                echo "⚠️ Dockcheck 对非 compose 容器只会拉取新镜像，不会重建容器。"
                read -r -p "确认继续？[y/N]: " confirm
                if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                    echo "ℹ️ 已取消。"
                    continue
                fi

                names_csv="$(printf '%s' "$non_compose_names" | paste -sd, -)"
                run_dockcheck_manual_action "$base_dir" --ignore-delay --docker-run --fix-mac-interactive "$names_csv"
                ;;
            0|"")
                echo "↩️ 已返回主菜单。"
                return 0
                ;;
            *)
                echo "❌ 无效选项，请重新输入。"
                continue
                ;;
        esac
        rc=$?
        echo "----------------------------"
    done
}

# ========== Docker 安装/升级、容器清理、项目恢复、目录迁移与日志优化 ==========

function docker_info() { echo "🐳 显示 Docker 信息"; docker info; }

# 输出容器所连接网络的 driver；macvlan 额外显示对应 IPv4 地址。
# Docker Go template 中必须使用单反斜杠转义，才能实际输出 TAB/LF 分隔符。
describe_container_network() {
    local id="$1" network_mode net_name net_ip network_driver
    local -a network_descriptions=()

    network_mode="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$id" 2>/dev/null)" || return 1
    case "$network_mode" in
        host|none)
            printf '%s' "$network_mode"
            return 0
            ;;
    esac

    while IFS=$'\t' read -r net_name net_ip; do
        [ -n "$net_name" ] || continue
        network_driver="$(docker network inspect -f '{{.Driver}}' "$net_name" 2>/dev/null || true)"
        case "$network_driver" in
            macvlan)
                network_descriptions+=("macvlan${net_ip:+ ｜ IP：${net_ip}}")
                ;;
            bridge)
                network_descriptions+=("bridge")
                ;;
            *)
                network_descriptions+=("${network_driver:-未知}")
                ;;
        esac
    done < <(docker inspect -f '{{range $name, $network := .NetworkSettings.Networks}}{{printf "%s\t%s\n" $name $network.IPAddress}}{{end}}' "$id" 2>/dev/null)

    if [ ${#network_descriptions[@]} -gt 0 ]; then
        printf '%s\n' "${network_descriptions[@]}"
    else
        printf '%s' "${network_mode:-未知}"
    fi
}

# 拒绝删除系统关键目录、用户主目录、挂载根目录或 dockerapps 顶层目录。
is_safe_compose_dir_to_delete() {
    local dir="$1" real_dir home_real=""
    [ -n "$dir" ] && [[ "$dir" == /* ]] && [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
    real_dir="$(CDPATH= cd -P -- "$dir" 2>/dev/null && pwd -P)" || return 1
    [ -n "$real_dir" ] && [ "$real_dir" != "/" ] || return 1

    if [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
        home_real="$(CDPATH= cd -P -- "$HOME" 2>/dev/null && pwd -P || printf '%s' "${HOME%/}")"
        [ "$real_dir" != "$home_real" ] || return 1
    fi

    case "$real_dir" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/overlay|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/data|/docker|/dockerapps)
            return 1
            ;;
        */dockerapps)
            return 1
            ;;
    esac

    if [[ "$real_dir" =~ ^/(home|mnt|media)/[^/]+$ ]] || [[ "$real_dir" =~ ^/volume[0-9]+$ ]]; then
        return 1
    fi
    return 0
}

# 删除一个容器，并按用户明确选择决定是否同时删除无引用镜像及 Compose
# working_dir。本函数绝不根据挂载点、卷或环境变量推断其他目录。
delete_docker_container_and_image() {
    local -a container_ids=() container_names=() container_images=() container_statuses=()
    local id name image status choice delete_mode confirm image_id compose_dir real_compose_dir
    local other_containers="" shared_dir_containers="" other_id other_img other_name other_dir other_real
    local network_summary network_line
    local selected_index delete_dir=0

    echo "🗑️ 删除 Docker 容器及可选资源"
    if ! command -v docker >/dev/null 2>&1; then
        echo "❌ 未找到 docker 命令。"
        return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        echo "❌ Docker 服务不可用或当前用户无权访问。"
        return 1
    fi

    echo "=== Docker 容器（含已停止容器） ==="
    while IFS=$'\t' read -r id name image status; do
        [ -n "$id" ] || continue
        container_ids+=("$id")
        container_names+=("$name")
        container_images+=("$image")
        container_statuses+=("$status")
        network_summary="$(describe_container_network "$id" 2>/dev/null || printf '未知')"
        printf '%d）%s ｜ 镜像：%s ｜ ID：%.12s\n' \
            "${#container_ids[@]}" "$name" "$image" "$id"
        while IFS= read -r network_line; do
            printf '   └─模式：%s\n' "$network_line"
        done <<< "$network_summary"
    done < <(docker ps -a --no-trunc --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}' | sort -f -t $'\t' -k2,2)
    if [ ${#container_ids[@]} -eq 0 ]; then
        echo "ℹ️ 未发现 Docker 容器。"
        return 0
    fi

    echo "0）返回"
    read -r -p "请选择要删除的容器序号: " choice
    if [ -z "$choice" ] || [ "$choice" = "0" ]; then
        echo "已返回。"
        return 0
    fi
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#container_ids[@]}" ]; then
        echo "❌ 无效序号。"
        return 1
    fi

    selected_index=$((choice - 1))
    id="${container_ids[$selected_index]}"
    name="${container_names[$selected_index]}"
    image="$(docker inspect -f '{{.Config.Image}}' "$id" 2>/dev/null)" || {
        echo "❌ 无法读取容器 $name 的镜像信息；容器可能已被其他操作删除。"
        return 1
    }

    echo "请选择删除范围："
    echo "  1）仅删除容器（迁移推荐）"
    echo "  2）删除容器 + 无其他引用时删除镜像"
    echo "  3）删除容器 + 无其他引用时删除镜像 + 删除 Compose 目录（永久删除）"
    echo "  0）取消"
    read -r -p "请选择「$name」删除范围（0-3）: " delete_mode
    case "$delete_mode" in
        1|2|3) ;;
        ""|0) echo "已取消删除。"; return 0 ;;
        *) echo "❌ 无效删除范围。"; return 1 ;;
    esac

    if [ "$delete_mode" -ge 2 ]; then
        image_id="$(docker inspect -f '{{.Image}}' "$id" 2>/dev/null)" || {
            echo "❌ 无法读取容器 $name 实际绑定的镜像 ID；为避免只删除部分资源，已取消。"
            return 1
        }
        if [ -z "$image_id" ] || [ "$image_id" = "<no value>" ]; then
            echo "❌ 未找到容器 $name 实际绑定的镜像 ID；为避免只删除部分资源，已取消。"
            return 1
        fi
        other_containers=""
        while IFS= read -r other_id; do
            [ -n "$other_id" ] && [ "$other_id" != "$id" ] || continue
            other_img="$(docker inspect -f '{{.Image}}' "$other_id" 2>/dev/null || true)"
            if [ "$other_img" = "$image_id" ]; then
                other_name="$(docker inspect -f '{{.Name}}' "$other_id" 2>/dev/null | sed 's|^/||' || printf '%s' "$other_id")"
                other_containers="${other_containers:+${other_containers}$'\n'}${other_name}"
            fi
        done < <(docker ps -aq --no-trunc)
    fi
    if [ "$delete_mode" -eq 3 ]; then
        compose_dir="$(docker inspect -f '{{with index .Config.Labels "com.docker.compose.project.working_dir"}}{{.}}{{end}}' "$id" 2>/dev/null || true)"
        if [ -n "$compose_dir" ]; then
            if ! is_safe_compose_dir_to_delete "$compose_dir"; then
                echo "⚠️ Compose working_dir 不存在或属于受保护目录，目录不会删除：$compose_dir"
            else
                real_compose_dir="$(CDPATH= cd -P -- "$compose_dir" 2>/dev/null && pwd -P)"
                shared_dir_containers=""
                while IFS= read -r other_id; do
                    [ -n "$other_id" ] && [ "$other_id" != "$id" ] || continue
                    other_dir="$(docker inspect -f '{{with index .Config.Labels "com.docker.compose.project.working_dir"}}{{.}}{{end}}' "$other_id" 2>/dev/null || true)"
                    [ -n "$other_dir" ] || continue
                    other_real="$(CDPATH= cd -P -- "$other_dir" 2>/dev/null && pwd -P || printf '%s' "${other_dir%/}")"
                    if [ "$other_real" = "$real_compose_dir" ]; then
                        other_name="$(docker inspect -f '{{.Name}}' "$other_id" 2>/dev/null | sed 's|^/||' || printf '%s' "$other_id")"
                        shared_dir_containers="${shared_dir_containers:+${shared_dir_containers}$'\n'}${other_name}"
                    fi
                done < <(docker ps -aq --no-trunc)
                if [ -n "$shared_dir_containers" ]; then
                    echo "⚠️ 以下其他容器也共享同一 Compose 目录（$compose_dir）：${shared_dir_containers//$'\n'/、}"
                    echo "ℹ️ 为避免误删其他容器数据，目录不会删除。"
                else
                    delete_dir=1
                fi
            fi
        else
            echo "ℹ️ 该容器没有 Compose working_dir 标签，目录不会删除。"
        fi
    fi

    echo "⚠️ 将强制删除容器：$name"
    case "$delete_mode" in
        1) echo "ℹ️ 仅删除容器；镜像和 Compose 目录将保留。" ;;
        2|3)
            if [ -n "$other_containers" ]; then
                echo "⚠️ 以下其他容器也引用该镜像：${other_containers//$'\n'/、}"
                echo "ℹ️ 将保留镜像：$image"
            else
                echo "⚠️ 将删除镜像：$image（$image_id）"
            fi
            [ "$delete_dir" -eq 1 ] && echo "⚠️ 将删除 Compose 目录：$compose_dir"
            ;;
    esac
    read -r -p "确认按上述范围删除？[y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消删除。"
        return 0
    fi

    docker rm -f "$id" || return 1
    echo "✅ 已删除容器：$name"
    if [ "$delete_mode" -ge 2 ]; then
        if [ -n "$other_containers" ]; then
            echo "ℹ️ 镜像仍被其他容器引用，已保留：$image"
        else
            docker image rm -f "$image_id" || {
                echo "❌ 容器已删除，但镜像删除失败：$image_id"
                return 1
            }
            echo "✅ 已删除镜像：$image"
        fi
    fi
    if [ "$delete_dir" -eq 1 ]; then
        rm -rf -- "$compose_dir" || {
            echo "❌ 删除 Compose 目录失败：$compose_dir"
            return 1
        }
        echo "✅ 已删除 Compose 所在目录：$compose_dir"
    fi
}

docker_is_standard_installation() {
    local package fragment

    command -v dpkg-query >/dev/null 2>&1 || return 1
    for package in docker-ce docker-ce-cli containerd.io; do
        [ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null)" = "installed" ] || return 1
    done
    command -v systemctl >/dev/null 2>&1 || return 1
    fragment="$(systemctl show -p FragmentPath --value docker.service 2>/dev/null)"
    case "$fragment" in
        /lib/systemd/system/docker.service|/usr/lib/systemd/system/docker.service) return 0 ;;
        *) return 1 ;;
    esac
}

docker_show_available_upgrades() {
    local package installed candidate found=1

    for package in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
        installed="$(dpkg-query -W -f='${Version}' "$package" 2>/dev/null || true)"
        candidate="$(apt-cache policy "$package" 2>/dev/null | sed -n 's/^  Candidate: //p' | head -n1)"
        if [ -n "$installed" ] && [ -n "$candidate" ] && [ "$candidate" != "(none)" ] && [ "$candidate" != "$installed" ]; then
            printf '  - %s：%s → %s\n' "$package" "$installed" "$candidate"
            found=0
        fi
    done
    return "$found"
}

install_docker() {
    local action confirm upgrade_inventory="" upgrade_socket="" upgrade_inode="" recovery_rc=0

    echo "🔧 安装/升级 Docker"
    if is_openwrt; then
        echo "⚠️ 当前系统不支持通过 YehBP 安装标准 Docker，请跟随系统去安装或升级。"
        return 0
    fi
    if command -v docker >/dev/null 2>&1; then
        echo "ℹ️ 已检测到 Docker：$(docker --version 2>/dev/null || echo '无法读取版本')"
        if ! docker_is_standard_installation; then
            echo "⚠️ 当前 Docker 不是标准 Docker 安装，请跟随系统去升级。"
            return 0
        fi
        action="升级"
        echo "ℹ️ 正在检查 Docker 可升级组件…"
        sudo apt-get update || return 1
        if ! docker_show_available_upgrades; then
            echo "✅ Docker 相关组件已是最新版本，无需升级。"
            return 0
        fi
        read -r -p "是否确认升级 Docker？升级可能重启 Docker 服务和容器。[y/N]: " confirm
    else
        echo "ℹ️ 未检测到 Docker。"
        action="安装"
        read -r -p "是否确认安装 Docker？[y/N]: " confirm
    fi
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消 Docker ${action}。"
        return 0
    fi
    if [ "$action" = "升级" ]; then
        upgrade_socket="$(docker_assert_local_daemon)" || {
            echo "❌ 无法确认 Docker 指向本机 unix socket，已取消升级。"
            return 1
        }
        upgrade_inventory="$(mktemp)" || return 1
        if ! docker_capture_inventory "$upgrade_inventory"; then
            echo "❌ 无法记录现有容器清单，已取消升级。"
            rm -f -- "$upgrade_inventory"
            return 1
        fi
        upgrade_inode="$(docker_dev_inode "$upgrade_socket" 2>/dev/null || true)"
    fi
    . /etc/os-release

    sudo apt-get update
    sudo apt-get install -y ca-certificates curl gnupg lsb-release

    sudo install -m 0755 -d /etc/apt/keyrings

    local gpg_url="" repo_line="" tmp_gpg=""
    if [[ "$ID" == "debian" ]]; then
        gpg_url="https://download.docker.com/linux/debian/gpg"
        repo_line="deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable"
    elif [[ "$ID" == "ubuntu" ]]; then
        gpg_url="https://download.docker.com/linux/ubuntu/gpg"
        repo_line="deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${UBUNTU_CODENAME:-$VERSION_CODENAME} stable"
    else
        echo "当前系统 $ID 不在支持范围内，请手动安装 Docker。"
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        return 1
    fi

    tmp_gpg="$(mktemp)" || {
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        return 1
    }
    if ! yehbp_curl -fsSL "$gpg_url" -o "$tmp_gpg" || ! sudo tee /etc/apt/keyrings/docker.asc < "$tmp_gpg" > /dev/null; then
        rm -f -- "$tmp_gpg"
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        echo "❌ 下载或写入 Docker GPG 密钥失败。"
        return 1
    fi
    rm -f -- "$tmp_gpg"
    if ! sudo chmod a+r /etc/apt/keyrings/docker.asc || ! printf '%s\n' "$repo_line" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null; then
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        echo "❌ 写入 Docker APT 源配置失败。"
        return 1
    fi

    if ! sudo apt-get update || ! sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
        echo "❌ Docker 软件包${action}失败，未报告成功。"
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        return 1
    fi

    if ! sudo systemctl enable docker || ! sudo systemctl start docker; then
        echo "❌ Docker 服务启用或启动失败，请检查服务状态。"
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        return 1
    fi

    if ! docker_show_storage_note; then
        echo "❌ 无法验证 Docker ${action}后的存储状态。"
        [ -z "$upgrade_inventory" ] || rm -f -- "$upgrade_inventory"
        return 1
    fi
    if [ "$action" = "升级" ]; then
        docker_offer_socket_restarts "$upgrade_socket" "$upgrade_inode" || recovery_rc=$?
        if [ "$recovery_rc" -ne 0 ] && [ "$recovery_rc" -ne 2 ]; then
            echo "❌ Docker 软件包已升级，但旧 socket 容器恢复失败。"
            rm -f -- "$upgrade_inventory"
            return 1
        fi
        if ! docker_verify_inventory "$upgrade_inventory"; then
            echo "⚠️ 升级后容器清单或运行状态与升级前不一致；未自动启动或停止无关容器。"
            rm -f -- "$upgrade_inventory"
            return 1
        fi
        rm -f -- "$upgrade_inventory"
    fi
    echo "✅ Docker ${action}完成，版本信息："
    docker --version
}

restore_docker_compose_project() {
    local rc root_dir dir compose_file file choice confirm running_names container_id container_name container_image working_dir
    local project_name config_files cf all_exist
    local i index
    local -a project_dirs=() compose_files=() compose_names=() COMPOSE=() pargs=() fargs=() cf_list=()
    local -a running_dirs=() running_files=() running_names_list=() running_images=() running_projects=() running_config_files=()

    echo "🔄 恢复/启动 Docker Compose 容器"
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        echo "❌ 需要 root 权限，请使用 sudo 运行。"
        return 1
    fi
    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE=(docker-compose)
    else
        echo "❌ 未找到 docker compose / docker-compose。"
        return 1
    fi

    # 优先列出运行中的 Compose 容器；工作目录和 Compose 文件均需存在才允许操作。
    while IFS=$'\t' read -r container_id container_name container_image; do
        [ -n "$container_id" ] || continue
        working_dir="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$container_id" 2>/dev/null || true)"
        [ -n "$working_dir" ] && [ "$working_dir" != "<no value>" ] && [ -d "$working_dir" ] || continue
        project_name="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$container_id" 2>/dev/null || true)"
        [ "$project_name" != "<no value>" ] || project_name=""
        config_files="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$container_id" 2>/dev/null || true)"
        [ "$config_files" != "<no value>" ] || config_files=""

        compose_file=""
        if [ -n "$config_files" ]; then
            all_exist=1
            IFS=',' read -r -a cf_list <<< "$config_files"
            for cf in "${cf_list[@]}"; do
                [ -n "$cf" ] && [ -f "$cf" ] || { all_exist=0; break; }
            done
            if [ "$all_exist" -ne 1 ]; then
                config_files=""
            fi
        fi
        if [ -z "$config_files" ]; then
            compose_file="$(find_standard_compose_file "$working_dir" || true)"
            [ -n "$compose_file" ] || continue
        fi
        running_dirs+=("$working_dir")
        running_files+=("$compose_file")
        running_names_list+=("$container_name")
        running_images+=("$container_image")
        running_projects+=("$project_name")
        running_config_files+=("$config_files")
    done < <(docker ps --format '{{.ID}}\t{{.Names}}\t{{.Image}}' | sort -f -t $'\t' -k2,2)

    if [ ${#running_dirs[@]} -gt 0 ]; then
        echo "=== 正在运行的 Docker Compose 容器 ==="
        for i in "${!running_dirs[@]}"; do
            printf '%d）%s ｜ 镜像：%s\n' "$((i + 1))" "${running_names_list[$i]}" "${running_images[$i]}"
        done
    else
        echo "ℹ️ 未发现可定位 Compose 工作目录的运行中容器。"
    fi
    echo "m）不在列表里：选择 dockerapps 目录"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " choice
    [ -n "$choice" ] && [ "$choice" != "0" ] || return 0

    project_name=""
    config_files=""
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#running_dirs[@]}" ]; then
        index=$((choice - 1))
        dir="${running_dirs[$index]}"
        compose_file="${running_files[$index]}"
        project_name="${running_projects[$index]}"
        config_files="${running_config_files[$index]}"
    elif [[ "$choice" =~ ^[Mm]$ ]]; then
        select_dockerapps_dir "Docker Compose 项目" "恢复/启动"
        rc=$?
        case "$rc" in
            0) ;;
            2) echo "ℹ️ 已退出恢复/启动。"; return 0 ;;
            *) return 1 ;;
        esac
        root_dir="${SELECTED_DOCKERAPPS_DIR%/}"
        [ -d "$root_dir" ] || { echo "❌ dockerapps 目录不存在：$root_dir"; return 1; }

        # 仅遍历 dockerapps 的下一级目录，不递归搜索，避免误操作嵌套项目。
        for dir in "$root_dir"/*; do
            [ -d "$dir" ] || continue
            compose_file="$(find_standard_compose_file "$dir" || true)"
            [ -n "$compose_file" ] || continue
            project_dirs+=("$dir")
            compose_files+=("$compose_file")
            compose_names+=("$(basename "$dir")")
        done
        if [ ${#project_dirs[@]} -eq 0 ]; then
            echo "ℹ️ 在 $root_dir 的下一级目录中未发现 Compose 文件。"
            return 0
        fi
        echo "发现以下 Docker Compose 项目："
        for i in "${!project_dirs[@]}"; do
            printf '  %d）%s ｜ 文件：%s\n' "$((i + 1))" "${compose_names[$i]}" "${compose_files[$i]}"
        done
        echo "  0）返回"
        read -r -p "请输入要操作的序号: " choice
        [ -n "$choice" ] && [ "$choice" != "0" ] || return 0
        if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#project_dirs[@]}" ]; then
            echo "❌ 无效选择。"
            return 1
        fi
        index=$((choice - 1))
        dir="${project_dirs[$index]}"
        compose_file="${compose_files[$index]}"
    else
        echo "❌ 无效选择。"
        return 1
    fi

    [ -n "$project_name" ] && pargs=(-p "$project_name")
    if [ -n "$config_files" ]; then
        IFS=',' read -r -a cf_list <<< "$config_files"
        for cf in "${cf_list[@]}"; do
            [ -n "$cf" ] && fargs+=(-f "$cf")
        done
        echo "🔎 校验 Compose 配置：$config_files"
    else
        fargs=(-f "$compose_file")
        echo "🔎 校验 Compose 配置：$dir/$compose_file"
    fi
    (cd "$dir" && "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" config >/dev/null) || {
        echo "❌ Compose 配置校验失败，未变更容器。"
        return 1
    }

    running_names="$(cd "$dir" && "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" ps -q 2>/dev/null | while IFS= read -r container_id; do
        [ -n "$container_id" ] || continue
        docker inspect -f '{{if .State.Running}}{{.Name}}{{end}}' "$container_id" 2>/dev/null | sed 's#^/##'
    done)"
    if [ -n "$running_names" ]; then
        echo "⚠️ 该 Compose 项目已有运行中的容器："
        printf '%s\n' "$running_names" | sed 's/^/  - /'
        echo "⚠️ 强制重建会停止并重新创建该项目全部服务，服务将短暂中断。"
        read -r -p "是否强制重新构建？[y/N]: " confirm
        [[ "$confirm" =~ ^[Yy]$ ]] || { echo "ℹ️ 已取消。"; return 0; }
        (cd "$dir" && yehbp_prefetch_compose_images "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}") || return 1
        (cd "$dir" && yehbp_compose_up "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" up -d --no-build --force-recreate)
    else
        echo "▶️ 未检测到该项目的运行中容器，按当前 Compose/.env 创建/启动。"
        (cd "$dir" && yehbp_prefetch_compose_images "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}") || return 1
        (cd "$dir" && yehbp_compose_up "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" up -d --no-build)
    fi || { echo "❌ Compose 恢复/启动失败。"; return 1; }

    echo "✅ Compose 项目已处理：${project_name:-$(basename "$dir")}"
    (cd "$dir" && "${COMPOSE[@]}" "${pargs[@]}" "${fargs[@]}" ps) || true
}

# 只读识别本机 Docker。存储模式只看 docker info 的 DriverStatus
# driver-type，不用版本号、进程或 --containerd 推断。
docker_assert_local_daemon() {
    local host="" ctx="" path=""

    if [ -n "${DOCKER_HOST:-}" ]; then
        host="$DOCKER_HOST"
    else
        if [ -n "${DOCKER_CONTEXT:-}" ]; then
            ctx="$DOCKER_CONTEXT"
        else
            ctx="$(docker context show 2>/dev/null)" || {
                echo "❌ 无法读取 Docker context，已取消。" >&2
                return 1
            }
        fi
        case "$ctx" in
            ""|*[!A-Za-z0-9._-]*)
                echo "❌ 无法确认 Docker context，已取消。" >&2
                return 1
                ;;
        esac
        host="$(docker context inspect "$ctx" --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" || {
            echo "❌ 无法读取 Docker context 端点，已取消。" >&2
            return 1
        }
    fi
    host="${host%$'\r'}"
    host="${host%$'\n'}"
    case "$host" in
        unix:///*) path="${host#unix://}" ;;
        unix://*)
            echo "❌ Docker unix socket 不是绝对路径，已取消。" >&2
            return 1
            ;;
        tcp:*|tcp://*)
            echo "❌ Docker 客户端使用 TCP 远程端点，已取消，避免在本机操作远程数据。" >&2
            return 1
            ;;
        ssh://*)
            echo "❌ Docker 客户端使用 SSH 远程端点，已取消，避免在本机操作远程数据。" >&2
            return 1
            ;;
        http://*|https://*)
            echo "❌ Docker 客户端使用 HTTP 远程端点，已取消，避免在本机操作远程数据。" >&2
            return 1
            ;;
        npipe:*)
            echo "❌ Docker 客户端使用命名管道，已取消。" >&2
            return 1
            ;;
        fd://*)
            echo "❌ Docker 客户端使用 fd 端点，无法证实本地 unix socket，已取消。" >&2
            return 1
            ;;
        "")
            echo "❌ Docker context 没有可证实的本地 unix socket，已取消。" >&2
            return 1
            ;;
        *)
            echo "❌ Docker 客户端端点不是可证实的本地 unix socket，已取消。" >&2
            return 1
            ;;
    esac
    case "$path" in
        *$'\n'*|"")
            echo "❌ Docker socket 路径无效，已取消。" >&2
            return 1
            ;;
    esac
    if [ ! -S "$path" ]; then
        echo "❌ 无法证实本地 Docker unix socket：$path，已取消。" >&2
        return 1
    fi
    printf '%s\n' "$path"
}

docker_classify_storage() {
    local info="" mode="" root=""

    command -v jq >/dev/null 2>&1 || {
        echo "❌ 缺少 jq，无法识别 Docker 存储模式，已取消。" >&2
        return 1
    }
    info="$(docker info --format '{{json .}}' 2>/dev/null)" || {
        echo "❌ 无法查询 Docker 信息，已取消。不再在守护进程不可用时继续迁移或改写配置。" >&2
        return 1
    }
    [ -n "$info" ] || {
        echo "❌ Docker 信息为空，已取消。" >&2
        return 1
    }
    mode="$(printf '%s' "$info" | jq -r '
        def types:
            if (.DriverStatus | type) != "array" then null
            else [.DriverStatus[]? | select(type == "array" and (.[0] == "driver-type")) | .[1]]
            end;
        if type != "object" then "invalid"
        elif types == null then "invalid"
        elif (types | length) > 1 then "invalid"
        elif (types | length) == 1 and types[0] == "io.containerd.snapshotter.v1" then "containerd"
        elif (types | length) == 1 then "unknown"
        elif .Driver == "overlay2" or .Driver == "overlayfs" then "overlay2"
        else "unknown"
        end
    ' 2>/dev/null)" || {
        echo "❌ 无法解析 Docker 存储信息，已取消。" >&2
        return 1
    }
    root="$(printf '%s' "$info" | jq -r 'if type == "object" and (.DockerRootDir | type) == "string" then .DockerRootDir else "" end' 2>/dev/null)" || root=""
    case "$mode" in
        overlay2|containerd|unknown|invalid) ;;
        *) mode="invalid" ;;
    esac
    printf '%s\n%s\n' "$mode" "$root"
}

docker_migration_guard() {
    local parsed="" mode=""

    docker_assert_local_daemon >/dev/null || return 1
    parsed="$(docker_classify_storage)" || return 1
    mode="${parsed%%$'\n'*}"
    case "$mode" in
        overlay2) return 0 ;;
        containerd)
            echo "❌ 当前是 containerd image store（driver-type io.containerd.snapshotter.v1）。不会迁移该存储，也不会改 daemon.json 或把 Docker 固定在 28。" >&2
            return 1
            ;;
        *)
            echo "❌ 无法确认 Docker 存储为 overlay2（结果：${mode}），已取消迁移。" >&2
            return 1
            ;;
    esac
}

docker_show_storage_note() {
    local parsed="" mode="" root=""

    docker_assert_local_daemon >/dev/null || {
        echo "⚠️ 无法确认本机 Docker unix socket，已跳过存储模式显示，避免把远程 daemon 当成本机。"
        return 1
    }
    parsed="$(docker_classify_storage)" || {
        echo "⚠️ 无法读取本机 Docker 存储模式或 Docker Root Dir。"
        return 1
    }
    mode="${parsed%%$'\n'*}"
    root="${parsed#*$'\n'}"
    case "$mode" in
        overlay2) echo "ℹ️ Docker 存储模式：overlay2" ;;
        containerd) echo "ℹ️ Docker 存储模式：containerd image store" ;;
        *) echo "ℹ️ Docker 存储模式：未知（${mode}）" ;;
    esac
    echo "ℹ️ Docker Root Dir：${root:-未知}"
    if [ "$mode" = containerd ]; then
        echo "ℹ️ 检测到 containerd image store 的独立目录。YehBP 不会自动修改 daemon.json，也不会把 Docker 固定在 28。"
    fi
}

docker_dev_inode() {
    local path="$1" out=""
    [ -e "$path" ] || [ -S "$path" ] || return 1
    if out="$(stat -c '%d:%i' -- "$path" 2>/dev/null)"; then
        printf '%s\n' "$out"
        return 0
    fi
    if out="$(stat -f '%d:%i' -- "$path" 2>/dev/null)"; then
        printf '%s\n' "$out"
        return 0
    fi
    return 1
}

docker_capture_inventory() {
    local dest="$1" ids="" id="" running=""
    : > "$dest" || return 1
    ids="$(docker ps -aq --no-trunc 2>/dev/null)" || return 1
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        running="$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" || return 1
        case "$running" in
            true|false) ;;
            *)
                echo "❌ 容器 $id 运行状态无法识别，已取消。" >&2
                return 1
                ;;
        esac
        printf '%s %s\n' "$id" "$running" >> "$dest" || return 1
    done <<EOF
$ids
EOF
}

docker_verify_inventory() {
    local before="$1" id="" expected="" actual="" changed=0 current="" listed=""
    [ -f "$before" ] || return 1
    while read -r id expected; do
        [ -n "$id" ] || continue
        actual="$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" || {
            echo "⚠️ 容器 $id 在操作后无法读取；未自动改动其他容器。"
            changed=1
            continue
        }
        if [ "$actual" != "$expected" ]; then
            echo "⚠️ 容器 $id 运行状态由 $expected 变为 $actual；未自动改动无关容器。"
            changed=1
        fi
    done < "$before"
    listed="$(docker ps -aq --no-trunc 2>/dev/null)" || return 1
    while IFS= read -r current; do
        [ -n "$current" ] || continue
        if ! awk -v id="$current" 'BEGIN { found = 0 } $1 == id { found = 1 } END { exit found ? 0 : 1 }' "$before"; then
            echo "⚠️ 出现操作前未记录的容器 $current；未自动改动无关容器。"
            changed=1
        fi
    done <<EOF
$listed
EOF
    [ "$changed" -eq 0 ]
}

docker_restore_service_state() {
    local docker_active="$1" socket_active="$2" failed=0
    if [ "$docker_active" -eq 0 ]; then systemctl stop docker || failed=1; fi
    if [ "$socket_active" -eq 0 ]; then systemctl stop docker.socket || failed=1; fi
    if [ "$socket_active" -eq 1 ]; then systemctl start docker.socket || failed=1; fi
    if [ "$docker_active" -eq 1 ]; then systemctl start docker || failed=1; fi
    return "$failed"
}

# 返回 0：无需重启或已重启；2：用户取消。不因 live-restore 重启全部容器。
docker_offer_socket_restarts() {
    local socket="$1" old_inode="$2" new_inode="" ids="" id="" pid="" inode="" typ="" src="" dest="" seen="" confirm="" cid=""
    local -a affected=()

    if [ -z "$old_inode" ] || [ -z "$socket" ]; then
        echo "ℹ️ 未能记录旧 docker.sock，不重启容器。"
        return 0
    fi
    new_inode="$(docker_dev_inode "$socket" 2>/dev/null)" || {
        echo "ℹ️ 无法读取当前 docker.sock，不重启容器。"
        return 0
    }
    if [ "$old_inode" = "$new_inode" ]; then
        echo "ℹ️ docker.sock 未更换，不重启容器。"
        return 0
    fi
    ids="$(docker ps -q --no-trunc 2>/dev/null)" || return 1
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        while IFS=$'\t' read -r typ src dest; do
            [ "$typ" = bind ] || continue
            case "$dest" in
                /var/run/docker.sock|/run/docker.sock) ;;
                *) continue ;;
            esac
            pid="$(docker inspect -f '{{.State.Pid}}' "$id" 2>/dev/null)" || continue
            case "$pid" in
                ""|0|*[!0-9]*) continue ;;
            esac
            seen="/proc/${pid}/root${dest}"
            inode="$(docker_dev_inode "$seen" 2>/dev/null)" || continue
            if [ "$inode" = "$old_inode" ] && [ "$inode" != "$new_inode" ]; then
                affected+=("$id")
                break
            fi
        done <<EOF
$(docker inspect -f '{{range .Mounts}}{{printf "%s\t%s\t%s\n" .Type .Source .Destination}}{{end}}' "$id" 2>/dev/null)
EOF
    done <<EOF
$ids
EOF
    if [ "${#affected[@]}" -eq 0 ]; then
        echo "ℹ️ 没有确认仍挂载旧 docker.sock 的运行容器，不重启容器。"
        return 0
    fi
    echo "⚠️ 以下运行中的容器仍挂载旧 docker.sock："
    for cid in "${affected[@]}"; do
        printf '  - %s\n' "$cid"
    done
    read -r -p "是否仅重启这些容器？[y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "ℹ️ 已取消重启。上述容器未恢复到新的 docker.sock。"
        return 2
    fi
    for cid in "${affected[@]}"; do
        docker restart "$cid" || {
            echo "❌ 重启容器失败：$cid；未继续改动其他容器。" >&2
            return 1
        }
    done
}

docker_json_merge_logs() {
    python3 - "$1" <<'PY'
import json
import os
import sys
from decimal import Decimal

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("JSON 包含重复键：" + key)
        result[key] = value
    return result

def checked_float(token):
    value = float(token)
    if value != value or value in (float("inf"), float("-inf")) or Decimal(str(value)) != Decimal(token):
        raise ValueError("JSON 小数无法无损写回：" + token)
    return value

def load(path):
    with open(path, encoding="utf-8") as stream:
        return json.load(
            stream,
            object_pairs_hook=unique_object,
            parse_float=checked_float,
            parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)),
        )

path = sys.argv[1]
try:
    if not os.path.lexists(path):
        config = {}
    else:
        if os.path.islink(path) or not os.path.isfile(path):
            raise ValueError("配置不是普通文件")
        try:
            config = load(path)
        except json.JSONDecodeError:
            raise ValueError("配置已存在但不是合法 JSON")
        if not isinstance(config, dict):
            raise ValueError("daemon.json 必须是 JSON 对象")
    opts = config.get("log-opts", {})
    if opts is None:
        opts = {}
    if not isinstance(opts, dict):
        raise ValueError("log-opts 必须是对象")
    opts["max-size"] = "20m"
    opts["max-file"] = "3"
    config["log-driver"] = "json-file"
    config["log-opts"] = opts
    text = json.dumps(config, ensure_ascii=True, allow_nan=False, indent=2)
    loaded = json.loads(
        text,
        object_pairs_hook=unique_object,
        parse_float=checked_float,
        parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)),
    )
    candidate_opts = loaded.get("log-opts")
    if loaded.get("log-driver") != "json-file" or not isinstance(candidate_opts, dict):
        raise ValueError("日志配置候选无效")
    if candidate_opts.get("max-size") != "20m" or candidate_opts.get("max-file") != "3":
        raise ValueError("日志配置候选无效")
    sys.stdout.write(text + "\n")
except (OSError, ValueError) as error:
    print("Docker JSON 配置准备失败：" + str(error), file=sys.stderr)
    sys.exit(1)
PY
}

# =====================
#  功能 70：迁移 Docker 目录
# =====================
migrate_docker_datadir_openwrt() {
    local current_root new_root old_uci_root old_backup config_backup confirm root_dir

    command -v uci >/dev/null 2>&1 || {
        echo "❌ 未检测到 UCI，无法按 OpenWrt 方式迁移 Docker 数据目录。"
        return 1
    }
    docker_migration_guard || return 1

    current_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
    old_uci_root="$(uci -q get dockerd.globals.data_root || true)"
    [ -n "$current_root" ] || current_root="$old_uci_root"
    [ -n "$current_root" ] || current_root="/opt/docker"

    echo "📌 OpenWrt Docker 当前目录：$current_root"
    IFS= read -r -p "请输入迁移目标目录（例如 /data/docker；回车退出不迁移）: " new_root
    [ -n "$new_root" ] || { echo "✅ 未输入路径，已退出迁移。"; return 0; }
    if [ -z "${new_root//[[:space:]]/}" ]; then
        echo "❌ 目标目录不能为空白路径。"
        return 1
    fi
    case "$new_root" in
        /*) ;;
        *)
            echo "❌ 目标目录必须是绝对路径：$new_root"
            return 1
            ;;
    esac
    if [[ "$new_root" =~ ^/+$ ]]; then
        echo "❌ 目标目录不能是根目录：$new_root"
        return 1
    fi
    new_root="${new_root%/}"

    local current_real new_parent new_parent_real new_base new_resolved target_entries
    if [ -d "$current_root" ]; then
        current_real="$(CDPATH= cd -P -- "$current_root" 2>/dev/null && pwd -P)" || current_real="${current_root%/}"
    else
        current_real="${current_root%/}"
    fi
    [ -n "$current_real" ] || current_real="/"
    current_root="$current_real"

    if [ -L "$new_root" ]; then
        echo "❌ 目标目录不能是符号链接：$new_root"
        return 1
    fi
    if [ -e "$new_root" ] && [ ! -d "$new_root" ]; then
        echo "❌ 目标不是目录：$new_root"
        return 1
    fi

    new_parent="$(dirname "$new_root")"
    new_base="$(basename "$new_root")"
    if [ ! -d "$new_parent" ]; then
        echo "❌ 目标父目录不存在：$new_parent"
        return 1
    fi
    if [ -d "$new_root" ]; then
        new_resolved="$(CDPATH= cd -P -- "$new_root" 2>/dev/null && pwd -P)" || {
            echo "❌ 无法解析迁移目标目录：$new_root"
            return 1
        }
    else
        new_parent_real="$(CDPATH= cd -P -- "$new_parent" 2>/dev/null && pwd -P)" || {
            echo "❌ 无法解析目标父目录：$new_parent"
            return 1
        }
        if [ -z "$new_base" ] || [ "$new_base" = "." ] || [ "$new_base" = ".." ]; then
            echo "❌ 目标目录路径无效：$new_root"
            return 1
        fi
        if [ "$new_parent_real" = "/" ]; then
            new_resolved="/$new_base"
        else
            new_resolved="${new_parent_real}/${new_base}"
        fi
    fi
    new_root="$new_resolved"

    case "$new_root" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/overlay|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|\
        /bin/*|/boot/*|/dev/*|/etc/*|/lib/*|/lib64/*|/proc/*|/run/*|/sbin/*|/sys/*|/usr/*)
            echo "❌ 目标目录为系统关键目录，已取消迁移：$new_root"
            return 1
            ;;
    esac

    if [ "$current_root" = "/" ] || [ "$new_root" = "$current_root" ] || \
       [[ "$new_root" == "$current_root"/* ]] || [[ "$current_root" == "$new_root"/* ]]; then
        echo "❌ 目标目录不能与当前 Docker 根目录相同或互为父子目录：$new_root"
        return 1
    fi

    if [ -d "$new_root" ]; then
        if ! target_entries="$(LC_ALL=C ls -Aq -- "$new_root")"; then
            echo "❌ 无法读取目标目录，已取消迁移：$new_root"
            return 1
        fi
        if [ -n "$target_entries" ]; then
            echo "❌ 目标目录非空（包括隐藏文件），请选择独立的空目录：$new_root"
            return 1
        fi
    fi

    read -r -p "将停止 dockerd、复制数据并更新 /etc/config/dockerd；确认继续？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { echo "ℹ️ 已取消迁移。"; return 0; }

    _openwrt_dockerd_running() {
        if command -v pidof >/dev/null 2>&1; then
            pidof dockerd >/dev/null 2>&1
            return $?
        elif command -v pgrep >/dev/null 2>&1; then
            pgrep -x dockerd >/dev/null 2>&1
            return $?
        fi
        return 1
    }

    /etc/init.d/dockerd stop || {
        echo "❌ 停止 dockerd 失败，未修改数据。"
        return 1
    }

    local stop_wait=0
    while _openwrt_dockerd_running; do
        if [ "$stop_wait" -ge 30 ]; then
            echo "❌ 等待 dockerd 进程完全退出超时（${stop_wait}s），未修改数据。"
            /etc/init.d/dockerd start >/dev/null 2>&1 || true
            return 1
        fi
        stop_wait=$((stop_wait + 1))
        sleep 1
    done

    mkdir -p "$new_root" || { /etc/init.d/dockerd start; return 1; }
    if [ -d "$current_root" ] && [ -n "$(ls -A "$current_root" 2>/dev/null || true)" ]; then
        cp -a "$current_root"/. "$new_root"/ || {
            echo "❌ 数据复制失败，尝试恢复 dockerd。"
            /etc/init.d/dockerd start
            return 1
        }
    fi

    old_backup=""
    if [ -d "$current_root" ]; then
        old_backup="${current_root}.bak-$(date +%Y%m%d-%H%M%S)"
        mv "$current_root" "$old_backup" || {
            echo "❌ 无法保留旧 Docker 目录，未修改 UCI 配置。"
            /etc/init.d/dockerd start
            return 1
        }
    fi

    config_backup="/etc/config/dockerd.bak-$(date +%Y%m%d-%H%M%S)"
    cp -a /etc/config/dockerd "$config_backup" || {
        [ -n "$old_backup" ] && mv "$old_backup" "$current_root"
        /etc/init.d/dockerd start
        return 1
    }

    uci set dockerd.globals.data_root="$new_root"
    uci commit dockerd
    /etc/init.d/dockerd start || true

    local attempt=0
    root_dir=""
    while [ "$attempt" -lt 15 ]; do
        root_dir="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
        if [ "$root_dir" = "$new_root" ]; then
            echo "✅ 迁移成功：Docker Root Dir = $root_dir"
            echo "🧩 旧目录备份：${old_backup:-无}"
            echo "🧩 dockerd 配置备份：$config_backup"
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 1
    done

    echo "❌ 迁移校验失败（等待 ${attempt}s）：Docker Root Dir = ${root_dir:-未知}；正在回滚。"
    /etc/init.d/dockerd stop >/dev/null 2>&1 || true
    stop_wait=0
    while _openwrt_dockerd_running && [ "$stop_wait" -lt 30 ]; do
        stop_wait=$((stop_wait + 1))
        sleep 1
    done
    if _openwrt_dockerd_running; then
        echo "❌ 回滚无法确认 dockerd 退出；保留所有数据与备份（${old_backup:-无} / $config_backup），请手动恢复。"
        return 1
    fi

    cp -a "$config_backup" /etc/config/dockerd || true
    uci commit dockerd || true

    if [ -n "$old_backup" ] && [ -d "$old_backup" ] && [ ! -L "$old_backup" ]; then
        local current_safe=1
        case "$current_root" in
            ""|/|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/overlay|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var)
                current_safe=0
                ;;
            /*) ;;
            *) current_safe=0 ;;
        esac
        if [ "$current_safe" -eq 1 ] && [ ! -L "$current_root" ]; then
            if [ -d "$current_root" ]; then
                rm -rf -- "$current_root" || true
            fi
            if [ ! -e "$current_root" ] && [ ! -L "$current_root" ]; then
                mv -- "$old_backup" "$current_root" || echo "⚠️ 无法移回旧目录，请手动检查：$old_backup"
            else
                echo "⚠️ 占位路径未能安全清理，保留旧备份：$old_backup"
            fi
        else
            echo "⚠️ 当前目录路径未通过安全校验（$current_root），保留旧备份：$old_backup"
        fi
    fi

    /etc/init.d/dockerd start >/dev/null 2>&1 || true
    return 1
}

migrate_docker_datadir() {
    echo "📦 迁移 Docker 目录"
    if is_openwrt; then
        migrate_docker_datadir_openwrt
        return $?
    fi

    # 前置校验
    if [ -z "${BASH_VERSION:-}" ]; then exec /usr/bin/env bash "$0" "$@"; fi
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then echo "请以 root 权限运行（sudo bash $0）"; return 1; fi
    if ! command -v docker >/dev/null 2>&1; then
        echo "未检测到 Docker，请先安装 Docker 后再迁移。"
        return 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "未检测到 systemctl，无法停止/启动 docker 服务。"
        return 1
    fi
    docker_migration_guard || return 1

    local DEFAULT_ROOT="/var/lib/docker"
    local CURRENT_ROOT=""
    local NEW_ROOT=""
    local DAEMON_JSON="/etc/docker/daemon.json"
    local BACKUP_SUFFIX
    BACKUP_SUFFIX="$(date +%Y%m%d-%H%M%S)"

    # JSON 必须由真实解析器处理；缺少依赖时不自动安装或触碰服务。
    if ! command -v python3 >/dev/null 2>&1; then
        echo "❌ 迁移需要 python3 解析配置；请先准备依赖，已取消迁移。"
        return 1
    fi
    docker_migration_json() {
        python3 - "$DAEMON_JSON" "$@" <<'PY'
import json
import os
import sys
from decimal import Decimal

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("JSON 包含重复键：" + key)
        result[key] = value
    return result

def checked_float(token):
    value = float(token)
    if not value == value or value in (float("inf"), -float("inf")) or Decimal(str(value)) != Decimal(token):
        raise ValueError("JSON 小数无法无损写回：" + token)
    return value

try:
    path, mode = sys.argv[1:3]
    config = {}
    if os.path.lexists(path):
        if os.path.islink(path) or not os.path.isfile(path):
            raise ValueError("配置不是普通文件")
        with open(path, encoding="utf-8") as stream:
            config = json.load(stream, object_pairs_hook=unique_object, parse_float=checked_float,
                               parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
        if not isinstance(config, dict):
            raise ValueError("daemon.json 必须是 JSON 对象")
    if mode == "root":
        root = config.get("data-root", "")
        if not isinstance(root, str):
            raise ValueError("data-root 必须是字符串")
        sys.stdout.write(root + "\n.")
    else:
        config["data-root"] = sys.argv[3]
        print(json.dumps(config, ensure_ascii=True, allow_nan=False, indent=2))
except (OSError, ValueError) as error:
    print("❌ Docker JSON 配置准备失败：" + str(error), file=sys.stderr)
    sys.exit(1)
PY
    }
    local configured_root
    configured_root="$(docker_migration_json root)" || return 1
    configured_root="${configured_root%$'\n.'}"

    # 读取当前 Docker Root Dir（优先 docker info）
    CURRENT_ROOT="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true; printf '.')"
    CURRENT_ROOT="${CURRENT_ROOT%.}"
    CURRENT_ROOT="${CURRENT_ROOT%$'\n'}"
    if [[ -z "$CURRENT_ROOT" ]]; then
        CURRENT_ROOT="${configured_root:-$DEFAULT_ROOT}"
    fi

    echo "📌 Docker 默认目录：$DEFAULT_ROOT"
    echo "📌 Docker 当前目录：$CURRENT_ROOT"
    echo

    # 如果已经不是默认目录，询问是否继续迁移
    if [[ "$CURRENT_ROOT" != "$DEFAULT_ROOT" ]]; then
        echo "⚠️ 检测到 Docker 已不在默认目录（已迁移过）。"
        read -r -p "是否要再次迁移到新的目录？(y/N，回车默认不迁移): " again
        if [[ ! "$again" =~ ^[Yy]$ ]]; then
            echo "✅ 已取消迁移。"
            return 0
        fi
    fi

    # 读取用户输入的新目录（回车退出不迁移）
    read -r -p "请输入迁移目标目录（例如 /data/docker；回车退出不迁移）: " NEW_ROOT
    if [[ -z "$NEW_ROOT" ]]; then
        echo "✅ 未输入路径，已退出迁移。"
        return 0
    fi

    # 只接受可解析的现有目录；cd -P/pwd -P 解析 ..、尾斜杠与符号链接，
    # 不依赖额外 realpath 工具。任何解析/读取失败均在服务与配置变更前退出。
    if ! CURRENT_ROOT="$(CDPATH= cd -P -- "$CURRENT_ROOT" && pwd -P && printf '.')"; then
        echo "❌ 无法解析 Docker 当前目录，已取消迁移。"
        return 1
    fi
    # 哨兵保留路径末尾的换行；仅移除 pwd 自身输出的一个换行。
    CURRENT_ROOT="${CURRENT_ROOT%$'\n.'}"
    if ! NEW_ROOT="$(CDPATH= cd -P -- "$NEW_ROOT" && pwd -P && printf '.')"; then
        echo "❌ 无法解析迁移目标目录，已取消迁移。"
        return 1
    fi
    NEW_ROOT="${NEW_ROOT%$'\n.'}"
    if [[ -z "$CURRENT_ROOT" || -z "$NEW_ROOT" || "$CURRENT_ROOT" == / || "$NEW_ROOT" == / || "$NEW_ROOT" == "$CURRENT_ROOT" ||
          "$NEW_ROOT" == "$CURRENT_ROOT"/* || "$CURRENT_ROOT" == "$NEW_ROOT"/* ]]; then
        echo "❌ 源目录与目标目录相同、重叠或为根目录，已取消迁移。"
        return 1
    fi
    local target_entries
    # -A 包括隐藏文件；-q 避免仅含换行的文件名被命令替换吞掉。
    if ! target_entries="$(LC_ALL=C ls -Aq -- "$NEW_ROOT")"; then
        echo "❌ 无法读取目标目录，已取消迁移。"
        return 1
    fi
    if [[ -n "$target_entries" ]]; then
        echo "❌ 目标目录非空（包括隐藏文件），请选择独立的空目录。"
        return 1
    fi

    # 在子 shell 内记录本轮阶段；所有失败均通过同一回滚出口处理。
    (
        # EXIT trap 在函数局部变量退出作用域后执行，保存其所需路径。
        migration_current_root="$CURRENT_ROOT"
        migration_daemon_json="$DAEMON_JSON"
        OLD_BAK="${CURRENT_ROOT}.bak-${BACKUP_SUFFIX}"
        OVERRIDE="/etc/systemd/system/docker.service.d/override.conf"
        DAEMON_BAK="${DAEMON_JSON}.bak-${BACKUP_SUFFIX}"
        OVERRIDE_BAK="${OVERRIDE}.bak-${BACKUP_SUFFIX}"
        docker_active=0 socket_active=0 stop_attempted=0
        old_moved=0 placeholder_created=0 config_changed=0
        daemon_existed=0 rollback_ok=1
        unit="" state=""

        # 未知服务状态不能安全恢复；inactive/failed（3）是正常的未运行状态。
        for unit in docker docker.socket; do
            systemctl is-active --quiet "$unit"
            state=$?
            case "$state" in
                0) if [[ "$unit" == docker ]]; then docker_active=1; else socket_active=1; fi ;;
                3) ;;
                *) echo "❌ 无法确认 $unit 原运行状态，已取消迁移。"; exit 1 ;;
            esac
        done

        restore_services() {
            local failed=0
            if (( docker_active )); then systemctl start docker || failed=1; fi
            if (( socket_active )); then systemctl start docker.socket || failed=1; fi
            return "$failed"
        }

        rollback_migration() {
            local status=$?
            trap - EXIT
            (( status == 0 )) && return 0
            echo "↩️ 迁移失败，恢复本轮已完成的阶段……"
            # 切换后必须确认服务已停止，才能恢复目录与配置。
            if (( old_moved || config_changed )); then
                if ! systemctl stop docker docker.socket; then
                    echo "❌ 回滚无法停止 Docker；保留所有数据和备份，请手动恢复。"
                    return "$status"
                fi
                for unit in docker docker.socket; do
                    systemctl is-active --quiet "$unit"
                    if [[ "$?" != 3 ]]; then
                        echo "❌ 回滚未确认 $unit 停止；保留所有数据和备份。"
                        return "$status"
                    fi
                done
            fi
            if (( old_moved )); then
                if [[ ! -d "$OLD_BAK" || -L "$OLD_BAK" ]]; then
                    echo "❌ 旧目录备份不可用：$OLD_BAK；保留当前路径，请手动恢复。"
                    return "$status"
                fi
                # 只删除本轮创建的空占位；非空、挂载点或替换过的路径均不递归删除。
                if (( placeholder_created )) && [[ -e "$migration_current_root" || -L "$migration_current_root" ]]; then
                    if [[ -L "$migration_current_root" ]] || ! rmdir -- "$migration_current_root"; then
                        echo "❌ 无法安全移除占位目录，保留旧备份：$OLD_BAK"
                        return "$status"
                    fi
                fi
                if [[ -e "$migration_current_root" || -L "$migration_current_root" ]] || ! mv -- "$OLD_BAK" "$migration_current_root"; then
                    echo "❌ 无法恢复旧目录，保留备份：$OLD_BAK"
                    return "$status"
                fi
            fi
            if (( config_changed )); then
                if (( daemon_existed )); then
                    cp -a -- "$DAEMON_BAK" "$migration_daemon_json" || rollback_ok=0
                else
                    rm -f -- "$migration_daemon_json" || rollback_ok=0
                fi
            fi
            if (( config_changed )); then
                systemctl daemon-reload || rollback_ok=0
            fi
            if (( rollback_ok && stop_attempted )); then
                restore_services || rollback_ok=0
            fi
            if (( rollback_ok )); then
                echo "已回滚至迁移前状态。"
            else
                echo "❌ 回滚未完成；数据与配置备份已保留，请手动检查。"
            fi
            return "$status"
        }
        trap rollback_migration EXIT

        # 在停止服务和移动数据前确认依赖与配置备份可用。
        if ! command -v rsync >/dev/null 2>&1; then
            echo "❌ 缺少 rsync；请先准备依赖，已取消迁移。"
            exit 1
        fi
        if [[ -e "$OLD_BAK" || -L "$OLD_BAK" || -e "$DAEMON_BAK" || -L "$DAEMON_BAK" || -e "$OVERRIDE_BAK" || -L "$OVERRIDE_BAK" ]]; then
            echo "❌ 本轮备份路径已存在，已取消迁移。"
            exit 1
        fi
        # cp -a 会保留符号链接；tee 随后写穿链接会同时破坏所谓备份。
        # 特殊文件也无法作为可恢复的配置快照，停止服务前拒绝。
        for config_path in "$DAEMON_JSON" "$OVERRIDE"; do
            if [[ -L "$config_path" ]] || { [[ -e "$config_path" ]] && [[ ! -f "$config_path" ]]; }; then
                echo "❌ 配置不是普通文件：$config_path；已取消迁移。"
                exit 1
            fi
        done
        # show 返回合并 drop-in 后的有效 ExecStart；只检查，绝不重建命令。
        # 该人类可读格式不是 argv 序列化协议，因此仅接受无转义的简单参数。
        local effective_exec prepared_json
        effective_exec="$(systemctl show docker --property=ExecStart --value)" || {
            echo "❌ 无法读取 Docker 有效 ExecStart，已取消迁移。"; exit 1;
        }
        python3 - "$effective_exec" <<'PY' || exit 1
import re
import sys
unit = sys.argv[1]
match = re.fullmatch(
    r"\{ path=(/[^ ;{}]+) ; argv\[\]=([^;{}]+) ; ignore_errors=(?:yes|no)"
    r" ; start_time=\[[^\[\];{}\n]*\] ; stop_time=\[[^\[\];{}\n]*\]"
    r" ; pid=[0-9]+ ; code=[A-Za-z0-9()_-]+ ; status=-?[0-9]+(?:/[A-Za-z0-9_-]+)? \}", unit)
reason = "无法安全识别单一直接 dockerd ExecStart（不支持 shell、变量、转义或多命令）"
if match:
    path, arguments = match.groups()
    if path in ("/usr/bin/dockerd", "/usr/sbin/dockerd") and re.fullmatch(r"[A-Za-z0-9_./:=,@+ -]+", arguments):
        # 仅在上面的受限字母表内按空格检查；不执行、拼接或写回参数。
        args = arguments.split()
        if args and args[0] == path:
            reason = ""
            for arg in args[1:]:
                if arg.startswith(("--data-root", "--config-file", "-g")):
                    reason = "ExecStart 指定了 data-root/-g 或 config-file；请先手动统一 Docker 配置"
                    break
                if arg.startswith("-") and not arg.startswith("--") and arg not in ("-H", "-D"):
                    reason = "无法安全识别 ExecStart 短参数；请先手动检查 Docker 配置"
                    break
if reason:
    print("❌ " + reason + "，已取消迁移。", file=sys.stderr)
    sys.exit(1)
PY
        prepared_json="$(docker_migration_json update "$NEW_ROOT")" || exit 1
        mkdir -p "$(dirname "$DAEMON_JSON")" || exit 1
        if [[ -e "$DAEMON_JSON" || -L "$DAEMON_JSON" ]]; then
            cp -a -- "$DAEMON_JSON" "$DAEMON_BAK" || exit 1
            daemon_existed=1
        fi

        stop_attempted=1
        systemctl stop docker docker.socket || { echo "❌ 停止 Docker 失败，未复制数据。"; exit 1; }
        # stop 返回成功后仍确认服务和 socket 都已停止。
        for unit in docker docker.socket; do
            systemctl is-active --quiet "$unit"
            [[ "$?" == 3 ]] || { echo "❌ $unit 未确认停止，未复制数据。"; exit 1; }
        done
        mkdir -p "$NEW_ROOT" || exit 1
        if [[ -d "$CURRENT_ROOT" ]]; then
            rsync -aHAX --numeric-ids "$CURRENT_ROOT"/ "$NEW_ROOT"/ || {
                echo "❌ 数据复制失败，未切换目录。"; exit 1;
            }
            mv -- "$CURRENT_ROOT" "$OLD_BAK" || { echo "❌ 旧目录备份失败，未切换配置。"; exit 1; }
            old_moved=1
            echo "🧩 已备份旧目录到 $OLD_BAK"
        fi
        mkdir -p "$CURRENT_ROOT" || exit 1
        placeholder_created=1

        # rsync -aHAX --numeric-ids 已保留源目录及数据的所有权和权限。
        # 不重写目标或父目录元数据，避免破坏容器内 UID/GID 与访问权限。

        # 写入之前标记，确保部分写入失败也恢复文件原貌。
        config_changed=1
        printf '%s\n' "$prepared_json" | tee "$DAEMON_JSON" >/dev/null || exit 1
        systemctl daemon-reload || exit 1
        systemctl start docker || { echo "❌ 启动 Docker 失败。"; exit 1; }
        local ROOT_DIR
        ROOT_DIR="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
        [[ "$ROOT_DIR" == "$NEW_ROOT" ]] || {
            echo "❌ 迁移校验失败：当前 Docker Root Dir = ${ROOT_DIR:-未知}"; exit 1;
        }
        echo "✅ 迁移成功：Docker Root Dir = $ROOT_DIR"
        (( old_moved )) && echo "🧩 旧目录备份：$OLD_BAK"
        exit 0
    )
}

# =====================
#  功能 71：优化 Docker 日志（设置轮转）
# =====================
optimize_docker_logs() {
    local DAEMON_JSON="/etc/docker/daemon.json"
    local docker_socket="" candidate="" backup="" inventory="" old_inode=""
    local docker_active=0 socket_active=0 existed=0 unit="" state=""
    local restore_ok=1 offer_rc=0 ROOT_DIR="" LOG_DRIVER=""

    echo "🪵 优化 Docker 日志"
    if [ -z "${BASH_VERSION:-}" ]; then exec /usr/bin/env bash "$0" "$@"; fi
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then echo "请以 root 权限运行（sudo bash $0）"; return 1; fi
    if ! command -v docker >/dev/null 2>&1; then
        echo "未检测到 Docker，请先安装 Docker。"
        return 1
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        echo "未检测到 systemctl，无法重启 docker 服务。"
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "❌ 缺少 python3，无法可靠解析 daemon.json，已取消。"
        return 1
    fi
    docker_socket="$(docker_assert_local_daemon)" || return 1
    if [ -L "$DAEMON_JSON" ] || { [ -e "$DAEMON_JSON" ] && [ ! -f "$DAEMON_JSON" ]; }; then
        echo "❌ 配置不是普通文件：$DAEMON_JSON，已取消。"
        return 1
    fi
    if [ ! -e "$DAEMON_JSON" ]; then
        echo "ℹ️ daemon.json 不存在，将新建仅包含日志轮转的配置。"
    fi
    candidate="$(docker_json_merge_logs "$DAEMON_JSON")" || return 1
    [ -n "$candidate" ] || {
        echo "❌ 日志配置候选为空，已取消。"
        return 1
    }

    for unit in docker docker.socket; do
        systemctl is-active --quiet "$unit"
        state=$?
        case "$state" in
            0)
                if [ "$unit" = docker ]; then docker_active=1; else socket_active=1; fi
                ;;
            3) ;;
            *)
                echo "❌ 无法确认 $unit 原运行状态，已取消。"
                return 1
                ;;
        esac
    done

    inventory="$(mktemp)" || return 1
    if ! docker_capture_inventory "$inventory"; then
        echo "❌ 无法记录容器清单，已取消，未修改配置。"
        rm -f -- "$inventory"
        return 1
    fi
    old_inode="$(docker_dev_inode "$docker_socket" 2>/dev/null || true)"

    if [ -f "$DAEMON_JSON" ]; then
        backup="${DAEMON_JSON}.bak-$(date +%Y%m%d-%H%M%S)"
        if [ -e "$backup" ] || [ -L "$backup" ]; then
            echo "❌ 本轮备份路径已存在，已取消。"
            rm -f -- "$inventory"
            return 1
        fi
        cp -a -- "$DAEMON_JSON" "$backup" || {
            echo "❌ 无法备份配置，已取消。"
            rm -f -- "$inventory"
            return 1
        }
        existed=1
    else
        mkdir -p -- "$(dirname "$DAEMON_JSON")" || {
            rm -f -- "$inventory"
            return 1
        }
    fi

    if ! printf '%s\n' "$candidate" | tee "$DAEMON_JSON" >/dev/null; then
        echo "❌ 写入配置失败，正在恢复。"
        restore_ok=1
        if [ "$existed" -eq 1 ]; then
            cp -a -- "$backup" "$DAEMON_JSON" || restore_ok=0
        else
            rm -f -- "$DAEMON_JSON" || restore_ok=0
        fi
        rm -f -- "$inventory"
        if [ "$restore_ok" -eq 1 ]; then
            echo "已恢复原配置。"
        else
            echo "❌ 回滚未完成；请手动检查配置。"
        fi
        return 1
    fi

    if ! systemctl restart docker; then
        echo "❌ docker 重启失败，正在恢复原配置和服务状态。"
        restore_ok=1
        if [ "$existed" -eq 1 ]; then
            cp -a -- "$backup" "$DAEMON_JSON" || restore_ok=0
        else
            rm -f -- "$DAEMON_JSON" || restore_ok=0
        fi
        docker_restore_service_state "$docker_active" "$socket_active" || restore_ok=0
        rm -f -- "$inventory"
        if [ "$restore_ok" -eq 1 ]; then
            echo "已恢复原配置和服务状态。"
        else
            echo "❌ 回滚未完成；配置备份已保留，请手动检查。"
        fi
        return 1
    fi

    docker_offer_socket_restarts "$docker_socket" "$old_inode"
    offer_rc=$?
    if [ "$offer_rc" -eq 2 ]; then
        docker_verify_inventory "$inventory" || true
        rm -f -- "$inventory"
        return 0
    fi
    if [ "$offer_rc" -ne 0 ] || ! docker_verify_inventory "$inventory"; then
        rm -f -- "$inventory"
        echo "⚠️ 日志配置已写入，但容器未完全恢复；未自动改动无关容器。"
        return 1
    fi
    rm -f -- "$inventory"
    ROOT_DIR="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
    LOG_DRIVER="$(docker info --format '{{.LoggingDriver}}' 2>/dev/null || true)"
    echo "✅ Docker 日志轮转已启用（20m x 3），RootDir：${ROOT_DIR:-未知}，LogDriver：${LOG_DRIVER:-未知}"
}
# ========== 外部扩展脚本按需加载 ==========

load_mosdns_schedule_asset() {
    yehbp_load_asset "assets/mosdns/schedule.sh" "mosdns 规则计划脚本"
}

# ========== IPTV rtp2httpd ==========

load_rtp2httpd_asset() {
    yehbp_load_asset "assets/iptv/rtp2httpd.sh" "rtp2httpd 功能脚本"
}

manage_rtp2httpd_menu() {
    local choice rc=0

    while true; do
        printf '📺 安装/删除/升级 IPTV（rtp2httpd）\n'
        echo "本菜单用于安装和配置 rtp2httpd 直播、回放转发服务。"
        echo "如需获取频道数据并生成播放列表，请参考："
        echo "https://github.com/perryyeh/yehbp/tree/main/assets/iptv#readme"
        echo "演示代码：https://github.com/perryyeh/yehbp/blob/main/assets/iptv/iptv.py"
        echo "该代码已在上海电信环境下测试通过；其他运营商请参考代码自行适配。"
        echo "1）查看 rtp2httpd 状态/版本"
        echo "2）安装/设置 rtp2httpd"
        echo "3）删除配置"
        echo "4）升级rtp2httpd版本"
        echo "5）重启 rtp2httpd 实例"
        echo "0）返回"
        if ! read -r -p "[80 rtp2httpd] 请输入要操作的序号（0 返回主菜单）: " choice; then
            echo
            echo "↩️ 已返回主菜单。"
            return "$rc"
        fi
        case "$choice" in
            0|"")
                echo "↩️ 已返回主菜单。"
                return 0
                ;;
            1|2|3|4|5)
                load_rtp2httpd_asset || {
                    rc=$?
                    echo "❌ 外部脚本加载失败。"
                    continue
                }
                ;;
            *)
                echo "❌ 无效选项，请重新输入。"
                continue
                ;;
        esac
        case "$choice" in
            1) rtp2httpd_show_config ;;
            2) rtp2httpd_install ;;
            3) rtp2httpd_delete ;;
            4) rtp2httpd_upgrade ;;
            5) rtp2httpd_restart ;;
        esac
        rc=$?
        echo "----------------------------"
    done
}

load_mihomo_subscription_asset() {
    yehbp_load_asset "assets/mihomo/subscription.sh" "Mihomo 外部订阅功能脚本"
}

load_native_mihomo_subscription_asset() {
    yehbp_load_asset "assets/mihomo/native-subscription.sh" "原生 Mihomo 订阅功能脚本"
}

manage_mihomo_subscription_menu() {
    local choice rc=0

    while true; do
        echo "🔧 Mihomo 外部订阅配置"
        echo "1）添加/修改外部订阅"
        echo "2）立即更新外部订阅"
        echo "3）删除外部订阅（保留当前配置）"
        echo "4）查看订阅更新日志"
        echo "0）返回"
        if ! read -r -p "[21 Mihomo 外部订阅] 请输入要操作的序号（0 返回主菜单）: " choice; then
            echo
            echo "↩️ 已返回主菜单。"
            return "$rc"
        fi
        case "$choice" in
            0|"")
                echo "↩️ 已返回主菜单。"
                return 0
                ;;
            1|2|3|4) ;;
            *)
                echo "❌ 无效选项，请重新输入。"
                continue
                ;;
        esac

        echo "ℹ️ 正在加载 Mihomo 外部订阅功能脚本…"
        load_mihomo_subscription_asset || {
            rc=$?
            echo "❌ 外部脚本加载失败。"
            continue
        }
        case "$choice" in
            1) mihomo_subscription_add_or_replace ;;
            2) mihomo_subscription_manual_update ;;
            3) mihomo_subscription_delete ;;
            4) mihomo_subscription_show_log ;;
        esac
        rc=$?
        echo "----------------------------"
    done
}

manage_native_mihomo_subscription() {
    echo "ℹ️ 正在加载原生 Mihomo 订阅功能脚本…"
    load_native_mihomo_subscription_asset || return 1
    manage_native_mihomo_subscription_menu
}

# ========== 主循环 ==========

yehbp_main() {
    local choice
    install_dependencies || exit $?
    show_menu

    while true; do
        if ! read -r -p "[主菜单] 请选择功能（0 显示菜单，99 退出）：" choice; then
            echo
            echo "退出脚本。"
            exit 0
        fi
        case $choice in
            0) show_menu; continue ;;
            1) os_info ;;
            2) nic_info ;;
            3) disk_info ;;
            4) if is_openwrt; then echo "💽 格式化磁盘并挂载"; echo "ℹ️ iStoreOS 请使用系统存储管理格式化和挂载磁盘。"; else format_disk; fi ;;
            6) docker_info ;;
            7) install_docker ;;
            8) create_macvlan_network ;;
            9) clean_macvlan_network ;;
            60) install_portainer ;;
            61) install_portainer_agent ;;
            62) configure_portainer_agent_secret ;;
            11) install_librespeed ;;
            14) install_adguardhome ;;
            19) mosdns_menu ;;
            20) install_mihomo ;;
            21) manage_mihomo_subscription_menu ;;
            22) manage_native_mihomo_subscription ;;
            25) install_ddnsgo ;;
            26) install_lucky ;;
            65) manage_dockcheck_auto_update ;;
            66) run_dockcheck_auto_update_once ;;
            68) restore_docker_compose_project ;;
            69) delete_docker_container_and_image ;;
            80) manage_rtp2httpd_menu ;;
            89) manage_socks5_proxy ;;
            90) create_macvlan_bridge ;;
            91) clean_macvlan_bridge ;;
            70) migrate_docker_datadir ;;
            71) if is_openwrt; then echo "🪵 优化 Docker 日志"; echo "ℹ️ OpenWrt dockerd 日志配置不使用 daemon.json；该功能当前不适用。"; else optimize_docker_logs; fi ;;
            72) if is_openwrt; then echo "📜 优化 journald 日志"; echo "ℹ️ OpenWrt 使用 logd/logread，不使用 journald；该功能当前不适用。"; else optimize_journald_to_volatile; fi ;;
            99|exit|quit|q) echo "退出脚本。"; exit 0 ;;
            999|del|delete|uninstall|remove|rm) uninstall_yehbp_cli ;;
            *) echo "无效选项，请重新输入。" ;;
        esac
        echo "============================"
    done
}

if [ "${YEHBP_SOURCE_ONLY:-0}" != "1" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    yehbp_main "$@"
fi
