#!/bin/bash
# YehBP 系统信息、磁盘格式化与 journald 运维模块（由 install.sh 按需加载）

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
