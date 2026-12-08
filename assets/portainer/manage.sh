#!/bin/bash
# YehBP Portainer 与 Portainer Agent 管理模块（由 install.sh 按需加载）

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

