#!/usr/bin/env bash
# Apply mosdns my-list mode and refresh cron scripts.
# List URLs stay in cron/sync.conf; this file only changes switches, log level, and schedule files.

MOSDNS_CRON_RAW_BASE="${MOSDNS_CRON_RAW_BASE:-https://raw.githubusercontent.com/perryyeh/mosdns/main/cron}"

mosdns_http_get() {
    local url="$1" dst="$2"
    if command -v curl >/dev/null 2>&1 && declare -F yehbp_curl >/dev/null 2>&1; then
        yehbp_curl --connect-timeout 10 --max-time 60 -fsSL "$url" -o "$dst"
    elif command -v curl >/dev/null 2>&1; then
        command curl --connect-timeout 10 --max-time 60 -fsSL "$url" -o "$dst"
    else
        if declare -F require_curl_for_configured_proxy >/dev/null 2>&1; then
            require_curl_for_configured_proxy || return 1
        fi
        wget -q -T 60 -O "$dst" "$url"
    fi
}

mosdns_env_get() {
    local file="$1" key="$2" value
    [ -f "$file" ] || return 1
    value="$(awk -F= -v key="$key" '$1 == key { print substr($0, index($0, "=") + 1); found=1 } END { if (!found) exit 1 }' "$file")" || return 1
    printf '%s\n' "$value"
}

mosdns_env_set_many() {
    local file="$1" tmp pair key val pairs=""
    shift
    [ -f "$file" ] && [ "$#" -gt 0 ] || return 1
    for pair in "$@"; do
        key="${pair%%=*}"
        val="${pair#*=}"
        [ -n "$key" ] && [ "$key" != "$pair" ] || return 1
        case "$val" in
            0|1|2) ;;
            *) return 1 ;;
        esac
        pairs="${pairs:+${pairs}|}${key}=${val}"
    done
    tmp="$(mktemp "$(dirname "$file")/.mosdns-env.XXXXXX")" || return 1
    cp -p "$file" "$tmp" 2>/dev/null || true
    if ! awk -v pairs="$pairs" '
        BEGIN {
            n = split(pairs, lines, "|")
            order_count = 0
            for (i = 1; i <= n; i++) {
                if (lines[i] == "") continue
                pos = index(lines[i], "=")
                k = substr(lines[i], 1, pos - 1)
                v = substr(lines[i], pos + 1)
                if (!(k in vals)) {
                    order[++order_count] = k
                }
                vals[k] = v
                seen[k] = 0
            }
        }
        {
            pos = index($0, "=")
            if (pos > 0) {
                k = substr($0, 1, pos - 1)
                if (k in vals) {
                    print k "=" vals[k]
                    seen[k] = 1
                    next
                }
            }
            print
        }
        END {
            for (i = 1; i <= order_count; i++) {
                k = order[i]
                if (!seen[k]) print k "=" vals[k]
            }
        }
    ' "$file" > "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    mv -f -- "$tmp" "$file" || { rm -f -- "$tmp"; return 1; }
}

mosdns_env_set() {
    local file="$1" key="$2" value="$3"
    mosdns_env_set_many "$file" "${key}=${value}"
}

mosdns_effective_my_mode() {
    local file="$1" mode candidates promote
    mode="$(mosdns_env_get "$file" MOSDNS_MY_MODE 2>/dev/null || true)"
    case "$mode" in
        0|1|2) printf '%s\n' "$mode"; return 0 ;;
        "") ;;
        *) printf '0\n'; return 0 ;;
    esac
    candidates="$(mosdns_env_get "$file" MOSDNS_SYNC_CANDIDATES_ENABLED 2>/dev/null || true)"
    promote="$(mosdns_env_get "$file" MOSDNS_PROMOTE_ENABLED 2>/dev/null || true)"
    if [ "$candidates" = "1" ] || [ "$promote" = "1" ]; then
        printf '1\n'
    else
        printf '0\n'
    fi
}

mosdns_get_log_level() {
    local file="$1"
    [ -f "$file" ] || return 1
    awk '
        /^log:[[:space:]]*(#.*)?$/ { in_log = 1; next }
        in_log && /^[^[:space:]#]/ { in_log = 0 }
        in_log && /^[[:space:]]+level:[[:space:]]*/ { print $2; found = 1; exit }
        END { if (!found) exit 1 }
    ' "$file"
}

mosdns_get_log_file() {
    local file="$1"
    [ -f "$file" ] || return 1
    awk '
        /^log:[[:space:]]*(#.*)?$/ { in_log = 1; next }
        in_log && /^[^[:space:]#]/ { in_log = 0 }
        in_log && /^[[:space:]]+file:[[:space:]]*/ {
            value = $2
            gsub(/^["'"'"']|["'"'"']$/, "", value)
            print value
            found = 1
            exit
        }
        END { if (!found) exit 0 }
    ' "$file"
}

# mosdns_set_log_level <config> <info|warn> [log_file]
# info 默认写入 /dev/shm/mosdns.log；warn 默认删除 log.file（仅输出到容器日志）。
mosdns_set_log_level() {
    local file="$1" level="$2" log_file="${3-}" tmp
    [ -f "$file" ] || return 1
    case "$level" in
        info|warn) ;;
        *) return 1 ;;
    esac
    if [ "$#" -lt 3 ]; then
        case "$level" in
            info) log_file="/dev/shm/mosdns.log" ;;
            *) log_file="" ;;
        esac
    fi
    case "$level" in
        info) [ -n "$log_file" ] || return 1 ;;
        *) log_file="" ;;
    esac
    tmp="$(mktemp "$(dirname "$file")/.mosdns-log.XXXXXX")" || return 1
    if ! awk -v level="$level" -v log_file="$log_file" '
        BEGIN { in_log = 0; level_done = 0; file_done = 0 }
        /^log:[[:space:]]*(#.*)?$/ {
            in_log = 1
            print
            next
        }
        in_log && /^[^[:space:]#]/ {
            in_log = 0
        }
        in_log && !level_done && /^[[:space:]]+level:[[:space:]]*/ {
            match($0, /^[[:space:]]+/)
            indent = substr($0, 1, RLENGTH)
            print indent "level: " level
            level_done = 1
            if (log_file != "" && !file_done) {
                print indent "file: \"" log_file "\""
                file_done = 1
            }
            next
        }
        in_log && /^[[:space:]]+file:[[:space:]]*/ {
            if (log_file != "" && !file_done) {
                match($0, /^[[:space:]]+/)
                indent = substr($0, 1, RLENGTH)
                print indent "file: \"" log_file "\""
                file_done = 1
            }
            next
        }
        { print }
        END { if (!level_done) exit 1 }
    ' "$file" > "$tmp"; then
        rm -f -- "$tmp"
        echo "❌ 未找到 mosdns 日志级别，取消修改" >&2
        return 1
    fi
    cat "$tmp" > "$file" || { rm -f -- "$tmp"; return 1; }
    rm -f -- "$tmp"
}

mosdns_apply_rules_enabled() {
    local dir="$1" enabled="$2"
    mosdns_env_set_many "$dir/cron/cron.env" "MOSDNS_SYNC_RULES_ENABLED=$enabled"
}

mosdns_apply_my_mode() {
    local dir="$1" mode="$2" candidates=0 promote=0 level=warn env_file env_bak
    case "$mode" in
        0) ;;
        1) candidates=1; promote=1; level=info ;;
        2) ;;
        *) echo "❌ 无效的私人规则模式：$mode" >&2; return 1 ;;
    esac
    env_file="$dir/cron/cron.env"
    [ -f "$env_file" ] && [ -f "$dir/config.yaml" ] || return 1
    env_bak="$(mktemp "$(dirname "$env_file")/.mosdns-env-bak.XXXXXX")" || return 1
    cp -p "$env_file" "$env_bak" || { rm -f -- "$env_bak"; return 1; }
    if ! mosdns_env_set_many "$env_file" \
        "MOSDNS_MY_MODE=$mode" \
        "MOSDNS_SYNC_CANDIDATES_ENABLED=$candidates" \
        "MOSDNS_PROMOTE_ENABLED=$promote"; then
        mv -f -- "$env_bak" "$env_file" 2>/dev/null || rm -f -- "$env_bak"
        return 1
    fi
    if ! mosdns_set_log_level "$dir/config.yaml" "$level"; then
        mv -f -- "$env_bak" "$env_file" 2>/dev/null || true
        rm -f -- "$env_bak"
        return 1
    fi
    rm -f -- "$env_bak"
}

mosdns_public_rule_label() {
    case "$1" in
        0) printf '%s' "不处理" ;;
        1) printf '%s' "每日同步 v2ray-rules 公共规则" ;;
        *) return 1 ;;
    esac
}

mosdns_private_rule_label() {
    case "$1" in
        0) printf '%s' "不处理" ;;
        1) printf '%s' "根据本机日志自动统计与合并" ;;
        2) printf '%s' "每日同步 YehBP 私人规则" ;;
        *) return 1 ;;
    esac
}

mosdns_show_private_rule_modes() {
    local current="$1" mode label mark
    echo "私人规则处理方式："
    for mode in 0 1 2; do
        label="$(mosdns_private_rule_label "$mode")" || return 1
        [ "$mode" != "1" ] || label="${label}【建议选择】"
        mark=""
        [ "$mode" != "$current" ] || mark="【当前选择】"
        printf '  %s）%s%s\n' "$mode" "$label" "$mark"
    done
    echo "提示：1 和 2 互斥，只能二选一。"
}

mosdns_read_rule_choices() {
    local dir="$1" rules_answer mode_answer current_rules current_mode
    [ -f "$dir/cron/cron.env" ] && [ -f "$dir/config.yaml" ] || {
        echo "❌ 未找到 $dir/cron/cron.env 或 config.yaml"
        return 1
    }
    current_rules="$(mosdns_env_get "$dir/cron/cron.env" MOSDNS_SYNC_RULES_ENABLED 2>/dev/null || echo 0)"
    current_mode="$(mosdns_effective_my_mode "$dir/cron/cron.env")"
    echo "公共规则处理方式："
    local option label mark
    for option in 0 1; do
        label="$(mosdns_public_rule_label "$option")" || return 1
        [ "$option" != "1" ] || label="${label}【建议选择】"
        mark=""
        [ "$option" != "$current_rules" ] || mark="【当前选择】"
        printf '  %s）%s%s\n' "$option" "$label" "$mark"
    done
    read -r -p "请选择 [0/1]（回车保持当前选择）: " rules_answer || return 1
    rules_answer="${rules_answer:-$current_rules}"
    case "$rules_answer" in
        0|1) ;;
        *) echo "❌ 请输入 0 或 1。" >&2; return 1 ;;
    esac
    mosdns_show_private_rule_modes "$current_mode"
    read -r -p "请选择 [0/1/2]（回车保持当前选择）: " mode_answer || return 1
    mode_answer="${mode_answer:-$current_mode}"
    case "$mode_answer" in
        0|1|2) ;;
        *) echo "❌ 无效的私人规则模式：$mode_answer" >&2; return 1 ;;
    esac
    MOSDNS_RULES_CHOICE="$rules_answer"
    MOSDNS_MY_CHOICE="$mode_answer"
}

mosdns_apply_rule_choices() {
    local dir="$1" candidates=0 promote=0 level=warn env_file env_bak
    case "$MOSDNS_RULES_CHOICE" in
        0|1) ;;
        *) echo "❌ 无效的公共规则选项：$MOSDNS_RULES_CHOICE" >&2; return 1 ;;
    esac
    case "$MOSDNS_MY_CHOICE" in
        0) ;;
        1) candidates=1; promote=1; level=info ;;
        2) ;;
        *) echo "❌ 无效的私人规则模式：$MOSDNS_MY_CHOICE" >&2; return 1 ;;
    esac
    env_file="$dir/cron/cron.env"
    [ -f "$env_file" ] && [ -f "$dir/config.yaml" ] || return 1
    env_bak="$(mktemp "$(dirname "$env_file")/.mosdns-env-bak.XXXXXX")" || return 1
    cp -p "$env_file" "$env_bak" || { rm -f -- "$env_bak"; return 1; }
    if ! mosdns_env_set_many "$env_file" \
        "MOSDNS_SYNC_RULES_ENABLED=$MOSDNS_RULES_CHOICE" \
        "MOSDNS_MY_MODE=$MOSDNS_MY_CHOICE" \
        "MOSDNS_SYNC_CANDIDATES_ENABLED=$candidates" \
        "MOSDNS_PROMOTE_ENABLED=$promote"; then
        mv -f -- "$env_bak" "$env_file" 2>/dev/null || rm -f -- "$env_bak"
        return 1
    fi
    if ! mosdns_set_log_level "$dir/config.yaml" "$level"; then
        mv -f -- "$env_bak" "$env_file" 2>/dev/null || true
        rm -f -- "$env_bak"
        return 1
    fi
    rm -f -- "$env_bak"
    echo "✅ 公共规则处理方式：${MOSDNS_RULES_CHOICE}）$(mosdns_public_rule_label "$MOSDNS_RULES_CHOICE")"
    echo "✅ 私人规则处理方式：${MOSDNS_MY_CHOICE}）$(mosdns_private_rule_label "$MOSDNS_MY_CHOICE")"
}

mosdns_configure_instance() {
    local dir="$1" name="$2" old_level new_level old_file new_file running
    mosdns_read_rule_choices "$dir" || return 1
    old_level="$(mosdns_get_log_level "$dir/config.yaml")" || return 1
    old_file="$(mosdns_get_log_file "$dir/config.yaml")" || return 1
    mosdns_update_cron_scripts "$dir" || return 1
    mosdns_apply_rule_choices "$dir" || return 1
    new_level="$(mosdns_get_log_level "$dir/config.yaml")" || return 1
    new_file="$(mosdns_get_log_file "$dir/config.yaml")" || return 1
    mosdns_load_crontab "$name" || return 1
    if [ "$old_level" != "$new_level" ] || [ "$old_file" != "$new_file" ]; then
        if ! docker restart "$name" >/dev/null; then
            echo "❌ 规则配置已保存，但容器重启失败。" >&2
            return 1
        fi
        running="$(docker inspect -f '{{.State.Running}}' "$name")" || return 1
        if [ "$running" != "true" ]; then
            echo "❌ 容器重启后未处于运行状态。" >&2
            return 1
        fi
        echo "✅ 已自动重启 mosdns，规则设置已生效。"
    fi
    echo "✅ 已更新规则计划。"
}

mosdns_offer_rule_configuration() {
    local dir="$1" name="$2" choice
    echo "是否现在配置规则更新？"
    echo "  0）稍后配置"
    echo "  1）现在配置"
    read -r -p "请选择 [0/1]（回车默认 0）: " choice || return 1
    case "${choice:-0}" in
        0) echo "ℹ️ 已跳过，可稍后通过 19 → 2 设置规则更新。" ;;
        1)
            mosdns_configure_instance "$dir" "$name" || return 1
            ;;
        *) echo "❌ 请输入 0 或 1。" >&2; return 1 ;;
    esac
}

mosdns_merge_sync_conf() {
    local dest="$1" upstream="$2" tmp line target found="" required
    local -a required_names=(my/whitelist.txt my/greylist.txt my/blacklist.txt my/hosts.txt)
    [ -f "$dest" ] && [ -f "$upstream" ] || return 1
    tmp="$(mktemp "$(dirname "$dest")/.sync-conf.XXXXXX")" || return 1
    cp "$dest" "$tmp" || { rm -f "$tmp"; return 1; }
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ""|\#*) continue ;;
        esac
        target="$(printf '%s\n' "$line" | awk -F'|' 'NR==1 { gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1; exit }')"
        case "$target" in
            my/whitelist.txt|my/greylist.txt|my/blacklist.txt|my/hosts.txt) ;;
            my/*)
                echo "❌ sync.conf 含未允许的 my 目标：$target" >&2
                rm -f "$tmp"
                return 1
                ;;
            *) continue ;;
        esac
        found="$found $target"
        if grep -Eq "^[[:space:]]*${target}[[:space:]]*\\|" "$tmp"; then
            continue
        fi
        printf '%s\n' "$line" >> "$tmp"
    done < "$upstream"
    for required in "${required_names[@]}"; do
        case " $found " in
            *" $required "*) ;;
            *)
                echo "❌ 上游 sync.conf 缺少 $required" >&2
                rm -f "$tmp"
                return 1
                ;;
        esac
    done
    if cmp -s "$dest" "$tmp"; then
        rm -f "$tmp"
        return 0
    fi
    cat "$tmp" > "$dest" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

mosdns_update_cron_scripts() {
    local dir="$1" stage file merged base name
    local -a files=(fetch.sh my-mode.sh sync-target.sh sync-rules.sh sync-my.sh sync-candidates.sh promote-candidates.sh reload-if-needed.sh crontab.conf)
    [ -d "$dir/cron" ] && [ -f "$dir/cron/sync.conf" ] || return 1
    stage="$(mktemp -d "$(dirname "$dir")/.mosdns-cron.XXXXXX")" || return 1
    base="${MOSDNS_CRON_RAW_BASE%/}"
    for file in "${files[@]}" sync.conf; do
        if ! mosdns_http_get "$base/$file" "$stage/$file"; then
            echo "❌ 下载 cron 文件失败：$file" >&2
            rm -rf "$stage"
            return 1
        fi
    done
    for file in fetch.sh my-mode.sh sync-target.sh sync-rules.sh sync-my.sh sync-candidates.sh promote-candidates.sh reload-if-needed.sh; do
        if ! sh -n "$stage/$file"; then
            echo "❌ cron 脚本语法检查失败：$file" >&2
            rm -rf "$stage"
            return 1
        fi
    done
    if ! grep -Fq 'sync-my.sh' "$stage/crontab.conf" \
        || ! grep -Fq 'reload-if-needed.sh rules' "$stage/crontab.conf" \
        || ! grep -Fq 'reload-if-needed.sh my' "$stage/crontab.conf" \
        || ! grep -Fq '0 1 * * *' "$stage/crontab.conf" \
        || ! grep -Fq '10 1 * * *' "$stage/crontab.conf"; then
        echo "❌ 下载的 crontab 缺少私人规则同步计划" >&2
        rm -rf "$stage"
        return 1
    fi
    cp "$dir/cron/sync.conf" "$stage/local-sync.conf" || { rm -rf "$stage"; return 1; }
    if ! mosdns_merge_sync_conf "$stage/local-sync.conf" "$stage/sync.conf"; then
        rm -rf "$stage"
        return 1
    fi
    for file in "${files[@]}"; do
        cat "$stage/$file" > "$dir/cron/$file" || { rm -rf "$stage"; return 1; }
        case "$file" in
            *.sh) chmod 755 "$dir/cron/$file" ;;
            *) chmod 644 "$dir/cron/$file" ;;
        esac
    done
    cat "$stage/local-sync.conf" > "$dir/cron/sync.conf" || { rm -rf "$stage"; return 1; }
    rm -rf "$stage"
    echo "✅ 已更新 mosdns cron 脚本和计划"
}

mosdns_discover_instances() {
    local id name dir image seen=""
    docker ps --format '{{.ID}} {{.Names}}' | while read -r id name; do
        [ -n "$id" ] || continue
        dir="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id" 2>/dev/null || true)"
        image="$(docker inspect -f '{{.Config.Image}}' "$id" 2>/dev/null || true)"
        [ -n "$dir" ] && [ "$dir" != "<no value>" ] || continue
        [ -f "$dir/cron/cron.env" ] && [ -f "$dir/config.yaml" ] && [ -f "$dir/compose.yaml" ] || continue
        if ! printf '%s\n' "$image" | grep -qi mosdns; then
            grep -qi mosdns "$dir/compose.yaml" || continue
        fi
        case $'\n'"$seen"$'\n' in
            *$'\n'"$dir"$'\n'*) continue ;;
        esac
        seen="${seen:+${seen}$'\n'}${dir}"
        printf '%s\t%s\n' "$dir" "$name"
    done
}

mosdns_load_crontab() {
    local name="$1"
    if ! docker exec "$name" crontab /etc/mosdns/cron/crontab.conf; then
        echo "❌ 未能加载容器 crontab。未重启容器；容器下次由 start.sh 启动时会再加载。" >&2
        return 1
    fi
    echo "✅ 已加载容器 crontab，未重启容器。"
}

mosdns_configure_existing() {
    local list choice dir name
    local -a dirs=() names=()
    list="$(mosdns_discover_instances)" || return 1
    if [ -z "$list" ]; then
        echo "ℹ️ 未发现带 cron.env 的 mosdns 实例。"
        return 0
    fi
    while IFS=$'\t' read -r dir name; do
        [ -n "$dir" ] || continue
        dirs+=("$dir")
        names+=("$name")
        printf '%d）%s\n' "${#dirs[@]}" "$name"
    done <<< "$list"
    echo "0）返回"
    read -r -p "请选择 mosdns 实例: " choice || return 1
    [ -n "$choice" ] && [ "$choice" != "0" ] || return 0
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#dirs[@]}" ]; then
        echo "❌ 无效选择。" >&2
        return 1
    fi
    dir="${dirs[$((choice - 1))]}"
    name="${names[$((choice - 1))]}"
    mosdns_configure_instance "$dir" "$name"
}
