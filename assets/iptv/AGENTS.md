# IPTV CLI

仓库根目录的 `AGENTS.md` 管安装器和版本号。改 `assets/iptv/` 时以本文件为准。下面是需求契约，不代表已经实现；改前对照代码和测试。未获当次授权不改现场配置、不登录运营商、不改网络、不提交。版本是否递增按仓库根目录规则判断，不因新增播放器适配参考而机械递增。

## 参数与入口

- CLI 与持久键同名：`userid`、`sn`、`mac`、`multicast`、`fcc`、`authurl`、`rtp2http`、`live`、`replay`、`seek`、`epg`。拒绝 `userinfo`、`SN`、`MAC`、`multicast_interface`、`fcc_interface`、`auth`、`allowed_origins` 及旧名别名；防止解析器把大写转成小写后仍接受旧名。运营商协议字段不改名。现场迁移须另有部署授权。
- `authurl`：空格分隔的完整地址串。第一个是登录入口，全部参与跳转许可。保留已核实内置信任地址，合并配置不放宽校验。测试入口选择、允许/拒绝跳转、有序去重、保存后字段一致。
- 统一 `config=tel`，相对脚本目录。不要重新引入 `--config-dir`、`--output-dir`、`--output-name`、`--stdin`，也不要两步 configure 再 run。不存在则新建，存在则只更新传入字段并保留未传字段，验证后保存并按该入口继续。
- `python3 iptv.py run config=tel`：刷新授权与频道并生成列表；始终取完整目录，无 directory_metadata 开关。不自动更新节目单。
- `python3 iptv.py epg config=tel`：唯一节目单刷新。先读同目录 `session.json`；门户能列频道则不登录，失效才重登。重登得到的新 channelArray 不写入 `catchup.json`，不覆盖已存回看地址。会话只存门户 host、referer、cookie，权限 0600；不复制 UserID/SN/MAC，不打印 cookie。
- `python3 iptv.py config=tel`：只离线生成，可加 output。`python3 iptv.py resolution config=tel`：重测当前全部唯一直播。离线生成和 epg 不探测。
- output 以 `.m3u` 结尾视为文件，否则视为目录（缺失则创建），目录目标追加 `<配置目录名>.m3u`；相对 output 按调用 cwd。同名 M3U 直接覆盖，配置与源数据仍受覆盖保护。远程示例用绝对 output。导出目录失败只跳过额外导出，主 playlist 照常，提示「新建目录失败，未导出播放列表。原播放列表在：<路径>」。成功提示「本次生成的播放列表在：<路径>」。
- `epg=URL` 是第三方 EPG，与裸命令 `epg` 不同。未配置外部链接时用已有 `epg.xml`，头写相对 `x-tvg-url="epg.xml"`；两者都没有则 `#EXTM3U`。只接受 http(s)，拒绝 `file://`。省略参数不清空已存外部链接。导出到其他目录时复制一份 `epg.xml`。获取失败保留上次 epg、channel、catchup 和 playlist。不安排 cron。

## 数据身份

- 运行数据：`config.json`、`session.json`、`catchup.json`、`channel.json`。生成物：`epg.xml`、`playlist.m3u`。分辨率另有 `resolution.json`。门户会话不要叫 `portal-session.json`。目录文件用单数 `channel.json`。
- `catchup.json` 是完整认证频道数组，含 `ChannelURL`、`TimeShiftURL`（含 AuthInfo）和 FCC。`UserChannelID` 对门户 `mixNo` 取显示名；`ChannelID` 用于节目单和 `tvg-id`，不是显示名。获取阶段不去重、不删未知频道、不补名称、不按分辨率裁减。
- XMLTV channel id 与 `tvg-id` 都用原始 `ChannelID`。mixNo 对不上就跳过该频道。节目时间是门户毫秒，写成 `+0800`。默认范围：过去 7 天、未来 3 天、offset 0、limit 2000。不逐节目请求回放地址。
- 列表比较以直播 URL 中的完整组播 IP:port 为键，保留重复端点次数。名称、分组、代理前缀、FCC 只作字段差异，不判缺失。
- 频道屏蔽只发生在生成层。`resolution.json` 只存事实：键为 ChannelID 加完整直播 URL 指纹，不存 URL、AuthInfo 或排除结论。`run` 只探测新增、地址变化或无记录的源。缺 ffprobe 时用 ffmpeg；都没有则记 unavailable，不安装。

## 文档

README 按操作分列：下载、首次/改参、刷新频道与回看、离线生成、更新节目单、查看/重测分辨率。output 规则只放参数表。`live` 与 `replay` 分行。身份示例用 YOUR_USER_ID、YOUR_BOX_SN、YOUR_BOX_MAC。接口标签：「组播接口（直播）」「FCC 接口（快速换台）」「RTSP 接口（回放）」。示例配置只链 `assets/iptv/tel/config.json`，不在 README 写脱敏步骤。内部探测策略不堆进 README。

## 现场检查与分享

现场审查先区分网络接入、应用登录、转流和列表服务；用实际配置与调用链确认 MAC 的用途，不把配置了机顶盒 MAC 等同于克隆网卡 MAC。只读检查不触发登录、刷新或重启，结论区分已配置、已运行与服务端已验证；具体步骤见运营商接口参考。

分享播放列表时仅执行用户指定的删字段与地址替换，保留原文件；删除回看属性不能自动视为去除全部鉴权信息。核验频道、顺序、字段残留、源文件和交付副本的一致性，具体步骤见命名、分组与脱敏参考。

## 按场景读取

- [直播检测与筛选](agent/live-probing-and-filtering.md)
- [命名、分组与脱敏](agent/playlist-naming.md)
- [运营商接口与授权](agent/operator-auth-and-epg.md)
- [DIYP 服务](agent/diyp-service.md)
- [发布列表与合并](agent/diyp-merged-playlists.md)
- [DNS 隔离](agent/dns-isolation.md)

## 秘密与边界

不把 AuthInfo、cookie、身份或完整带鉴权 URL 写入聊天、日志或结果文件。比较授权只报数量。解码要求见运营商参考，不凭长度断言算法或有效期。代码推送、缓存、playlist、发布 raw 是不同状态。用户要求暂不提交时，测试通过也不 commit 或 push。
