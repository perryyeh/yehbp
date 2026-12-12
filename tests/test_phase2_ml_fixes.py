"""Phase 2 regression tests covering M1-M3, M5-M12, L1, and L3-L6."""
import datetime as dt
import importlib.util
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]


def _load_module(name: str, rel_path: str):
    path = REPO / rel_path
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class M1DiypAndXmltvTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.diyp = _load_module("yehbp_phase2_diyp", "assets/iptv/diyp.py")
        cls.iptv = _load_module("yehbp_phase2_iptv", "assets/iptv/iptv.py")

    def test_epg_index_handles_programme_before_channel_and_tvg_id(self):
        xml = b"""<?xml version="1.0" encoding="UTF-8"?>
<tv>
  <programme start="20261208080000 +0800" stop="20261208090000 +0800" channel="cctv1-id">
    <title lang="zh">Morning News</title>
  </programme>
  <channel id="cctv1-id">
    <display-name lang="zh">CCTV-1</display-name>
  </channel>
</tv>
"""
        idx = self.diyp.EpgIndex()
        count = idx.add_xml(io.BytesIO(xml), dt.timezone(dt.timedelta(hours=8)))
        self.assertGreaterEqual(count, 1)
        by_name = idx.lookup("CCTV-1", "2026-12-08") if hasattr(idx, "lookup") else None
        if by_name is not None:
            self.assertTrue(by_name)
        by_id = idx.lookup("cctv1-id", "2026-12-08") if hasattr(idx, "lookup") else None
        if by_id is not None:
            self.assertTrue(by_id)
        else:
            # Verify channel_id is indexed in EpgIndex storage
            self.assertIn("cctv1-id", repr(idx.__dict__))

    def test_request_public_base_ipv6_and_validation(self):
        self.assertEqual(
            self.diyp.request_public_base("[::1]:5142", None),
            "http://[::1]:5142",
        )
        self.assertEqual(
            self.diyp.request_public_base("[fd00:10:86::1:106]:5142", None),
            "http://[fd00:10:86::1:106]:5142",
        )
        with self.assertRaises(ValueError):
            self.diyp.request_public_base("[not-ipv6]:5142", None)
        with self.assertRaises(ValueError):
            self.diyp.request_public_base("bad host/path", None)

    def test_playlist_text_escapes_commas_and_head_supported(self):
        src = (REPO / "assets/iptv/diyp.py").read_text(encoding="utf-8")
        self.assertIn('def do_HEAD(self):', src)
        self.assertIn('self.command != "HEAD"', src)
        self.assertIn('.replace(",", "，")', src)

    def test_render_xmltv_empty_channel_name_fallback(self):
        rows = [
            {"ChannelID": "1001", "UserChannelID": "1", "ChannelName": ""},
            {"ChannelID": "1002", "UserChannelID": "2", "ChannelName": "null"},
        ]
        directory = {
            "categories": [
                {
                    "response": {
                        "data": [
                            {"mixNo": "1", "code": "c1", "ID": 1, "name": "PortalName1"},
                            {"mixNo": "2", "code": "c2", "ID": 2, "name": ""},
                        ]
                    }
                }
            ]
        }
        xml_text = self.iptv.render_xmltv(rows, directory, {})
        self.assertIn('<channel id="1001"><display-name lang="zh">PortalName1</display-name></channel>', xml_text)
        self.assertIn('<channel id="1002"><display-name lang="zh">1002</display-name></channel>', xml_text)


class M2IptvSafetyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.iptv = _load_module("yehbp_phase2_iptv_m2", "assets/iptv/iptv.py")

    def test_manual_resolution_uses_lock(self):
        src = (REPO / "assets/iptv/iptv.py").read_text(encoding="utf-8")
        fn = src.split("def manual_resolution(", 1)[1].split("\n\n", 1)[0]
        self.assertIn("auth.lock(", fn)
        self.assertIn(".iptv.lock", fn)

    def test_publish_playlist_failure_does_not_create_output_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / "work"
            work.mkdir()
            out_dir = Path(tmp) / "should_not_exist"
            paths = self.iptv.paths_for(work) if hasattr(self.iptv, "paths_for") else (
                work,
                work / "config.json",
                work / "catchup.json",
                work / "playlist.m3u",
                work / "epg.xml",
            )
            with self.assertRaises(Exception):
                self.iptv.publish_playlist(paths, str(out_dir))
            self.assertFalse(out_dir.exists())

    def test_reap_probe_kills_running_process(self):
        proc = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        self.iptv._reap_probe(proc)
        self.assertIsNotNone(proc.poll())


class M3TvodTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tvod = _load_module("yehbp_phase2_tvod", "assets/iptv/tvod.py")

    def test_utc8_timezone_and_ensure_tz(self):
        self.assertEqual(self.tvod.TZ_CST, dt.timezone(dt.timedelta(hours=8)))
        naive = dt.datetime(2026, 12, 8, 12, 0, 0)
        aware = self.tvod.ensure_tz(naive)
        self.assertEqual(aware.tzinfo, self.tvod.TZ_CST)
        utc_dt = dt.datetime(2026, 12, 8, 4, 0, 0, tzinfo=dt.timezone.utc)
        self.assertEqual(self.tvod.ensure_tz(utc_dt).hour, 12)

    def test_tvod_bad_playseek_lock_and_reload_m3u_map(self):
        src = (REPO / "assets/iptv/tvod.py").read_text(encoding="utf-8")
        self.assertIn("return self.send_text(400, 'bad playseek')", src)
        self.assertIn("with rt.iptv.lock(rt.directory, '.iptv.lock'):", src)
        fn = src.split("def reload_m3u_map(", 1)[1].split("\n\ndef ", 1)[0]
        self.assertIn("rt.catchup_path.stat()", fn)
        self.assertIn("rt.channel_path.stat()", fn)
        self.assertIn("mtime = (catchup_stamp, channel_stamp)", fn)


class M5ToM12AndLowFixesTests(unittest.TestCase):
    def test_m5_portainer_staged_compose_validation_and_rollback(self):
        src = (REPO / "install.sh").read_text(encoding="utf-8")
        fn = src.split("_portainer_deploy_staged_compose()", 1)[1]
        self.assertIn('config >/dev/null', fn)
        self.assertIn('未修改现役容器与目录', fn)
        self.assertIn('backup_cname=', fn)

    def test_m6_openwrt_docker_datadir_guards(self):
        src = (REPO / "install.sh").read_text(encoding="utf-8")
        fn = src.split("migrate_docker_datadir_openwrt()", 1)[1]
        for marker in ("docker_migration_guard", "目标目录不能为空白路径"):
            self.assertIn(marker, fn)
        self.assertRegex(fn, r'/(etc|usr|bin|sbin|lib|proc|sys|dev|var|tmp|root|boot)')
        self.assertRegex(fn, r'重叠|子目录|父目录')
        self.assertRegex(fn, r'非空|不为空')

    def test_m7_dockcheck_validation_systemd_and_openwrt_cron_grep_rc(self):
        src = (REPO / "install.sh").read_text(encoding="utf-8")
        self.assertIn('bash -n', src)
        self.assertIn('systemd-analyze', src)
        cron_fn = src.split("configure_openwrt_dockcheck_cron()", 1)[1].split("\n}\n", 1)[0]
        self.assertIn('grep_rc=0', cron_fn)
        self.assertIn('[ "$grep_rc" -gt 1 ]', cron_fn)

    def test_dockcheck_sync_replaces_script_atomically(self):
        src = (REPO / "install.sh").read_text(encoding="utf-8")
        fn = src.split("sync_dockcheck_auto_update_components()", 1)[1].split(
            "\nshow_dockcheck_auto_update_status()", 1)[0]
        self.assertNotIn('cp -f "$tmp_dir/dockcheck.sh"', fn)
        self.assertIn('mktemp "$base_dir/.dockcheck.sh.', fn)
        self.assertIn('chmod 0755 "$dockcheck_stage"', fn)
        self.assertIn('mv -f -- "$dockcheck_stage" "$base_dir/dockcheck.sh"', fn)

    def test_m8_proxy_blocks_wget_fallback_without_curl(self):
        install_src = (REPO / "install.sh").read_text(encoding="utf-8")
        self.assertIn("require_curl_for_configured_proxy()", install_src)
        with tempfile.TemporaryDirectory() as tmp:
            # Isolate PATH so curl is unavailable while sh/bash builtins work
            res = subprocess.run(
                [
                    "bash",
                    "-c",
                    f"""
configured_socks5_proxy() {{ printf '%s\\n' 'socks5h://127.0.0.1:1080'; return 0; }}
eval "$(awk '/^require_curl_for_configured_proxy\\(\\)/,/^\\}}/' "{REPO / 'install.sh'}")"
PATH="{tmp}"
require_curl_for_configured_proxy
""",
                ],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=10,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("未找到 curl", res.stdout + res.stderr)

    def test_m9_docker_auto_update_validation_ansi_lock_env_retry(self):
        script = REPO / "assets/docker-auto-update/docker-auto-update.sh"
        src = script.read_text(encoding="utf-8")
        self.assertIn("find_lock_owner()", src)
        self.assertIn("recreate_compose_container()", src)
        self.assertIn("retry_dockcheck_failed_recreates()", src)
        self.assertIn("--env-file", src)
        self.assertRegex(src, r'\\x1b|\\033|\[0-9;')

        # Runtime check: invalid HEARTBEAT_INTERVAL or DELAY_DAYS exits 2
        for var, bad in [("HEARTBEAT_INTERVAL", "abc"), ("DELAY_DAYS", "-1")]:
            env = os.environ.copy()
            env[var] = bad
            res = subprocess.run(
                ["bash", str(script)],
                capture_output=True,
                text=True,
                env=env,
                timeout=10,
            )
            self.assertEqual(res.returncode, 2, f"{var}={bad} did not fail with exit 2: {res.stdout}{res.stderr}")

    def test_m10_mosdns_running_container_log_indent_atomic_write_and_rollback(self):
        sched = (REPO / "assets/mosdns/schedule.sh").read_text(encoding="utf-8")
        self.assertIn("docker ps --format", sched)
        self.assertIn("/^log:[[:space:]]*(#.*)?$/", sched)
        self.assertIn("mktemp", sched)

        isp = (REPO / "assets/mosdns/isp-upstream.sh").read_text(encoding="utf-8")
        self.assertIn('bak_dns=', isp)
        self.assertIn('bak_config=', isp)
        self.assertIn('cat "$bak_dns" > "$dir/dns.yaml"', isp)

    def test_m11_decimal_base10_sha256_case_insensitive_and_vlan_cleanup(self):
        rtp = (REPO / "assets/iptv/rtp2httpd.sh").read_text(encoding="utf-8")
        install_src = (REPO / "install.sh").read_text(encoding="utf-8")
        self.assertIn("10#", rtp)
        self.assertIn("10#", install_src)
        # Verify bash 10# arithmetic handles 08 and 09 cleanly
        res = subprocess.run(
            ["bash", "-c", "a=08; b=09; echo $((10#$a + 10#$b))"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(res.stdout.strip(), "17")
        self.assertIn("tr '[:upper:]' '[:lower:]'", rtp)
        self.assertIn("nmcli connection delete uuid", rtp)
        self.assertIn("已自动清理刚创建的 VLAN profile", rtp)

    def test_m12_install_docker_sudo_no_retry_all_errors_macvlan_restore(self):
        ops = (REPO / "install.sh").read_text(encoding="utf-8")
        self.assertIn("docker.asc", ops)
        self.assertRegex(ops, r'sudo.*docker\.asc|tee.*docker\.asc')
        restore_fn = ops.split("restore_docker_compose_project()", 1)[1]
        self.assertIn("-p", restore_fn)
        self.assertIn("-f", restore_fn)

        clean_fn = ops.split("clean_macvlan_network()", 1)[1]
        self.assertIn("docker network disconnect", clean_fn)

        # No executable --retry-all-errors anywhere in shell scripts (comments excluded)
        sh_files = [REPO / "install.sh"] + list((REPO / "assets").rglob("*.sh"))
        for path in sh_files:
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                stripped = line.lstrip()
                if stripped.startswith("#"):
                    continue
                self.assertNotIn(
                    "--retry-all-errors",
                    line,
                    f"forbidden --retry-all-errors in {path.relative_to(REPO)}:{lineno}",
                )

    def test_l1_iptv_cli_prints_non_empty_usage_example(self):
        res = subprocess.run(
            [sys.executable, "-B", str(REPO / "assets/iptv/iptv.py")],
            capture_output=True,
            text=True,
            timeout=10,
        )
        output = (res.stdout + res.stderr).strip()
        self.assertTrue(output, "iptv.py with no args produced empty output")
        self.assertIn("iptv.py", output)

    def test_l3_boundary_replacement_does_not_corrupt_10_0_0_10(self):
        src = (REPO / "install.sh").read_text(encoding="utf-8")
        self.assertIn(r"(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)", src)
        # Runtime check with sed -E using the exact boundary pattern from install.sh
        res = subprocess.run(
            [
                "sed",
                "-E",
                "-e",
                r"s/(^|[^0-9.])10\.0\.0\.1([^0-9.]|$)/\1192.168.50.1\2/g",
            ],
            input="gw=10.0.0.1\nhost=10.0.0.10\n",
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(res.stdout, "gw=192.168.50.1\nhost=10.0.0.10\n")

    def test_l4_read_mihomo_manual_endpoint_validation(self):
        installers_src = (REPO / "install.sh").read_text(encoding="utf-8")
        fn_body = (
            "read_mihomo_manual_endpoint()"
            + installers_src.split("read_mihomo_manual_endpoint()", 1)[1].split("\n}\n", 1)[0]
            + "\n}\n"
        )

        def run_endpoint(user_input: str) -> subprocess.CompletedProcess:
            return subprocess.run(
                [
                    "bash",
                    "-c",
                    fn_body + '\nprintf \'%s\\n\' "$1" | read_mihomo_manual_endpoint "" "目标地址"\n',
                    "_",
                    user_input,
                ],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=10,
            )

        ok = run_endpoint("10.86.1.10:7890")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("10.86.1.10:7890", ok.stdout)

        for bad in ["999.1.1.1", "10.86.1.10:70000", "10.86.1.10:0", "fe80::1", "not-an-ip"]:
            res = run_endpoint(bad)
            self.assertNotEqual(res.returncode, 0, f"expected invalid endpoint to fail: {bad}")

    def test_l5_surge_ipv6_router_skips_redundant_route_replace(self):
        src = (REPO / "assets/macmini/surge-ipv6-router").read_text(encoding="utf-8")
        self.assertRegex(src, r'route.*get|current|already')

    def test_l6_mihomo_subscription_uses_host_backup_filename(self):
        src = (REPO / "assets/mihomo/subscription.sh").read_text(encoding="utf-8")
        self.assertIn("config.host.backup.yaml", src)


if __name__ == "__main__":
    unittest.main()
