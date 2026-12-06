# 回看 TVOD 桥

`tvod.py` 是按节目回看的 HLS 适配参考。能直接使用 `catchup-source` 的播放器（例如 DIYP）不需要它；只认 HLS 的播放器用它把运营商的整档回看切成按时间段的清单。

## 本地运行

需要 Python 3.9+，无需安装第三方 Python 包。先用 `iptv.py` 生成配置目录，再在脚本目录启动：

```sh
cd yehbp/assets/iptv
python3 tvod.py config=tel
```

`config=tel` 与 `iptv.py` 相同，相对路径以脚本目录为基准。默认监听 `0.0.0.0:5169`，`--host`、`--port` 可省略。启动后保持终端开启，按 `Ctrl+C` 停止服务。

可选参数：

| 参数 | 默认 | 作用 |
|---|---|---|
| `--playlist` | 配置目录里的 `playlist.m3u` | 源列表，只读，不会被改写 |
| `--public-base` | 按请求 Host 生成 | 对外固定地址，前面有反向代理或路径前缀时填写；Host 不合法时回落到 `http://127.0.0.1:<port>` |
| `--allow-media` | 空 | 可重复，追加允许访问的上游媒体网段，例如 `--allow-media 203.0.113.0/24`（文档示例网段） |

配置目录里另可放可选的 `tvod-bridge.json`，命令行参数优先于文件：

```json
{
  "bind": "0.0.0.0",
  "port": 5169,
  "public_base": "http://203.0.113.10:5169",
  "playlist": "playlist.m3u",
  "media_allowlist": ["203.0.113.0/24"]
}
```

它只读同目录已有的 `config.json`、`session.json`、`catchup.json`、`channel.json` 和 `playlist.m3u`。`interface`、`rtp2http`、`live`、`replay`、`seek` 来自 `config.json`，不读身份字段用于播放。

`media_allowlist` 为空时拒绝全部上游媒体请求，并在启动和请求日志里说明是失败关闭；确认运营商回看媒体所在网段后再填，不要写 `0.0.0.0/0`。

## 接口

在运行机器的浏览器中打开 `http://127.0.0.1:5169/playlist.m3u` 可查看改写后的列表。

- `/playlist.m3u`：读取源列表，把 `catchup-source` 改写为 `…/c/<频道>/catchup.m3u8?playseek=<模板>`。只改以 `replay`（默认 `/rtsp/`）开头的回看地址，或已经指向本服务的地址；其他地址保持原样。
- `/c/<频道>/catchup.m3u8?playseek=14位-14位`：按请求时段生成 HLS 清单。分片用相对地址，清单里的 `EXT-X-TARGETDURATION` 按实际分片长度计算。
- `/s/<标识>/<序号>.ts`：转发分片，保留 Range 请求的 200/206 和 416（带 `Content-Range`）。
- `/healthz`：会话状态、频道数、缓存条数和允许网段数。

频道按门户节目单里覆盖请求时段的节目选择。只截到上一档片尾的请求通常是收尾垫片，会改选真正覆盖该时段的节目。整档节目仍在播出、拿不到回看地址时，退回 rtp2httpd 的 RTSP 回看（302）。

## 访问与缓存

只接受私网、回环、链路本地和 `100.64.0.0/10`（RFC 6598）客户端，其他地址返回 403。回看地址改写来自 `config.json` 的 `rtp2http` 与 `replay`，不写死主机；上游媒体还要落在允许网段内，跳转的每一跳都重新检查。

节目单按频道和自然日缓存，整天有效；查不到时同一天只再取一次，冷却 120 秒。回看清单按节目缓存：已结束保留 6 小时，仍在播保留 2 小时。`tvod-cache.json` 为 0600 原子写，最多保留 96 条，启动时只载入仍在有效期内、且分片仍落在允许网段的记录。门户会话失效后重登一次并重试一次。

## 限制

只转发不转码。节目单、回看地址和时段上限都来自运营商，鉴权与有效期规则照旧。本脚本不刷新 `iptv.py` 的数据，也不修改 `playlist.m3u`。
