#!/bin/bash
# YehBP Dockcheck 自动更新管理模块（由 install.sh 按需加载）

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
    local base_dir tmp_dir dockcheck_source dockcheck_update local_version remote_version rc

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
        cp -f "$tmp_dir/dockcheck.sh" "$base_dir/dockcheck.sh" && chmod 0755 "$base_dir/dockcheck.sh" || return 1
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
    local choice

    echo "🛠️ 安装/设置/删除/升级 Dockcheck"
    echo "1）查看 Dockcheck 状态/版本"
    echo "2）安装/设置 Dockcheck"
    echo "3）删除 Dockcheck"
    echo "4）升级Dockcheck版本"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " choice
    case "$choice" in
        1) show_dockcheck_auto_update_status ;;
        2) install_dockcheck_auto_update ;;
        3) cleanup_dockcheck_auto_update ;;
        4) sync_dockcheck_auto_update_components ;;
        *) return 0 ;;
    esac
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

    echo "安装目录：$base_dir"
    echo "1）检查并更新docker compose 容器"
    echo "2）只检查全部容器，不更新"
    echo "3）检查/拉取非 compose 容器镜像（不重建容器）"
    echo "0）返回"
    read -r -p "请输入要操作的序号: " mode
    case "$mode" in
        1)
            echo "⚠️ 更新会拉取新镜像并重建相关 compose 容器；对应服务网络可能短暂中断。"
            read -r -p "确认立即更新有新镜像的 compose 容器？[y/N]: " confirm
            if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                echo "ℹ️ 已取消更新。"
                return 0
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
                return 0
            fi

            echo "将检查这些非 compose 容器："
            printf '%s' "$non_compose_names" | sed 's/^/  - /'
            echo "⚠️ Dockcheck 对非 compose 容器只会拉取新镜像，不会重建容器。"
            read -r -p "确认继续？[y/N]: " confirm
            if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                echo "ℹ️ 已取消。"
                return 0
            fi

            names_csv="$(printf '%s' "$non_compose_names" | paste -sd, -)"
            run_dockcheck_manual_action "$base_dir" --ignore-delay --docker-run --fix-mac-interactive "$names_csv"
            ;;
        *) return 0 ;;
    esac
}

