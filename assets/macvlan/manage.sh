#!/bin/bash
# YehBP macvlan 网络与 bridge 管理模块（由 install.sh 按需加载）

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

    mkdir -p /etc/init.d /etc/hotplug.d/iface
    download_yehbp_asset "assets/openwrt/macvlan-bridge.init" "$init_script" || return 1
    download_yehbp_asset "assets/openwrt/99-macvlan-bridge" "$hotplug_script" || return 1
    chmod 0755 "$init_script" "$hotplug_script"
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
