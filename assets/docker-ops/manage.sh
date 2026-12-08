#!/bin/bash
# YehBP Docker 安装/升级、容器清理、项目恢复、目录迁移与日志优化模块（由 install.sh 按需加载）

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

