#!/usr/bin/env python3
"""按节目回看的 TVOD HLS 桥，读取 iptv.py 的配置目录。

运营商回看地址通常只给出整档节目，播放器需要的却是按时间段取片的 HLS。
本脚本把配置目录里的运营商会话、节目单和回看地址转换成标准 HLS，并把
运营商会话与媒体流量继续绑在 config.json 指定的接口上。

  /playlist.m3u                          源列表，回看地址改写为本服务的入口
  /c/<mix>/catchup.m3u8?playseek=A-B     某频道的 HLS 清单
  /s/<key>/<n>.ts                        清单里的分片
  /healthz                               运行状态

配置来自 config.json（interface、rtp2http、live、replay、seek）和可选的
tvod-bridge.json（bind、port、public_base、playlist、media_allowlist）。
media_allowlist 为空时拒绝一切上游媒体请求，失败关闭。

所有上游 HTTP 都使用接口绑定的普通 socket 加超时，不使用信号定时器；
状态锁内不做网络 I/O；日志与错误文本只保留脱敏后的内容。
"""

import argparse
import datetime as dt
import hashlib
import html
import http.client as http_client
import importlib
import io
import ipaddress
import json
import math
import os
import random
import re
import socket
import ssl
import sys
import threading
import time
import urllib.parse as up
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DEFAULT_HOST = '0.0.0.0'
DEFAULT_PORT = 5169
DEFAULT_REPLAY = '/rtsp/'
SEEK_TEMPLATE = '${(b)yyyyMMddHHmmss}-${(e)yyyyMMddHHmmss}'
CONFIG_NAME = re.compile(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$')
HOST_VALUE = re.compile(r'^(?:[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?|\[[0-9A-Fa-f:.]{2,45}\])'
                        r'(?::\d{1,5})?$')
CATCHUP_SOURCE = re.compile(r'catchup-source="([^"]+)"')
BRIDGE_CATCHUP = re.compile(r'/c/(\d+)/catchup\.m3u8$')
PLAYSEEK = re.compile(r'(\d{14})-(\d{14})')
MAC_VALUE = re.compile(r'(?i)\b[0-9a-f]{2}(?::[0-9a-f]{2}){5}\b')
URL_VALUE = re.compile(r'[A-Za-z][A-Za-z0-9+.-]*://\S+')
SECRET_PAIR = re.compile(r'(?i)\b(AuthInfo|UserID|SN|MAC|token|authenticator|playseek)=([^&\s]+)')

SESSION_TTL = 3000            # 50 分钟
SESSION_WARM_MIN = 45 * 60
SESSION_WARM_JITTER = 10 * 60
SESSION_WARM_DELAY = 30
PROGRAM_MISS_COOLDOWN = 120
VOD_TTL_MAX = 6 * 3600
VOD_TTL_LIVE = 2 * 3600
VOD_CACHE_KEEP = 96
MAX_MANIFEST = 6 * 1024 * 1024
MAX_SEGMENT = 64 * 1024 * 1024
SEGMENT_RELATIVE = '../../s/'
TZ_CST = dt.timezone(dt.timedelta(hours=8))

_state_lock = threading.RLock()
_refresh_lock = threading.Lock()
_cache_write_lock = threading.Lock()
_log_lock = threading.Lock()
_runtime = None
_iptv_module = None
_stop = threading.Event()


def log(message):
    text = sanitise(message)
    with _log_lock:
        stamp = dt.datetime.now(TZ_CST).strftime('%F %T')
        print(f'TVOD {stamp} {text}', flush=True)


def ensure_tz(moment):
    if moment.tzinfo is None:
        return moment.replace(tzinfo=TZ_CST)
    return moment.astimezone(TZ_CST)


def sanitise(value):
    """只保留可读的错误类别，去掉地址、身份与时间参数。"""
    text = str(value)
    text = URL_VALUE.sub('<url>', text)
    text = SECRET_PAIR.sub(r'\1=<redacted>', text)
    text = MAC_VALUE.sub('<mac>', text)
    return text[:180]


def atomic_json(path, value, mode=0o600):
    path = Path(path)
    data = (json.dumps(value, ensure_ascii=False, separators=(',', ':')) + '\n').encode('utf-8')
    name = path.with_name(f'.{path.name}.{os.getpid()}.{threading.get_ident()}.tmp')
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    except BaseException:
        try:
            os.unlink(name)
        except OSError:
            pass
        raise


def load_json(path):
    with open(path, encoding='utf-8') as stream:
        return json.load(stream)


# ---------------------------------------------------------------------------
# 运行期配置：导入模块时不读配置目录，只有 configure()/main() 才初始化

class Runtime:
    """一次运行所需的全部配置与路径；模块导入时不存在。"""

    __slots__ = ('name', 'directory', 'config', 'bridge', 'iptv', 'interface',
                 'rtp2http', 'live', 'replay', 'seek', 'playlist', 'host', 'port',
                 'public_base', 'media_nets', 'catchup_path', 'channel_path',
                 'session_path', 'cache_path', 'portal_class', 'session',
                 'programs', 'vods', 'm3u_map', 'm3u_mtime', 'catchup_map',
                 'catchup_mtime', 'channel_index', 'channel_mtime', 'started')

    def __init__(self, **values):
        for key in self.__slots__:
            setattr(self, key, values.get(key))
        self.portal_class = None
        self.session = None
        self.programs = {}
        self.vods = {}
        self.m3u_map = None
        self.m3u_mtime = 0
        self.catchup_map = None
        self.catchup_mtime = 0
        self.channel_index = None
        self.channel_mtime = 0
        self.started = time.monotonic()

    @property
    def default_base(self):
        return self.public_base or f'http://127.0.0.1:{self.port}'


def import_iptv():
    global _iptv_module
    if _iptv_module is not None:
        return _iptv_module
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    _iptv_module = importlib.import_module('iptv')
    return _iptv_module


def runtime():
    if _runtime is None:
        raise RuntimeError('bridge is not configured yet')
    return _runtime


def parse_networks(values):
    nets = []
    for value in values or ():
        try:
            net = ipaddress.ip_network(str(value).strip(), strict=False)
        except ValueError:
            log('ignored invalid media allowlist entry')
            continue
        if net not in nets:
            nets.append(net)
    return nets


def normalize_path(value, default):
    text = (value or '').strip() or default
    if not text.startswith('/'):
        text = '/' + text
    if not text.endswith('/'):
        text = text + '/'
    return text


def valid_public_base(value):
    text = str(value).strip()
    if not text or any(ch in text for ch in ' \t\r\n"'):
        return ''
    parsed = up.urlsplit(text)
    if parsed.scheme not in ('http', 'https') or not parsed.hostname:
        raise ValueError('public_base 必须是 http(s) 地址')
    if parsed.query or parsed.fragment:
        raise ValueError('public_base 不接受查询参数或片段')
    return text.rstrip('/')


def configure(name, host=None, port=None, playlist=None, public_base=None,
              allow_media=None, config_dir=None):
    """读取配置目录并初始化运行期状态；不会发起任何网络请求。"""
    global _runtime
    if not name or not CONFIG_NAME.fullmatch(name):
        raise ValueError('config 必须是单个目录名，例如 tel')
    directory = Path(config_dir) if config_dir else Path(__file__).resolve().parent / name
    config_path = directory / 'config.json'
    if not config_path.is_file():
        raise ValueError(f'配置目录缺少 config.json：{directory}（先运行 iptv.py config={name}）')
    iptv_mod = import_iptv()
    config = iptv_mod.load(config_path)

    bridge = {}
    bridge_path = directory / 'tvod-bridge.json'
    if bridge_path.is_file():
        loaded = load_json(bridge_path)
        if not isinstance(loaded, dict):
            raise ValueError('tvod-bridge.json 必须是 JSON 对象')
        bridge = loaded

    raw_host = host if host is not None else bridge.get('bind')
    if raw_host is None or (host is None and raw_host == ''):
        chosen_host = DEFAULT_HOST
    else:
        chosen_host = str(raw_host).strip()
    if not chosen_host:
        raise ValueError('监听地址不能为空')
    raw_port = port if port is not None else bridge.get('port')
    if raw_port is None or (port is None and raw_port == ''):
        chosen_port = DEFAULT_PORT
    else:
        if isinstance(raw_port, bool):
            raise ValueError('端口必须是整数')
        try:
            chosen_port = int(raw_port)
        except (TypeError, ValueError):
            raise ValueError('端口必须是整数') from None
    if not 0 < chosen_port < 65536:
        raise ValueError('端口必须在 1-65535 之间')

    base = public_base if public_base is not None else (bridge.get('public_base') or '')
    base = valid_public_base(base) if base else ''

    source = playlist if playlist is not None else (bridge.get('playlist') or '')
    if source:
        source_path = Path(source).expanduser()
        if not source_path.is_absolute():
            source_path = directory / source_path
    else:
        source_path = directory / 'playlist.m3u'

    entries = []
    for key in ('media_allowlist', 'media_cidrs'):
        value = bridge.get(key)
        if value:
            entries.extend(value if isinstance(value, (list, tuple)) else [value])
    entries.extend(allow_media or [])

    values = dict(
        name=name, directory=directory, config=config, bridge=bridge, iptv=iptv_mod,
        interface=str(config['interface']),
        rtp2http=str(config['rtp2http']).rstrip('/'),
        live=normalize_path(config.get('live'), '/rtp/'),
        replay=normalize_path(config.get('replay'), DEFAULT_REPLAY),
        seek=str(config.get('seek') or SEEK_TEMPLATE),
        playlist=source_path, host=chosen_host, port=chosen_port,
        public_base=base, media_nets=parse_networks(entries),
        catchup_path=directory / 'catchup.json',
        channel_path=directory / 'channel.json',
        session_path=directory / 'session.json',
        cache_path=directory / 'tvod-cache.json')
    with _state_lock:
        _runtime = Runtime(**values)
    if not values['media_nets']:
        log('media allowlist is empty: upstream media requests are refused (fail closed); '
            'set media_allowlist in tvod-bridge.json or pass --allow-media')
    return _runtime


# ---------------------------------------------------------------------------
# 门户 HTTP：同样使用接口绑定 socket，但去掉信号定时器以便在多线程中使用

def portal_http_class():
    rt = runtime()
    with _state_lock:
        if rt.portal_class is not None:
            return rt.portal_class
    iptv_mod = rt.iptv

    class PortalHTTP(iptv_mod.HTTP):
        def request(self, method, url, fields=None, referer=None):
            iptv_mod.trusted(url, self.config)
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise iptv_mod.SafeError('认证总超时')
            headers = {
                'User-Agent': 'webkit;Resolution(PAL,720P,1080P)',
                'Accept-Language': 'zh-CN,en-US;q=0.8',
                'Accept-Charset': 'UTF-8',
                'X-Requested-With': 'com.android.smart.terminal.ctsh.iptv',
                'Accept-Encoding': 'identity',
            }
            if referer:
                headers['Referer'] = referer
            data = None
            if fields is not None:
                data = up.urlencode(fields).encode('utf-8')
                headers['Content-Type'] = 'application/x-www-form-urlencoded'
            request = iptv_mod.request.Request(url, data=data, headers=headers, method=method)
            timeout = max(1.0, min(15.0, remaining))
            try:
                with self.opener.open(request, timeout=timeout) as response:
                    raw = response.read(iptv_mod.MAX_BODY + 1)
                    if len(raw) > iptv_mod.MAX_BODY:
                        raise iptv_mod.SafeError('认证响应过大')
                    encoding = response.headers.get('Content-Encoding', 'identity').lower()
                    if encoding == 'gzip':
                        import gzip
                        with gzip.GzipFile(fileobj=io.BytesIO(raw)) as compressed:
                            raw = compressed.read(iptv_mod.MAX_BODY + 1)
                        if len(raw) > iptv_mod.MAX_BODY:
                            raise iptv_mod.SafeError('认证响应过大')
                    elif encoding not in ('', 'identity'):
                        raise iptv_mod.SafeError('认证响应压缩不支持')
                    charset = response.headers.get_content_charset() or 'utf-8'
                    if charset.lower() not in ('utf-8', 'gbk', 'gb2312', 'gb18030'):
                        raise iptv_mod.SafeError('认证响应编码不支持')
                    return raw.decode(charset, errors='strict'), response.geturl()
            except iptv_mod.SafeError:
                raise
            except Exception:
                raise iptv_mod.SafeError('认证请求失败（网络、超时或响应无效）') from None

    with _state_lock:
        rt.portal_class = PortalHTTP
        return rt.portal_class


def new_portal_http(deadline=180):
    rt = runtime()
    client = portal_http_class()(rt.config)
    client.deadline = time.monotonic() + deadline
    return client


# ---------------------------------------------------------------------------
# 上游媒体 HTTP：原始 socket，绑定接口，自行处理跳转

class BoundConnection:
    """为一个 http.client 连接创建绑定指定网卡的新 socket。"""

    @staticmethod
    def factory(interface, timeout, *, use_tls=False, resolved_ips=None):
        def build(host, port, **kwargs):
            class Conn(http_client.HTTPConnection):
                def connect(self):
                    if resolved_ips is not None:
                        targets = []
                        for raw_ip in resolved_ips:
                            ip_obj = (raw_ip if isinstance(raw_ip, (ipaddress.IPv4Address, ipaddress.IPv6Address))
                                      else ipaddress.ip_address(str(raw_ip)))
                            if ip_obj.version == 4:
                                targets.append((socket.AF_INET, (str(ip_obj), self.port)))
                            else:
                                targets.append((socket.AF_INET6, (str(ip_obj), self.port, 0, 0)))
                        if not targets:
                            raise PermissionError('no allowed media address')
                    else:
                        try:
                            infos = socket.getaddrinfo(self.host, self.port,
                                                       socket.AF_UNSPEC, socket.SOCK_STREAM)
                        except socket.gaierror:
                            raise PermissionError('media host resolve failed') from None
                        targets = [(family, address)
                                   for family, _type, _proto, _canon, address in infos]
                    last = None
                    for family, address in targets:
                        sock = socket.socket(family, socket.SOCK_STREAM)
                        sock.settimeout(self.timeout)
                        try:
                            if interface:
                                sock.setsockopt(socket.SOL_SOCKET, 25,
                                                interface.encode('ascii') + b'\0')
                            sock.connect(address)
                            self.sock = sock
                            return
                        except OSError as exc:
                            last = exc
                            sock.close()
                    raise last or OSError('no usable media address')

            class TLS(Conn):
                default_port = 443

                def connect(self):
                    super().connect()
                    self.sock = ssl.create_default_context().wrap_socket(
                        self.sock, server_hostname=self.host)

            cls = TLS if use_tls else Conn
            kwargs.pop('timeout', None)
            return cls(host, port, timeout=timeout, **kwargs)
        return build


def media_ips(host):
    try:
        return [ipaddress.ip_address(host)]
    except ValueError:
        pass
    infos = socket.getaddrinfo(host, None, socket.AF_UNSPEC, socket.SOCK_STREAM)
    ips = []
    for _family, _type, _proto, _canon, address in infos:
        ip = ipaddress.ip_address(address[0])
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        if ip not in ips:
            ips.append(ip)
    return ips


def resolve_allowed_media(url, nets=None):
    """校验地址是否落在允许列表内；通过时返回解析后的 IP 列表，否则返回 None。"""
    parsed = up.urlsplit(url)
    if parsed.scheme not in ('http', 'https') or not parsed.hostname:
        return None
    if parsed.username or parsed.password or parsed.fragment:
        return None
    allowed = runtime().media_nets if nets is None else nets
    if not allowed:
        return None
    try:
        ips = media_ips(parsed.hostname)
    except (socket.gaierror, ValueError, OSError):
        return None
    if not ips:
        return None
    if not all(any(ip in net for net in allowed) for ip in ips):
        return None
    return ips


def media_allowed(url, nets=None):
    """地址必须落在允许列表内；列表为空时一律拒绝。"""
    return resolve_allowed_media(url, nets=nets) is not None


def open_media(url, timeout=20, headers=None):
    """最多跟随 5 次跳转，每一跳都重新检查允许列表并复用已校验 IP 防止 DNS 重绑定。"""
    rt = runtime()
    current = url
    for _hop in range(6):
        if not rt.media_nets:
            raise PermissionError('media allowlist is empty (fail closed)')
        allowed_ips = resolve_allowed_media(current)
        if not allowed_ips:
            raise PermissionError('media host outside allowlist')
        parsed = up.urlsplit(current)
        use_tls = parsed.scheme == 'https'
        port = parsed.port or (443 if use_tls else 80)
        build = BoundConnection.factory(
            rt.interface, timeout, use_tls=use_tls, resolved_ips=allowed_ips)
        conn = build(parsed.hostname, port)
        path = parsed.path or '/'
        if parsed.query:
            path += '?' + parsed.query
        request_headers = {
            'User-Agent': 'Mozilla/5.0',
            'Accept': '*/*',
            'Accept-Encoding': 'identity',
            'Connection': 'close',
        }
        if headers:
            request_headers.update(headers)
        conn.request('GET', path, headers=request_headers)
        response = conn.getresponse()
        if response.status in (301, 302, 303, 307, 308):
            location = response.getheader('Location')
            response.read(2048)
            conn.close()
            if not location:
                raise ValueError('redirect without location')
            current = up.urljoin(current, location)
            continue
        return conn, response, current
    raise ValueError('too many redirects')


def fetch_bytes(url, limit=MAX_MANIFEST):
    conn, response, _final = open_media(url, timeout=25)
    try:
        if response.status != 200:
            raise ValueError(f'media status {response.status}')
        data = response.read(limit + 1)
        if len(data) > limit:
            raise ValueError('media response too large')
        return data
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# 门户会话

class Session:
    __slots__ = ('payload', 'host', 'referer', 'index', 'created')

    def __init__(self, payload, host, referer, index):
        self.payload = payload
        self.host = host
        self.referer = referer
        self.index = index
        self.created = time.monotonic()


def channel_index_from(directory):
    index = {}
    for batch in directory.get('categories') or []:
        response = batch.get('response') or {}
        for item in response.get('data') or []:
            if isinstance(item, dict):
                index.setdefault(str(item.get('mixNo')), item)
    return index


def build_session():
    rt = runtime()
    raw_min = rt.bridge.get('min_channels', 1) if isinstance(rt.bridge, dict) else 1
    min_channels = raw_min if isinstance(raw_min, int) and not isinstance(raw_min, bool) and raw_min >= 1 else 1
    # 1) 复用现有工具保存的门户会话。
    try:
        payload = rt.iptv.read_json(str(rt.session_path))
        client = new_portal_http(180)
        host, referer = rt.iptv.restore_portal(rt.config, payload, client)
        directory = rt.iptv.directory_from_portal(client, host, referer)
        index = channel_index_from(directory)
        if len(index) < min_channels:
            raise ValueError('portal directory incomplete')
        session = Session(payload, host, referer, index)
        log(f'session reused channels={len(index)}')
        return session
    except Exception as exc:
        log(f'saved session unusable ({type(exc).__name__})')

    # 2) 重新登录并取门户目录。
    ip = rt.iptv.local_ipv4(rt.interface)
    client = new_portal_http(240)
    context = {}
    rt.iptv.login(rt.config, ip, http=client, context=context)
    directory = rt.iptv.portal_directory(rt.config, context)
    payload = rt.iptv.portal_session_payload(rt.config, context)
    host, referer = rt.iptv.restore_portal(rt.config, payload, context['http'])
    index = channel_index_from(directory)
    if len(index) < min_channels:
        raise ValueError('portal directory incomplete after login')
    session = Session(payload, host, referer, index)
    try:
        with rt.iptv.lock(rt.directory, '.iptv.lock'):
            atomic_json(rt.session_path, payload, 0o600)
    except rt.iptv.SafeError as exc:
        if '正在执行' not in str(exc):
            raise
        log('session save skipped (lock busy)')
    log(f'session created channels={len(index)}')
    return session


def refresh_session(force=False):
    rt = runtime()
    with _state_lock:
        current = rt.session
    if current is not None and not force and time.monotonic() - current.created < SESSION_TTL:
        return current
    with _refresh_lock:
        with _state_lock:
            current = rt.session
        if current is not None and not force and time.monotonic() - current.created < SESSION_TTL:
            return current
        session = build_session()
        with _state_lock:
            rt.session = session
        return session


def get_session():
    rt = runtime()
    with _state_lock:
        current = rt.session
    if current is not None and time.monotonic() - current.created < SESSION_TTL:
        return current
    return refresh_session()


def invalidate_session(session):
    rt = runtime()
    with _state_lock:
        if rt.session is session:
            rt.session = None


def post_ajax(fields, deadline=60):
    rt = runtime()
    last = None
    for attempt in (0, 1):
        session = get_session()
        client = new_portal_http(deadline)
        try:
            rt.iptv.restore_portal(rt.config, session.payload, client)
            response = rt.iptv.post_portal(client, session.host, session.referer, fields)
            if not isinstance(response, dict):
                raise ValueError('portal response is not an object')
            if (str(response.get('status', '1')) not in ('1', '0')
                    and response.get('errCode') not in ('', None, '0', 0)):
                raise ValueError('portal status failure')
            return response
        except Exception as exc:
            last = exc
            invalidate_session(session)
            if attempt == 0:
                log(f'portal ajax failed ({type(exc).__name__}); re-login and retry')
    raise last


# ---------------------------------------------------------------------------
# 频道与回看元数据

def reload_channel_index():
    rt = runtime()
    try:
        info = rt.channel_path.stat()
        mtime = (info.st_mtime_ns, info.st_size)
    except OSError:
        with _state_lock:
            return rt.channel_index or {}
    with _state_lock:
        if rt.channel_index is not None and mtime == rt.channel_mtime:
            return rt.channel_index
    index = channel_index_from(load_json(rt.channel_path))
    with _state_lock:
        rt.channel_index = index
        rt.channel_mtime = mtime
    return index


def reload_catchup_map():
    rt = runtime()
    try:
        info = rt.catchup_path.stat()
        mtime = (info.st_mtime_ns, info.st_size)
    except OSError:
        with _state_lock:
            return rt.catchup_map or {}
    with _state_lock:
        if rt.catchup_map is not None and mtime == rt.catchup_mtime:
            return rt.catchup_map
    rows = load_json(rt.catchup_path)
    mapping = {}
    for row in rows:
        if not isinstance(row, dict):
            continue
        mix = str(row.get('UserChannelID') or '')
        url = row.get('TimeShiftURL')
        if mix and isinstance(url, str) and url.strip().lower() not in ('', 'null'):
            mapping.setdefault(mix, url)
    with _state_lock:
        rt.catchup_map = mapping
        rt.catchup_mtime = mtime
    return mapping


def reload_m3u_map():
    """把回看地址路径末段映射回 [(mix, 直播地址 netloc), ...]。"""
    rt = runtime()
    try:
        catchup_info = rt.catchup_path.stat()
        catchup_stamp = (catchup_info.st_mtime_ns, catchup_info.st_size)
    except OSError:
        with _state_lock:
            return rt.m3u_map or {}
    try:
        channel_info = rt.channel_path.stat()
        channel_stamp = (channel_info.st_mtime_ns, channel_info.st_size)
    except OSError:
        channel_stamp = None
    mtime = (catchup_stamp, channel_stamp)
    with _state_lock:
        if rt.m3u_map is not None and mtime == rt.m3u_mtime:
            return rt.m3u_map
    index = reload_channel_index()
    rows = load_json(rt.catchup_path)
    mapping = {}
    for row in rows:
        if not isinstance(row, dict):
            continue
        url = row.get('TimeShiftURL')
        if not isinstance(url, str) or url.strip().lower() in ('', 'null'):
            continue
        tail = up.urlsplit(url).path.rstrip('/').split('/')[-1]
        mix = str(row.get('UserChannelID') or '')
        if mix not in index or not tail:
            continue
        mapping.setdefault(tail, []).append(
            (mix, up.urlsplit(row.get('ChannelURL') or '').netloc))
    with _state_lock:
        rt.m3u_map = mapping
        rt.m3u_mtime = mtime
    return mapping


def live_endpoint(url):
    """从直播地址里取出组播 IP:port，例如 /rtp/239.0.0.1:5000?fcc=..."""
    try:
        path = up.urlsplit(url).path
    except ValueError:
        return ''
    match = re.search(r'/([0-9A-Za-z_.\-]+:\d{1,5})(?:/|$)', path)
    return match.group(1) if match else ''


def is_replay_url(url):
    """地址路径以配置的 replay 前缀开头，或本身就是 /rtsp/ 回看地址。"""
    try:
        path = up.urlsplit(url).path
    except ValueError:
        return False
    rt = runtime()
    return path.startswith(rt.replay) or path.startswith(DEFAULT_REPLAY)


def catchup_mix(url, live_url=''):
    """把回看地址映射到频道 mix；匹配不到时返回 None。"""
    if not url or not is_replay_url(url):
        return None
    parsed = up.urlsplit(url)
    tail = parsed.path.rstrip('/').split('/')[-1]
    if not tail:
        return None
    candidates = reload_m3u_map().get(tail) or []
    if len(candidates) == 1:
        return candidates[0][0]
    live_net = up.urlsplit(live_url).netloc if live_url else ''
    endpoint = live_endpoint(live_url) if live_url else ''
    for mix, channel_netloc in candidates:
        if live_url and re.search(rf'/PLTV/{re.escape(mix)}/', live_url):
            return mix
        if endpoint and channel_netloc and endpoint == channel_netloc:
            return mix
        if live_net and live_net == channel_netloc:
            return mix
    return None


# ---------------------------------------------------------------------------
# 节目单与 TVOD

def local_midnight(day):
    return dt.datetime.combine(day, dt.time.min, tzinfo=TZ_CST)


def fetch_program_rows(mix, day):
    index = reload_channel_index()
    item = index.get(mix)
    if not item:
        raise LookupError('channel not in portal directory')
    start = local_midnight(day) - dt.timedelta(hours=2)
    end = local_midnight(day) + dt.timedelta(days=1, hours=2)
    response = post_ajax({
        'action': 'getChannelProg',
        'code': str(item.get('code')),
        'channelID': str(item.get('ID')),
        'startTime': str(int(start.timestamp() * 1000)),
        'endTime': str(int(end.timestamp() * 1000)),
        'offset': '0',
        'limit': '2000',
    }, deadline=60)
    rows = response.get('data')
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise ValueError('program response invalid')
    return rows


def program_rows(mix, day, force=False):
    rt = runtime()
    key = (mix, day.isoformat())
    now = time.monotonic()
    with _state_lock:
        record = rt.programs.get(key)
        if record and not force and record['expires'] > now:
            return record
    rows = fetch_program_rows(mix, day)
    wall = time.time()
    day_end = local_midnight(day) + dt.timedelta(days=1, hours=6)
    ttl = max(900.0, day_end.timestamp() - wall)
    record = {'expires': now + ttl, 'rows': rows, 'cooldown': 0.0}
    with _state_lock:
        rt.programs[key] = record
    log(f'EPG cached mix={mix} day={day.isoformat()} rows={len(rows)}')
    return record


# 只截到上一档节目片尾的请求通常是收尾垫片，优先匹配真正覆盖请求时段的节目。
TAIL_SLACK_MS = 90_000


def find_program(mix, begin, end):
    rt = runtime()
    begin = ensure_tz(begin)
    end = ensure_tz(end)
    begin_ms = int(begin.timestamp() * 1000)
    end_ms = int(end.timestamp() * 1000)
    day = begin.date()
    record = program_rows(mix, day)
    found = match_program(record['rows'], begin_ms, end_ms)
    if found is None:
        with _state_lock:
            current = rt.programs.get((mix, day.isoformat()))
            cooldown = current['cooldown'] if current else 0.0
        if time.monotonic() >= cooldown:
            record = program_rows(mix, day, force=True)
            with _state_lock:
                rt.programs[(mix, day.isoformat())]['cooldown'] = time.monotonic() + PROGRAM_MISS_COOLDOWN
            found = match_program(record['rows'], begin_ms, end_ms)
    if found is None:
        raise LookupError('no program at requested time')
    return found


def program_bounds(program):
    start = int(program.get('startTime') or 0)
    stop = int(program.get('endTime') or 0)
    if stop <= start:
        raise ValueError('program window invalid')
    return start, stop


def match_program(rows, begin_ms, end_ms):
    parsed = []
    for program in rows:
        try:
            start = int(program.get('startTime') or 0)
            stop = int(program.get('endTime') or 0)
        except (TypeError, ValueError):
            continue
        if not program.get('ID') or stop <= start:
            continue
        overlap = min(stop, end_ms) - max(start, begin_ms)
        if overlap > 0:
            parsed.append((overlap, stop - begin_ms, start, stop, program))
    if not parsed:
        return None
    containing = [item for item in parsed if item[2] <= begin_ms < item[3]]
    if containing:
        _overlap, remaining, _start, _stop, program = max(
            containing, key=lambda item: item[1])
        if remaining > TAIL_SLACK_MS:
            return program
    parsed.sort(key=lambda item: (item[0], item[2]), reverse=True)
    return parsed[0][4]


def parse_manifest(text, base_url, depth=0):
    """返回 [(分片时长, 绝对分片地址)]。"""
    if depth > 2:
        raise ValueError('playlist nesting too deep')
    lines = [line.strip() for line in text.splitlines()]
    if any(line.startswith('#EXT-X-STREAM-INF') for line in lines):
        variant = None
        after = False
        for line in lines:
            if line.startswith('#EXT-X-STREAM-INF'):
                after = True
                continue
            if after and line and not line.startswith('#'):
                variant = up.urljoin(base_url, line)
                break
        if not variant:
            raise ValueError('master playlist without variant')
        return parse_manifest(fetch_bytes(variant).decode('utf-8', 'replace'), variant, depth + 1)

    entries = []
    duration = None
    for line in lines:
        if line.startswith('#EXTINF:'):
            try:
                duration = float(line[8:].split(',', 1)[0])
            except ValueError:
                duration = None
        elif line and not line.startswith('#'):
            if duration is not None and duration > 0:
                media = up.urljoin(base_url, line)
                if not media_allowed(media):
                    raise PermissionError('segment outside allowlist')
                entries.append((duration, media))
            duration = None
    if not entries:
        raise ValueError('playlist has no segments')
    return entries


def make_vod_key(mix, program_id, start_ms):
    return hashlib.sha256(f'{mix}/{program_id}/{start_ms}'.encode()).hexdigest()[:20]


def get_vod(mix, begin, end):
    rt = runtime()
    program = find_program(mix, begin, end)
    program_id = str(program.get('ID'))
    start, stop = program_bounds(program)
    key = make_vod_key(mix, program_id, start)
    now = time.monotonic()
    with _state_lock:
        record = rt.vods.get(key)
        if record and record[0] > now:
            return key, record, program

    index = reload_channel_index()
    item = index.get(mix)
    if not item:
        raise LookupError('channel not in portal directory')
    response = post_ajax({
        'action': 'getTvodPlayUrl',
        'channelID': str(item.get('ID')),
        'playbillID': program_id,
        'startTime': str(start // 1000),
        'endTime': str(stop // 1000),
    }, deadline=60)
    data = response.get('data')
    play_url = ''
    if isinstance(data, dict):
        play_url = html.unescape(str(data.get('playURL') or ''))
    if not play_url:
        raise ValueError('operator returned no TVOD url')

    manifest = fetch_bytes(play_url).decode('utf-8', 'replace')
    entries = parse_manifest(manifest, play_url)
    ended = stop / 1000 < time.time()
    ttl = VOD_TTL_MAX if ended else VOD_TTL_LIVE
    record = (now + ttl, start, stop, entries)
    with _state_lock:
        rt.vods[key] = record
    save_disk_cache()
    log(f'TVOD resolved mix={mix} start={dt.datetime.fromtimestamp(start / 1000, TZ_CST):%H:%M} '
        f'segments={len(entries)} ended={int(ended)}')
    return key, record, program


# ---------------------------------------------------------------------------
# 磁盘缓存：0600 原子写，按到期时间裁剪

def load_disk_cache():
    rt = runtime()
    try:
        raw = load_json(rt.cache_path)
    except FileNotFoundError:
        return
    except Exception as exc:
        log(f'disk cache ignored ({type(exc).__name__})')
        return
    if not isinstance(raw, dict):
        return
    now_wall = time.time()
    now_mono = time.monotonic()
    loaded = 0
    for key, value in raw.items():
        try:
            expiry_wall, start, stop, entries = value
            expiry_wall = float(expiry_wall)
            if expiry_wall <= now_wall:
                continue
            parsed = [(float(duration), str(url)) for duration, url in entries
                      if media_allowed(str(url))]
            if not parsed:
                continue
            with _state_lock:
                rt.vods[key] = (now_mono + (expiry_wall - now_wall), int(start), int(stop), parsed)
            loaded += 1
        except Exception:
            continue
    log(f'disk cache loaded records={loaded}')


def save_disk_cache():
    rt = runtime()
    now_wall = time.time()
    now_mono = time.monotonic()
    with _state_lock:
        items = [(key, value) for key, value in rt.vods.items() if value[0] > now_mono]
    items.sort(key=lambda item: item[1][0], reverse=True)
    items = items[:VOD_CACHE_KEEP]
    payload = {}
    for key, (expiry, start, stop, entries) in items:
        payload[key] = [now_wall + (expiry - now_mono), start, stop,
                        [[duration, url] for duration, url in entries]]
    with _cache_write_lock:
        try:
            atomic_json(rt.cache_path, payload, 0o600)
        except Exception as exc:
            log(f'disk cache save failed ({type(exc).__name__})')


# ---------------------------------------------------------------------------
# 后台维护

def prune():
    rt = runtime()
    now = time.monotonic()
    removed = 0
    with _state_lock:
        for key, record in list(rt.programs.items()):
            if record['expires'] < now - 3600:
                rt.programs.pop(key, None)
                removed += 1
        for key, record in list(rt.vods.items()):
            if record[0] < now:
                rt.vods.pop(key, None)
                removed += 1
        if len(rt.programs) > 400:
            for key in list(rt.programs)[:-400]:
                rt.programs.pop(key, None)
                removed += 1
        if len(rt.vods) > 200:
            for key in list(rt.vods)[:-200]:
                rt.vods.pop(key, None)
                removed += 1
    if removed:
        save_disk_cache()
        log(f'pruned entries={removed}')


def warm_loop():
    if _stop.wait(SESSION_WARM_DELAY):
        return
    while not _stop.is_set():
        try:
            refresh_session(force=True)
        except Exception as exc:
            log(f'session warm failed ({type(exc).__name__})')
        _stop.wait(SESSION_WARM_MIN + random.randint(0, SESSION_WARM_JITTER))


def maintenance_loop():
    while not _stop.is_set():
        if _stop.wait(600):
            break
        try:
            prune()
            reload_channel_index()
            reload_catchup_map()
            reload_m3u_map()
        except Exception as exc:
            log(f'maintenance failed ({type(exc).__name__})')


# ---------------------------------------------------------------------------
# 请求处理

def client_allowed(address):
    """只接受私网、回环、链路本地和 100.64.0.0/10 客户端。"""
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    if ip.is_loopback or ip.is_private or ip.is_link_local:
        return True
    if isinstance(ip, ipaddress.IPv4Address) and ip in ipaddress.ip_network('100.64.0.0/10'):
        return True
    return False


def valid_host_header(value):
    text = (value or '').strip()
    if not text or len(text) > 255 or not HOST_VALUE.fullmatch(text):
        return False
    try:
        parsed = up.urlsplit('//' + text)
        port = parsed.port
    except ValueError:
        return False
    if not parsed.hostname:
        return False
    return port is None or 0 < port < 65536


def request_base(handler, default_base=None, public_base=None):
    """显式配置 public_base 时优先使用；否则 Host 头合法时沿用请求地址，最后回落默认本地地址。"""
    rt = _runtime
    explicit = public_base if public_base is not None else (rt.public_base if rt is not None else '')
    if explicit:
        return explicit.rstrip('/')
    headers = getattr(handler, 'headers', None)
    value = headers.get('Host') if headers is not None else ''
    if valid_host_header(value):
        return 'http://' + value.strip()
    if default_base:
        return default_base.rstrip('/')
    return rt.default_base if rt is not None else f'http://127.0.0.1:{DEFAULT_PORT}'


def rewrite_playlist_lines(lines, base):
    """把运营商回看地址改写为本服务的 /c/<mix>/ 入口。"""
    output = list(lines)
    for pos, line in enumerate(output):
        if not line.startswith('#EXTINF') or 'catchup-source="' not in line:
            continue
        match = CATCHUP_SOURCE.search(line)
        if not match:
            continue
        url = match.group(1)
        own = bridge_catchup_url(url)
        if own is not None:
            path, query = own
            value = base + path + ('?' + query if query else '')
            output[pos] = line[:match.start(1)] + value + line[match.end(1):]
            continue
        if not is_replay_url(url):
            continue
        live = output[pos + 1] if pos + 1 < len(output) else ''
        mix = catchup_mix(url, live)
        if not mix:
            continue
        value = f'{base}/c/{mix}/catchup.m3u8?playseek={runtime().seek}'
        output[pos] = line[:match.start(1)] + value + line[match.end(1):]
    return output


def bridge_catchup_url(url):
    """已经是本服务的回看入口时返回 (path, query)，否则 None。"""
    try:
        parsed = up.urlsplit(url)
    except ValueError:
        return None
    match = BRIDGE_CATCHUP.fullmatch(parsed.path or '')
    if not match:
        return None
    return parsed.path, parsed.query


def fallback_url(mix, begin, end):
    """整档节目仍在播出时退回 rtp2httpd 的 RTSP 回看。"""
    mapping = reload_catchup_map()
    value = mapping.get(mix)
    if not value:
        return None
    parsed = up.urlsplit(value)
    if parsed.scheme.lower() != 'rtsp' or not parsed.hostname:
        return None
    rt = runtime()
    host = f'[{parsed.hostname}]' if ':' in parsed.hostname else parsed.hostname
    url = rt.rtp2http + rt.replay + host + ':' + str(parsed.port or 554) + (parsed.path or '/')
    if parsed.query:
        url += '?' + parsed.query
    begin = ensure_tz(begin)
    end = ensure_tz(end)
    url += ('&' if '?' in url else '?') + 'playseek=' + \
        begin.strftime('%Y%m%d%H%M%S') + '-' + end.strftime('%Y%m%d%H%M%S')
    return url


class Handler(BaseHTTPRequestHandler):
    server_version = 'TVODBridge/1.0'
    protocol_version = 'HTTP/1.0'

    def log_message(self, format, *args):
        path = up.urlsplit(self.path).path
        log(f'{self.client_address[0]} {path} {format % args}')

    def _send(self, status, body, content_type, extra=None):
        if getattr(self, '_headers_sent', False):
            return
        self._headers_sent = True
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def send_text(self, status, message):
        self._send(status, (message + '\n').encode('utf-8'),
                   'text/plain; charset=utf-8')

    def send_json(self, status, value):
        body = (json.dumps(value, ensure_ascii=False) + '\n').encode('utf-8')
        self._send(status, body, 'application/json; charset=utf-8')

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        self._headers_sent = False
        if not client_allowed(self.client_address[0]):
            return self.send_text(403, 'forbidden')
        path = up.urlsplit(self.path).path
        try:
            if path == '/healthz':
                return self.healthz()
            if path == '/playlist.m3u':
                return self.playlist()
            match = re.fullmatch(r'/c/(\d+)/catchup\.m3u8', path)
            if match:
                return self.catchup(match.group(1))
            match = re.fullmatch(r'/s/([a-f0-9]{20})/(\d+)\.ts', path)
            if match:
                return self.segment(match.group(1), int(match.group(2)))
            return self.send_text(404, 'not found')
        except (BrokenPipeError, ConnectionResetError):
            return
        except Exception as exc:
            log(f'request error path={path} {type(exc).__name__} {sanitise(exc)}')
            if not self._headers_sent:
                return self.send_text(502, 'operator TVOD unavailable')

    def healthz(self):
        rt = runtime()
        now = time.monotonic()
        with _state_lock:
            session = rt.session
            programs = len(rt.programs)
            vods = len(rt.vods)
        return self.send_json(200, {
            'status': 'ok',
            'session': bool(session),
            'session_age_s': int(now - session.created) if session else None,
            'channels': len(reload_channel_index()),
            'program_days_cached': programs,
            'vod_cached': vods,
            'allowlist_networks': len(rt.media_nets),
            'interface': rt.interface,
            'config': rt.name,
            'uptime_s': int(now - rt.started),
        })

    def playlist(self):
        rt = runtime()
        try:
            text = rt.playlist.read_text(encoding='utf-8-sig')
        except OSError:
            return self.send_text(404, 'playlist unavailable')
        lines = rewrite_playlist_lines(
            text.splitlines(),
            request_base(self, rt.default_base, public_base=rt.public_base))
        return self._send(200, ('\n'.join(lines) + '\n').encode('utf-8'),
                          'application/x-mpegURL')

    def catchup(self, mix):
        query = up.parse_qs(up.urlsplit(self.path).query)
        requested = PLAYSEEK.fullmatch(query.get('playseek', [''])[0])
        if not requested:
            return self.send_text(400, 'bad playseek')
        try:
            begin, end = [dt.datetime.strptime(value, '%Y%m%d%H%M%S').replace(tzinfo=TZ_CST)
                          for value in requested.groups()]
        except ValueError:
            return self.send_text(400, 'bad playseek')
        now = dt.datetime.now(TZ_CST)
        if begin >= end or begin > now + dt.timedelta(minutes=1):
            return self.send_text(400, 'invalid window')
        if (now - begin).days > 7:
            return self.send_text(400, 'window too old')
        if mix not in reload_channel_index():
            return self.send_text(404, 'not a catchup channel')

        log(f'catchup mix={mix} window={begin:%H:%M:%S}-{end:%H:%M:%S}')
        try:
            key, record, program = get_vod(mix, begin, end)
        except Exception as exc:
            program = None
            try:
                program = find_program(mix, begin, end)
            except Exception:
                program = None
            log(f'catchup failed mix={mix} {type(exc).__name__} {sanitise(exc)}')
            if program and int(program['endTime']) / 1000 > time.time():
                target = fallback_url(mix, begin, end)
                if target:
                    log(f'catchup fallback mix={mix} in-progress')
                    self._headers_sent = True
                    self.send_response(302)
                    self.send_header('Location', target)
                    self.send_header('Cache-Control', 'no-store')
                    self.end_headers()
                    return
                return self.send_text(502, 'in-progress TVOD unavailable')
            return self.send_text(404, 'no TVOD program')

        _expiry, program_start, program_end, entries = record
        wanted = int(begin.timestamp() * 1000) - program_start
        if wanted < 0:
            wanted = 0
        elapsed = 0.0
        start_index = None
        for pos, (duration, _url) in enumerate(entries):
            if (elapsed + duration) * 1000 > wanted:
                start_index = pos
                break
            elapsed += duration
        if start_index is None:
            start_index = len(entries) - 1
            elapsed = sum(duration for duration, _url in entries[:start_index])

        limit = min(int(end.timestamp() * 1000), program_end)
        lines = ['#EXTM3U', '#EXT-X-VERSION:3',
                 f'#EXT-X-TARGETDURATION:{max(1, math.ceil(max(d for d, _ in entries)))}',
                 '#EXT-X-PLAYLIST-TYPE:VOD', '#EXT-X-MEDIA-SEQUENCE:0']
        emitted = 0
        cursor = program_start + int(elapsed * 1000)
        for pos in range(start_index, len(entries)):
            duration, _url = entries[pos]
            if cursor >= limit:
                break
            lines.append(f'#EXTINF:{duration:.3f},')
            lines.append(f'{SEGMENT_RELATIVE}{key}/{pos}.ts')
            emitted += 1
            cursor += int(duration * 1000)
        if emitted == 0:
            pos = min(start_index, len(entries) - 1)
            duration, _url = entries[pos]
            lines.append(f'#EXTINF:{duration:.3f},')
            lines.append(f'{SEGMENT_RELATIVE}{key}/{pos}.ts')
        lines.append('#EXT-X-ENDLIST')
        log(f'catchup mix={mix} program={dt.datetime.fromtimestamp(program_start / 1000, TZ_CST):%H:%M:%S} '
            f'from={start_index} emitted={emitted or 1}')
        return self._send(200, ('\n'.join(lines) + '\n').encode('utf-8'),
                          'application/x-mpegURL')

    def segment(self, key, index):
        rt = runtime()
        with _state_lock:
            record = rt.vods.get(key)
            if record is None or record[0] < time.monotonic() or index >= len(record[3]):
                return self.send_text(404, 'program expired')
            url = record[3][index][1]
        range_header = self.headers.get('Range')
        headers = {'Range': range_header} if range_header else None
        conn, response, _final = open_media(url, timeout=30, headers=headers)
        try:
            if response.status == 416:
                self._headers_sent = True
                self.send_response(416)
                self.send_header('Cache-Control', 'no-store')
                content_range = response.getheader('Content-Range')
                if content_range:
                    self.send_header('Content-Range', content_range)
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            if response.status not in (200, 206):
                return self.send_text(502, 'segment upstream error')
            length = response.getheader('Content-Length')
            if length is not None:
                try:
                    if int(length) > MAX_SEGMENT:
                        return self.send_text(502, 'segment too large')
                except ValueError:
                    pass
            self._headers_sent = True
            self.send_response(response.status)
            self.send_header('Content-Type', 'video/mp2t')
            self.send_header('Cache-Control', 'no-store')
            if length:
                self.send_header('Content-Length', length)
            content_range = response.getheader('Content-Range')
            if content_range:
                self.send_header('Content-Range', content_range)
            self.send_header('Accept-Ranges', 'bytes')
            self.end_headers()
            if self.command == 'HEAD':
                return
            transferred = 0
            while True:
                chunk = response.read(262144)
                if not chunk:
                    break
                if transferred + len(chunk) > MAX_SEGMENT:
                    log(f'segment exceeded limit key={key} index={index}')
                    self.close_connection = True
                    return
                self.wfile.write(chunk)
                transferred += len(chunk)
        finally:
            conn.close()


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64


# ---------------------------------------------------------------------------
# 命令行入口

def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description='Serve operator catchup as per-program HLS from an iptv.py config')
    parser.add_argument('--host', default=None)
    parser.add_argument('--port', type=int, default=None)
    parser.add_argument('--playlist', default=None,
                        help='source M3U; default is <config dir>/playlist.m3u')
    parser.add_argument('--public-base', default=None,
                        help='explicit base URL; otherwise use the request Host')
    parser.add_argument('--allow-media', action='append', default=None,
                        metavar='CIDR',
                        help='upstream media CIDR to allow; repeatable, adds to tvod-bridge.json')
    known, rest = parser.parse_known_args(argv)
    config = None
    for item in rest:
        if item.startswith('-'):
            parser.error('unrecognized arguments: ' + item)
        if not item.startswith('config=') or config is not None:
            parser.error('use config=tel')
        config = item.split('=', 1)[1]
    if not config:
        parser.error('config=tel is required')
    known.config = config
    return known


def serve(rt=None):
    if rt is None:
        rt = runtime()
    load_disk_cache()
    try:
        index = reload_channel_index()
        if index:
            log(f'channel index loaded mix={len(index)}')
    except Exception as exc:
        log(f'channel index failed ({type(exc).__name__})')
    threading.Thread(target=warm_loop, name='session-warm', daemon=True).start()
    threading.Thread(target=maintenance_loop, name='maintenance', daemon=True).start()
    server = Server((rt.host, rt.port), Handler)
    log(f'listening {rt.host}:{rt.port} interface={rt.interface} '
        f'config={rt.name} allowlist={len(rt.media_nets)}')
    return server


def main(argv=None):
    args = parse_args(argv)
    try:
        rt = configure(args.config, host=args.host, port=args.port,
                       playlist=args.playlist, public_base=args.public_base,
                       allow_media=args.allow_media)
        server = serve(rt)
    except (OSError, ValueError, RuntimeError) as exc:
        print('启动失败：' + sanitise(exc), file=sys.stderr)
        return 1
    except Exception as exc:
        print('启动失败（' + type(exc).__name__ + '）', file=sys.stderr)
        return 1
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        _stop.set()
        server.server_close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
