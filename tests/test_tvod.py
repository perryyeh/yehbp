"""Unit tests for assets/iptv/tvod.py covering H1-H4 regressions."""
import io
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
IPTV_DIR = REPO / 'assets' / 'iptv'
if str(IPTV_DIR) not in sys.path:
    sys.path.insert(0, str(IPTV_DIR))

import tvod  # noqa: E402


def make_config_dir(base, name='tel', bridge=None, channels=None, catchup=None, playlist=None):
    directory = Path(base).resolve() / name
    directory.mkdir(parents=True, exist_ok=True)
    cfg_path = directory / 'config.json'
    cfg_path.write_text(json.dumps({
        'userid': 'YOUR_USER_ID',
        'sn': 'YOUR_BOX_SN',
        'mac': '00:11:22:33:44:55',
        'interface': 'eth0',
        'authurl': 'http://222.68.208.73:7001',
        'rtp2http': 'http://192.0.2.1:5140',
        'live': '/rtp/',
        'replay': '/rtsp/',
        'seek': '${(b)yyyyMMddHHmmss}-${(e)yyyyMMddHHmmss}',
    }), encoding='utf-8')
    cfg_path.chmod(0o600)
    if bridge is not None:
        (directory / 'tvod-bridge.json').write_text(json.dumps(bridge), encoding='utf-8')
    if channels is not None:
        (directory / 'channel.json').write_text(json.dumps(channels), encoding='utf-8')
    if catchup is not None:
        (directory / 'catchup.json').write_text(json.dumps(catchup), encoding='utf-8')
    if playlist is not None:
        (directory / 'playlist.m3u').write_text(playlist, encoding='utf-8')
    return directory


class TvodH1ConfigPrecedenceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)

    def test_parse_args_host_and_port_default_to_none(self):
        args = tvod.parse_args(['config=tel'])
        self.assertIsNone(args.host)
        self.assertIsNone(args.port)
        self.assertEqual(args.config, 'tel')

    def test_bridge_json_bind_and_port_take_effect_when_cli_omitted(self):
        directory = make_config_dir(self.temp.name, bridge={
            'bind': '127.0.0.1',
            'port': 6200,
            'media_allowlist': ['203.0.113.0/24'],
        })
        args = tvod.parse_args(['config=tel'])
        rt = tvod.configure(args.config, host=args.host, port=args.port, config_dir=directory)
        self.assertEqual(rt.host, '127.0.0.1')
        self.assertEqual(rt.port, 6200)

    def test_cli_overrides_bridge_json_and_missing_falls_back_to_defaults(self):
        directory = make_config_dir(self.temp.name, bridge={'bind': '127.0.0.1', 'port': 6200})
        args = tvod.parse_args(['--host', '192.0.2.5', '--port', '6300', 'config=tel'])
        rt = tvod.configure(args.config, host=args.host, port=args.port, config_dir=directory)
        self.assertEqual(rt.host, '192.0.2.5')
        self.assertEqual(rt.port, 6300)

        bare_dir = make_config_dir(self.temp.name, name='bare')
        args = tvod.parse_args(['config=bare'])
        rt = tvod.configure(args.config, host=args.host, port=args.port, config_dir=bare_dir)
        self.assertEqual(rt.host, tvod.DEFAULT_HOST)
        self.assertEqual(rt.port, tvod.DEFAULT_PORT)

    def test_invalid_port_and_empty_host_rejected(self):
        directory = make_config_dir(self.temp.name, bridge={'bind': '127.0.0.1', 'port': 0})
        with self.assertRaises(ValueError):
            tvod.configure('tel', config_dir=directory)
        with self.assertRaises(ValueError):
            tvod.configure('tel', host='   ', config_dir=directory)
        with self.assertRaises(ValueError):
            tvod.configure('tel', port=True, config_dir=directory)


class TvodH2ConfigureResetTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)

    def test_reconfigure_resets_session_and_all_caches(self):
        dir1 = make_config_dir(
            self.temp.name,
            name='first',
            channels={'categories': [{'response': {'data': [{'mixNo': '101', 'ID': 'c1', 'code': 'k1'}]}}]},
            catchup=[{'UserChannelID': '101', 'ChannelURL': 'igmp://239.0.0.1:5000',
                      'TimeShiftURL': 'rtsp://192.0.2.10:554/PLTV/101/ch101.smil'}],
            playlist='#EXTM3U\n',
        )
        dir2 = make_config_dir(
            self.temp.name,
            name='second',
            channels={'categories': [{'response': {'data': [{'mixNo': '202', 'ID': 'c2', 'code': 'k2'}]}}]},
            catchup=[{'UserChannelID': '202', 'ChannelURL': 'igmp://239.0.0.2:5000',
                      'TimeShiftURL': 'rtsp://192.0.2.10:554/PLTV/202/ch202.smil'}],
            playlist='#EXTM3U\n',
        )

        rt1 = tvod.configure('first', config_dir=dir1)
        rt1.session = tvod.Session({'k': 1}, 'h1', 'r1', {'101': {}})
        rt1.programs[('101', '2026-01-01')] = {'expires': time.monotonic() + 3600, 'rows': [], 'cooldown': 0.0}
        rt1.vods['a' * 20] = (time.monotonic() + 3600, 1, 2, [(10.0, 'http://203.0.113.1/1.ts')])
        self.assertIn('101', tvod.reload_channel_index())
        self.assertIn('101', tvod.reload_catchup_map())
        self.assertIn('ch101.smil', tvod.reload_m3u_map())

        rt2 = tvod.configure('second', config_dir=dir2)
        self.assertIsNot(rt1, rt2)
        self.assertIsNone(rt2.session)
        self.assertEqual(rt2.programs, {})
        self.assertEqual(rt2.vods, {})
        self.assertIsNone(rt2.m3u_map)
        self.assertIsNone(rt2.catchup_map)
        self.assertIsNone(rt2.channel_index)

        # Reloading now reads dir2 cleanly with no leftovers from dir1.
        self.assertEqual(set(tvod.reload_channel_index()), {'202'})
        self.assertEqual(set(tvod.reload_catchup_map()), {'202'})
        self.assertEqual(set(tvod.reload_m3u_map()), {'ch202.smil'})


class TvodH3TlsDnsRebindingAndSegmentLimitTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.dir = make_config_dir(self.temp.name, bridge={
            'media_allowlist': ['203.0.113.0/24'],
        })
        tvod.configure('tel', config_dir=self.dir)

    def test_tls_selected_by_scheme_not_port(self):
        calls = []

        class FakeSocket:
            def settimeout(self, t):
                pass
            def setsockopt(self, *args):
                pass
            def connect(self, addr):
                calls.append(('connect', addr))
            def close(self):
                pass

        class FakeSSLContext:
            def wrap_socket(self, sock, server_hostname=None):
                calls.append(('tls', server_hostname))
                return sock

        with mock.patch.object(tvod.socket, 'socket', return_value=FakeSocket()), \
             mock.patch.object(tvod.ssl, 'create_default_context', return_value=FakeSSLContext()):
            # https on non-443 port MUST use TLS with original hostname as SNI.
            conn_https = tvod.BoundConnection.factory(
                'eth0', 5, use_tls=True, resolved_ips=['203.0.113.10'])('media.example', 8443)
            conn_https.connect()
            self.assertEqual(calls, [('connect', ('203.0.113.10', 8443)), ('tls', 'media.example')])

            calls.clear()
            # http on port 443 MUST NOT use TLS.
            conn_http = tvod.BoundConnection.factory(
                'eth0', 5, use_tls=False, resolved_ips=['203.0.113.10'])('media.example', 443)
            conn_http.connect()
            self.assertEqual(calls, [('connect', ('203.0.113.10', 443))])

    def test_open_media_eliminates_dns_rebinding_toctou_and_preserves_host_header(self):
        dns_calls = []
        connected_addrs = []
        sent_hosts = []
        wrapped_sni = []

        def hostile_getaddrinfo(host, port, *args, **kwargs):
            dns_calls.append((host, port))
            if len(dns_calls) == 1:
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('203.0.113.42', 0))]
            # Second lookup (if it ever happened) would rebind to loopback!
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 0))]

        class FakeSocket:
            def settimeout(self, t):
                pass
            def setsockopt(self, *args):
                pass
            def connect(self, addr):
                connected_addrs.append(addr)
            def close(self):
                pass

        class FakeSSLContext:
            def wrap_socket(self, sock, server_hostname=None):
                wrapped_sni.append(server_hostname)
                return sock

        class FakeResp:
            status = 200
            def getheader(self, name, default=None):
                return default
            def read(self, n=-1):
                return b'ok'

        def fake_request(conn_self, method, path, headers=None):
            conn_self.connect()
            sent_hosts.append((conn_self.host, conn_self.port))

        with mock.patch.object(tvod.socket, 'getaddrinfo', side_effect=hostile_getaddrinfo), \
             mock.patch.object(tvod.socket, 'socket', return_value=FakeSocket()), \
             mock.patch.object(tvod.ssl, 'create_default_context', return_value=FakeSSLContext()), \
             mock.patch.object(tvod.http_client.HTTPConnection, 'request', fake_request), \
             mock.patch.object(tvod.http_client.HTTPConnection, 'getresponse', return_value=FakeResp()):
            conn, resp, final = tvod.open_media('https://rebind.example:8443/seg.ts')
            conn.close()

        self.assertEqual(len(dns_calls), 1, 'must resolve DNS only once per hop')
        self.assertEqual(connected_addrs, [('203.0.113.42', 8443)])
        self.assertEqual(sent_hosts, [('rebind.example', 8443)])
        self.assertEqual(wrapped_sni, ['rebind.example'])
        self.assertEqual(resp.status, 200)
        self.assertEqual(final, 'https://rebind.example:8443/seg.ts')

    def _make_handler(self, command='GET'):
        handler = tvod.Handler.__new__(tvod.Handler)
        handler.command = command
        handler.headers = {}
        handler.client_address = ('127.0.0.1', 12345)
        handler.path = '/s/' + ('a' * 20) + '/0.ts'
        handler._headers_sent = False
        handler.close_connection = False
        handler.wfile = io.BytesIO()
        handler.sent_status = None
        handler.sent_headers = {}

        def send_response(code, message=None):
            handler.sent_status = code

        def send_header(k, v):
            handler.sent_headers[k] = v

        def end_headers():
            pass

        handler.send_response = send_response
        handler.send_header = send_header
        handler.end_headers = end_headers
        return handler

    def test_segment_rejects_oversized_content_length(self):
        rt = tvod.runtime()
        key = 'a' * 20
        rt.vods[key] = (time.monotonic() + 3600, 0, 1000, [(10.0, 'http://203.0.113.1/0.ts')])

        class FakeConn:
            closed = False
            def close(self):
                self.closed = True

        class FakeResp:
            status = 200
            def getheader(self, name, default=None):
                if name == 'Content-Length':
                    return str(tvod.MAX_SEGMENT + 1)
                return default
            def read(self, n=-1):
                raise AssertionError('should not read body when Content-Length exceeds MAX_SEGMENT')

        conn = FakeConn()
        handler = self._make_handler()
        with mock.patch.object(tvod, 'open_media', return_value=(conn, FakeResp(), 'http://203.0.113.1/0.ts')):
            handler.segment(key, 0)
        self.assertEqual(handler.sent_status, 502)
        self.assertTrue(conn.closed)

    def test_segment_aborts_streaming_when_bytes_exceed_max_segment(self):
        rt = tvod.runtime()
        key = 'b' * 20
        rt.vods[key] = (time.monotonic() + 3600, 0, 1000, [(10.0, 'http://203.0.113.1/0.ts')])

        class FakeConn:
            closed = False
            def close(self):
                self.closed = True

        class FakeResp:
            status = 200
            def __init__(self, chunks):
                self._chunks = list(chunks)
            def getheader(self, name, default=None):
                return default
            def read(self, n=-1):
                return self._chunks.pop(0) if self._chunks else b''

        conn = FakeConn()
        handler = self._make_handler()
        with mock.patch.object(tvod, 'MAX_SEGMENT', 100), \
             mock.patch.object(tvod, 'open_media', return_value=(conn, FakeResp([b'x' * 60, b'y' * 60, b'z' * 60]), 'http://203.0.113.1/0.ts')):
            handler.segment(key, 0)
        self.assertEqual(handler.sent_status, 200)
        self.assertLessEqual(len(handler.wfile.getvalue()), 100)
        self.assertEqual(handler.wfile.getvalue(), b'x' * 60)
        self.assertTrue(handler.close_connection)
        self.assertTrue(conn.closed)


class TvodH4RequestBasePrecedenceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)

    def test_public_base_takes_precedence_over_host_header(self):
        directory = make_config_dir(
            self.temp.name,
            bridge={'public_base': 'https://tv.example.com/bridge/', 'port': 5169},
            channels={'categories': [{'response': {'data': [{'mixNo': '101', 'ID': 'c1', 'code': 'k1'}]}}]},
            catchup=[{'UserChannelID': '101', 'ChannelURL': 'igmp://239.0.0.1:5000',
                      'TimeShiftURL': 'rtsp://192.0.2.10:554/PLTV/101/ch101.smil'}],
            playlist=(
                '#EXTM3U\n'
                '#EXTINF:-1 catchup="default" catchup-source="http://192.0.2.1:5140/rtsp/192.0.2.10:554/PLTV/101/ch101.smil",CCTV1\n'
                'http://192.0.2.1:5140/rtp/239.0.0.1:5000\n'
            ),
        )
        tvod.configure('tel', config_dir=directory)
        fake_handler = mock.Mock()
        fake_handler.headers = {'Host': '127.0.0.1:5169'}
        self.assertEqual(tvod.request_base(fake_handler), 'https://tv.example.com/bridge')

        # Exercise Handler.playlist() end-to-end.
        handler = tvod.Handler.__new__(tvod.Handler)
        handler.command = 'GET'
        handler.headers = {'Host': '192.168.1.99:5169'}
        handler._headers_sent = False
        handler.wfile = io.BytesIO()
        handler.send_response = lambda code, msg=None: None
        handler.send_header = lambda k, v: None
        handler.end_headers = lambda: None
        handler.playlist()
        body = handler.wfile.getvalue().decode('utf-8')
        self.assertIn('catchup-source="https://tv.example.com/bridge/c/101/catchup.m3u8?playseek=', body)
        self.assertNotIn('192.168.1.99', body)

    def test_host_header_used_when_public_base_unset_and_invalid_host_falls_back(self):
        directory = make_config_dir(self.temp.name, bridge={'port': 6169})
        tvod.configure('tel', config_dir=directory)

        good = mock.Mock()
        good.headers = {'Host': '192.168.1.50:6169'}
        self.assertEqual(tvod.request_base(good), 'http://192.168.1.50:6169')

        bad = mock.Mock()
        bad.headers = {'Host': 'invalid host/with spaces'}
        self.assertEqual(tvod.request_base(bad), 'http://127.0.0.1:6169')

        missing = mock.Mock()
        missing.headers = {}
        self.assertEqual(tvod.request_base(missing), 'http://127.0.0.1:6169')


if __name__ == '__main__':
    unittest.main()
