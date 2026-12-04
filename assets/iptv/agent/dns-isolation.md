# IPTV 接口 DNS 隔离

只改安装程序拥有的 IPTV 专用连接。不根据 VLAN 父子关系猜测物理父口用途。整条 IPTV 链路不提交 DNS，不等于关闭父口家庭网络的 DNS。未授权不改 NetworkManager。

## 安装要求

读取现有连接的 `ipv4.method`、`ipv6.method`、静态 DNS 和自动 DNS 属性。对安装程序管理的 IPTV 连接显式设置：

- `ipv4.ignore-auto-dns=yes`
- `ipv6.ignore-auto-dns=yes`

保留 DHCP 地址、专用路由表、oif 规则和原有 `ipv6.method=disabled`。即使当前 IPv6 已禁用，仍写用户要求的双栈忽略策略；不要为了写该属性而启用 IPv6。双栈 disabled 的组播连接本身不提交 DNS，但显式属性仍须与安装要求一致。用 nmcli 接受结果和读回值验证。

已有实例若跳过新装配置，两条路径必须复用同一段可重复执行的设置，不能只改新装默认再用手工命令代替。复用现有实例归属校验，不另建迁移框架，不重建 VLAN。

- 解析 `.env` 状态文件必须用纯文本 `KEY=VALUE` 白名单逐行读取并拒绝符号链接，严禁使用 `. "$state"` 或 `source`，防止状态文件内容触发 shell 命令执行。
- 仅当实例具备有效的受管 `.env`（`MANAGED_BY` 匹配）时才执行 DNS 策略同步；缺失 `.env` 或非托管实例不得调用 `nmcli`，也不得阻断进入服务参数设置。
- 修改 `assets/iptv/rtp2httpd.sh` 后，同时运行 `tests/test_iptv_profile_deletion.py` 与 `tests/test_rtp2httpd_rtsp.py`（或全量 `python3 -m unittest discover -s tests`），因为两组测试共用 `rtp2httpd_settings` 入口且对 `nmcli` 和状态文件解析有相反约束。验收必须跑修改后的入口。

## 读回

`nmcli -g` 多字段在 NetworkManager 1.42.4 上逐字段换行，不能假设逗号分隔。测试替身要覆盖实机格式。

同一时间点核对：接口 DNS 来源、活动连接属性、NetworkManager 汇总、最终 resolv.conf、容器解析配置。DHCP 租约里仍有运营商 DNS 不代表正在使用。resolvconf 可能只输出前三条，不能把生成阶段截断说成 glibc 读取时忽略。宿主结果不能推断 Docker 上游已同步。IPv4 与 IPv6 分开核对。

清点运行容器 DNS 时，从宿主读 Docker inspect 的 `ResolvConfPath` 指向的文件，避免容器没有 cat。区分 `127.0.0.11` 与上游记录，成功数加失败数应等于运行容器数。
