#!/usr/bin/env bash
# Render the ISP placeholder, use a 25 ms ISP fallback, and switch the domestic entry.

mosdns_validate_isp_ipv4() {
    local ip="$1" part
    local -a parts=()
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r -a parts <<< "$ip"
    for part in "${parts[@]}"; do
        [[ "$part" = 0 || "$part" != 0* ]] || return 1
        [ "${#part}" -le 3 ] && [ "$part" -le 255 ] || return 1
    done
    [ "$ip" != 0.0.0.0 ] && [ "$ip" != 255.255.255.255 ]
}

mosdns_validate_isp_ipv6() {
    local ip="$1" left right part count=0 nonzero=0
    local -a parts=()
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    if [[ "$ip" == *::* ]]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        [[ "$right" != *::* ]] || return 1
        [[ "$left" != :* && "$left" != *: ]] || return 1
        [[ "$right" != :* && "$right" != *: ]] || return 1
        if [ -n "$left" ]; then
            IFS=: read -r -a parts <<< "$left"
            for part in "${parts[@]}"; do
                [[ "$part" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                [[ "$part" =~ ^0+$ ]] || nonzero=1
                count=$((count + 1))
            done
        fi
        if [ -n "$right" ]; then
            IFS=: read -r -a parts <<< "$right"
            for part in "${parts[@]}"; do
                [[ "$part" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                [[ "$part" =~ ^0+$ ]] || nonzero=1
                count=$((count + 1))
            done
        fi
        [ "$count" -le 7 ] && [ "$nonzero" -eq 1 ]
    else
        [[ "$ip" != :* && "$ip" != *: ]] || return 1
        IFS=: read -r -a parts <<< "$ip"
        [ "${#parts[@]}" -eq 8 ] || return 1
        for part in "${parts[@]}"; do
            [[ "$part" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
            [[ "$part" =~ ^0+$ ]] || nonzero=1
        done
        [ "$nonzero" -eq 1 ]
    fi
}

mosdns_validate_isp_ip() {
    local ip="$1"
    if mosdns_validate_isp_ipv4 "$ip"; then
        [ "$ip" != 192.0.2.1 ]
        return
    fi
    mosdns_validate_isp_ipv6 "$ip"
}

mosdns_add_isp_upstream() {
    local dir="$1" ip tmp_dns tmp_config
    shift
    [ "$#" -gt 0 ] || return 1
    for ip in "$@"; do
        mosdns_validate_isp_ip "$ip" || {
            echo "❌ 无效或未替换的运营商 DNS：$ip" >&2; return 1;
        }
    done
    [ -f "$dir/dns.yaml" ] && [ -f "$dir/config.yaml" ] || return 1
    tmp_dns="$(mktemp "$dir/.isp-dns.XXXXXX")" || return 1
    tmp_config="$(mktemp "$dir/.isp-config.XXXXXX")" || { rm -f "$tmp_dns"; return 1; }
    # Only replace the placeholder inside isp; never rewrite other upstreams.
    if ! awk -v ips="$*" '
        /^  - tag:/ { in_isp=($3 == "isp") }
        in_isp && $0 == "        - addr: \"udp://192.0.2.1:53\"" {
            found++; n=split(ips, a, " ");
            for (i=1; i<=n; i++) {
                if (index(a[i], ":") > 0) print "        - addr: \"udp://[" a[i] "]:53\"";
                else print "        - addr: \"udp://" a[i] ":53\"";
            }
            next
        }
        { print }
        END { if (found != 1) exit 1 }
    ' "$dir/dns.yaml" > "$tmp_dns" || ! awk '
        /^  - tag:/ {
            direct=($3 == "forward_direct_group")
            isp_group=($3 == "forward_isp_direct_group")
        }
        isp_group && $1 == "threshold:" {
            if ($2 !~ /^[0-9]+$/) exit 1
            threshold_found++
            sub(/threshold:[ \t]*[0-9]+/, "threshold: 25")
        }
        direct && $0 == "      - exec: $forward_public_direct_group" {
            found++; sub(/forward_public_direct_group/, "forward_isp_direct_group")
        }
        { print }
        END { if (found != 1 || threshold_found != 1) exit 1 }
    ' "$dir/config.yaml" > "$tmp_config"; then
        rm -f "$tmp_dns" "$tmp_config"
        echo "❌ 模板占位或国内入口缺失/重复，取消修改" >&2
        return 1
    fi
    local bak_dns bak_config status=0
    bak_dns="$(mktemp "$dir/.isp-dns-bak.XXXXXX")" || { rm -f "$tmp_dns" "$tmp_config"; return 1; }
    bak_config="$(mktemp "$dir/.isp-config-bak.XXXXXX")" || { rm -f "$tmp_dns" "$tmp_config" "$bak_dns"; return 1; }
    if ! cp -p "$dir/dns.yaml" "$bak_dns" || ! cp -p "$dir/config.yaml" "$bak_config"; then
        rm -f "$tmp_dns" "$tmp_config" "$bak_dns" "$bak_config"
        echo "❌ 无法备份原配置文件，取消修改" >&2
        return 1
    fi

    if ! cat "$tmp_dns" > "$dir/dns.yaml"; then
        cat "$bak_dns" > "$dir/dns.yaml" 2>/dev/null || cp -p "$bak_dns" "$dir/dns.yaml" 2>/dev/null || true
        status=1
    elif ! cat "$tmp_config" > "$dir/config.yaml"; then
        cat "$bak_dns" > "$dir/dns.yaml" 2>/dev/null || cp -p "$bak_dns" "$dir/dns.yaml" 2>/dev/null || true
        cat "$bak_config" > "$dir/config.yaml" 2>/dev/null || true
        status=1
    fi
    rm -f "$tmp_dns" "$tmp_config" "$bak_dns" "$bak_config"
    return "$status"
}
