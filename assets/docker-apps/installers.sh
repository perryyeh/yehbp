#!/bin/bash
# YehBP Docker Compose 应用安装公共骨架与 6 个应用安装器（由 install.sh 按需加载）
# 覆盖：LibreSpeed、AdGuardHome、MosDNS、Mihomo、ddns-go、Lucky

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
    local APP_REPO_URL="https://github.com/perryyeh/librespeed.git"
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
    local choice
    echo "🔧 mosdns"
    echo "1）安装 mosdns"
    echo "2）设置规则更新"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " choice || return 1
    case "$choice" in
        1) install_mosdns ;;
        2)
            load_mosdns_schedule_asset || return 1
            mosdns_configure_existing
            ;;
        0|"") return 0 ;;
        *) echo "❌ 无效选项。"; return 1 ;;
    esac
}

mosdns_prompt_isp_upstream() {
    local work_dir="$1"
    local isp_input isp_asset ip isp_valid
    local -a isp_upstreams=()

    # 运营商 DNS 可选；默认保持原阿里/腾讯行为。
    enable_isp=""
    read -r -p "是否添加运营商 DNS 作为国内优先上游？[y/N]: " enable_isp || return 1
    if [[ "$enable_isp" =~ ^[Yy]$ ]]; then
        isp_asset="$(mktemp "$work_dir/.isp-upstream.XXXXXX")" || return 1
        if ! download_yehbp_asset "assets/mosdns/isp-upstream.sh" "$isp_asset" || ! bash -n "$isp_asset"; then
            rm -f "$isp_asset"
            return 1
        fi
        # shellcheck disable=SC1090
        source "$isp_asset"
        rm -f "$isp_asset"
        echo "请输入实际运营商 IPv4 DNS，多个地址用空格分隔。"
        echo "请勿输入会转发回 AdGuard Home / mosdns 的路由器地址，以免形成循环。"
        while true; do
            read -r -p "运营商 DNS: " isp_input || return 1
            read -r -a isp_upstreams <<< "$isp_input"
            isp_valid=1
            [ "${#isp_upstreams[@]}" -gt 0 ] || isp_valid=0
            for ip in "${isp_upstreams[@]}"; do
                mosdns_validate_isp_ipv4 "$ip" && [ "$ip" != 192.0.2.1 ] || isp_valid=0
            done
            [ "$isp_valid" -eq 1 ] && break
            echo "❌ 请至少输入一个有效 IPv4 DNS 地址"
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
    local APP_REPO_URL="https://github.com/perryyeh/mihomo.git"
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
    local APP_REPO_URL="https://github.com/perryyeh/ddnsgo.git"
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
    local APP_REPO_URL="https://github.com/perryyeh/lucky.git"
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
