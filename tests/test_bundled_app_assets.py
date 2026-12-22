"""Tests for bundled compose templates (librespeed, ddnsgo, lucky, mihomo)."""
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
INSTALL = REPO / 'install.sh'
MIHOMO_SUB = REPO / 'assets/mihomo/subscription.sh'


def run_bash(script, env=None):
    return subprocess.run(
        ['bash', '-c', script],
        capture_output=True,
        text=True,
        env=env,
    )


class BundledAppAssetsTests(unittest.TestCase):
    def test_installers_use_bundled_assets_instead_of_external_repos(self):
        source = INSTALL.read_text()
        for app, ref in (
            ('librespeed', 'yehbp-assets://librespeed'),
            ('ddnsgo', 'yehbp-assets://ddnsgo'),
            ('lucky', 'yehbp-assets://lucky'),
            ('mihomo', 'yehbp-assets://mihomo/template'),
        ):
            self.assertNotIn(
                f'https://github.com/perryyeh/{app}.git',
                source,
                f'{app} should use bundled assets instead of external repo',
            )
            self.assertIn(f'APP_REPO_URL="{ref}"', source)

        self.assertNotIn('perryyeh/mihomo', MIHOMO_SUB.read_text())

    def test_stage_from_local_repo_first_deploy_and_upgrade(self):
        cases = [
            ('librespeed', 'librespeed', ['compose.yaml', '.env.example']),
            ('ddnsgo', 'ddnsgo', ['compose.host.yaml', 'compose.macvlan.yaml', '.env.example']),
            ('lucky', 'lucky', ['compose.host.yaml', 'compose.macvlan.yaml', '.env.example']),
            (
                'mihomo',
                'mihomo/template',
                [
                    '.env.example',
                    'compose.host.yaml',
                    'compose.macvlan.yaml',
                    'config.host.yaml',
                    'config.macvlan.yaml',
                    'entrypoint.sh',
                    'entrypoint.d/10-network-policy.sh',
                    'entrypoint.d/30-subscription-schedule.sh',
                    'server.crt',
                    'server.key',
                    'subscription.host.yaml',
                    'subscription.macvlan.yaml',
                    'subscription.sh',
                ],
            ),
        ]
        for app, asset_subdir, expected_files in cases:
            with self.subTest(app=app), tempfile.TemporaryDirectory() as box:
                base = Path(box) / 'dockerapps'
                base.mkdir()
                script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
download_yehbp_asset() {{ echo "UNEXPECTED_NETWORK:$*"; return 99; }}
repo_stage_update "{app}" "{base}" "yehbp-assets://{asset_subdir}" "{app}" || exit 1
printf 'FIRST|WORK=%s|TARGET=%s|SWITCH=%s\\n' "$WORK_DIR" "$TARGET_DIR" "$NEED_SWITCH"
echo "marker" > "$TARGET_DIR/old-state"
repo_stage_update "{app}" "{base}" "yehbp-assets://{asset_subdir}" "{app}" || exit 1
printf 'SECOND|WORK=%s|TARGET=%s|SWITCH=%s|BAK=%s\\n' "$WORK_DIR" "$TARGET_DIR" "$NEED_SWITCH" "$BAK_DIR"
'''
                r = run_bash(script)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertNotIn('UNEXPECTED_NETWORK', r.stdout + r.stderr)
                self.assertIn(f'FIRST|WORK={base}/{app}|TARGET={base}/{app}|SWITCH=0', r.stdout)

                target_dir = base / app
                for fname in expected_files:
                    deployed = target_dir / fname
                    self.assertTrue(deployed.is_file(), f'missing {fname} in {target_dir}')
                    self.assertEqual(
                        deployed.read_bytes(),
                        (REPO / 'assets' / asset_subdir / fname).read_bytes(),
                    )
                    mode = stat.S_IMODE(os.stat(deployed).st_mode)
                    if fname.endswith('.sh'):
                        self.assertEqual(mode, 0o755, f'{fname} should be executable')
                    elif fname == 'server.key':
                        self.assertEqual(mode, 0o600, 'server.key should be 0600')

                m = re.search(r'SECOND\|WORK=([^|]+)\|TARGET=([^|]+)\|SWITCH=1\|BAK=([^\n]+)', r.stdout)
                self.assertIsNotNone(m, r.stdout)
                next_dir = Path(m.group(1))
                self.assertTrue(next_dir.is_dir())
                for fname in expected_files:
                    self.assertTrue((next_dir / fname).is_file())
                # Existing target directory remains untouched before switch
                self.assertEqual((target_dir / 'old-state').read_text().strip(), 'marker')

    def test_stage_standalone_downloads_and_verifies_sha256(self):
        with tempfile.TemporaryDirectory() as box:
            base = Path(box) / 'dockerapps'
            base.mkdir()
            empty_script_dir = Path(box) / 'standalone'
            empty_script_dir.mkdir()
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
YEHBP_SCRIPT_DIR="{empty_script_dir}"
YEHBP_ASSET_DIR=""
download_yehbp_asset() {{
    local src="$1" dst="$2"
    printf 'DOWNLOAD:%s\\n' "$src"
    cp "{REPO}/$src" "$dst"
}}
repo_stage_update "ddnsgo" "{base}" "yehbp-assets://ddnsgo" "ddnsgo" || exit 1
'''
            r = run_bash(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            for fname in ('compose.host.yaml', 'compose.macvlan.yaml', '.env.example'):
                self.assertIn(f'DOWNLOAD:assets/ddnsgo/{fname}', r.stdout)
                self.assertTrue((base / 'ddnsgo' / fname).is_file())

    def test_stage_standalone_sha256_mismatch_preserves_existing_target(self):
        with tempfile.TemporaryDirectory() as box:
            base = Path(box) / 'dockerapps'
            existing = base / 'lucky'
            existing.mkdir(parents=True)
            (existing / 'keep.txt').write_text('live-data\n')
            empty_script_dir = Path(box) / 'standalone'
            empty_script_dir.mkdir()
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
YEHBP_SCRIPT_DIR="{empty_script_dir}"
YEHBP_ASSET_DIR=""
download_yehbp_asset() {{
    local src="$1" dst="$2"
    printf 'corrupted-content\\n' > "$dst"
}}
repo_stage_update "lucky" "{base}" "yehbp-assets://lucky" "lucky"
'''
            r = run_bash(script)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('SHA-256 校验失败', r.stderr)
            self.assertEqual((existing / 'keep.txt').read_text(), 'live-data\n')
            leftovers = [p.name for p in base.iterdir() if p.name != 'lucky']
            self.assertEqual(leftovers, [], f'unexpected leftover staging dirs: {leftovers}')

    def test_mihomo_geodata_downloads_for_host_and_macvlan_and_reuses_existing(self):
        for tpl in ('config.host.yaml', 'config.macvlan.yaml'):
            with self.subTest(template=tpl), tempfile.TemporaryDirectory() as box:
                root = Path(box)
                work = root / 'work'
                work.mkdir()
                target = root / 'existing'
                target.mkdir()
                (target / 'country.mmdb').write_text('existing-mmdb-data\n')
                template_path = REPO / 'assets/mihomo/template' / tpl

                script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
WORK_DIR="{work}"
TARGET_DIR="{target}"
require_curl_for_configured_proxy() {{ return 0; }}
yehbp_curl() {{
    local url="" out=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -o) out="$2"; shift 2 ;;
            http://*|https://*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    printf 'FETCH:%s\\n' "$url"
    printf 'downloaded:%s\\n' "$url" > "$out"
}}
install_mihomo_geodata "{template_path}" || exit 1
'''
                r = run_bash(script)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                # country.mmdb reused from TARGET_DIR, geoip.dat & geosite.dat downloaded
                self.assertEqual((work / 'country.mmdb').read_text(), 'existing-mmdb-data\n')
                fetched = [line[6:] for line in r.stdout.splitlines() if line.startswith('FETCH:')]
                self.assertEqual(
                    fetched,
                    [
                        'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat',
                        'https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat',
                    ],
                )
                self.assertTrue((work / 'geoip.dat').is_file())
                self.assertTrue((work / 'geosite.dat').is_file())

    def test_mihomo_geodata_download_failure_cleans_temp_and_fails(self):
        with tempfile.TemporaryDirectory() as box:
            work = Path(box) / 'work'
            work.mkdir()
            template_path = REPO / 'assets/mihomo/template/config.macvlan.yaml'
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
WORK_DIR="{work}"
TARGET_DIR="{work}"
require_curl_for_configured_proxy() {{ return 0; }}
sleep() {{ :; }}
yehbp_curl() {{ return 22; }}
install_mihomo_geodata "{template_path}"
'''
            r = run_bash(script)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('Mihomo 数据库下载失败', r.stdout)
            self.assertEqual(list(work.iterdir()), [])

    def test_mihomo_subscription_helpers_use_bundled_assets_without_network(self):
        with tempfile.TemporaryDirectory() as box:
            inst = Path(box) / 'mihomo'
            (inst / 'entrypoint.d').mkdir(parents=True)
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
source "{MIHOMO_SUB}"
download_yehbp_asset() {{ echo "UNEXPECTED_NETWORK:$*"; return 99; }}
MIHOMO_SUBSCRIPTION_DIR="{inst}"
MIHOMO_SUBSCRIPTION_MODE="macvlan"
mihomo_subscription_install_script || exit 1
mihomo_subscription_install_scheduler || exit 2
mihomo_subscription_install_replace_template || exit 3
'''
            r = run_bash(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertNotIn('UNEXPECTED_NETWORK', r.stdout + r.stderr)
            self.assertEqual(
                (inst / 'subscription.sh').read_bytes(),
                (REPO / 'assets/mihomo/template/subscription.sh').read_bytes(),
            )
            self.assertEqual(
                (inst / 'entrypoint.d/30-subscription-schedule.sh').read_bytes(),
                (REPO / 'assets/mihomo/template/entrypoint.d/30-subscription-schedule.sh').read_bytes(),
            )
            self.assertEqual(
                (inst / 'subscription.macvlan.yaml').read_bytes(),
                (REPO / 'assets/mihomo/template/subscription.macvlan.yaml').read_bytes(),
            )

    def test_read_mihomo_geox_url_handles_single_double_unquoted_and_comments(self):
        with tempfile.TemporaryDirectory() as box:
            cfg = Path(box) / 'config.yaml'
            cfg.write_text(
                'geox-url:\n'
                '  geoip: "https://example.com/geoip.dat" # double\n'
                "  geosite: 'https://example.com/geosite.dat' # single\n"
                '  mmdb: https://example.com/country.mmdb\n'
                'other: value\n'
            )
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
read_mihomo_geox_url "{cfg}" geoip
read_mihomo_geox_url "{cfg}" geosite
read_mihomo_geox_url "{cfg}" mmdb
'''
            r = run_bash(script)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(
                r.stdout.splitlines(),
                [
                    'https://example.com/geoip.dat',
                    'https://example.com/geosite.dat',
                    'https://example.com/country.mmdb',
                ],
            )

    def test_stage_unknown_bundled_subdir_fails_cleanly(self):
        with tempfile.TemporaryDirectory() as box:
            base = Path(box) / 'dockerapps'
            base.mkdir()
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
repo_stage_update "ghost" "{base}" "yehbp-assets://nonexistent" "ghost"
'''
            r = run_bash(script)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('未知内置资产目录', r.stdout)
            self.assertEqual(list(base.iterdir()), [])

    def test_mihomo_subscription_host_template_and_enable_runtime_offline(self):
        with tempfile.TemporaryDirectory() as box:
            inst = Path(box) / 'mihomo'
            inst.mkdir()
            (inst / 'compose.yaml').write_text(
                'services:\n'
                '  mihomo:\n'
                '    image: metacubex/mihomo:latest\n'
            )
            script = f'''
YEHBP_SOURCE_ONLY=1 source "{INSTALL}"
source "{MIHOMO_SUB}"
download_yehbp_asset() {{ echo "UNEXPECTED_NETWORK:$*"; return 99; }}
MIHOMO_SUBSCRIPTION_DIR="{inst}"
MIHOMO_SUBSCRIPTION_MODE="host"
MIHOMO_SUBSCRIPTION_CONTAINER="mihomo"
mihomo_subscription_install_replace_template || exit 1
docker() {{
    case "$1" in
        inspect) echo "true"; return 0 ;;
        exec) return 1 ;;
        compose)
            if [ "$2" = "version" ]; then return 0; fi
            # Stop after compose config validation by failing config check cleanly
            echo "COMPOSE_CONFIG_REACHED" >&2
            return 1
            ;;
    esac
    return 1
}}
mihomo_subscription_enable_runtime <<< "y"
'''
            r = run_bash(script)
            self.assertNotIn('UNEXPECTED_NETWORK', r.stdout + r.stderr)
            self.assertEqual(
                (inst / 'subscription.host.yaml').read_bytes(),
                (REPO / 'assets/mihomo/template/subscription.host.yaml').read_bytes(),
            )
            self.assertIn('COMPOSE_CONFIG_REACHED', r.stderr)

    def test_mihomo_template_subscription_lock_not_deleted_by_skipped_process(self):
        with tempfile.TemporaryDirectory() as box:
            app_dir = Path(box) / 'mihomo'
            app_dir.mkdir()
            sub_script = app_dir / 'subscription.sh'
            sub_script.write_bytes((REPO / 'assets/mihomo/template/subscription.sh').read_bytes())
            sub_script.chmod(0o755)
            lock_dir = app_dir / '.subscription.lock'
            lock_dir.mkdir()
            (lock_dir / 'holder').write_text('active\n')
            r = subprocess.run(
                ['sh', str(sub_script), '--once'],
                capture_output=True,
                text=True,
                cwd=app_dir,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertTrue(lock_dir.is_dir(), 'skipped process must not remove existing lock')
            self.assertEqual((lock_dir / 'holder').read_text(), 'active\n')

    def test_mihomo_template_prepare_tls_assets_rejects_non_tls_and_unpaired(self):
        tpl = (REPO / 'assets/mihomo/template/subscription.sh').read_text()
        m = re.search(r"assets=\"\$\(python3 - \"\$candidate\" \"\$URL\" <<'PY'\n(.*?)\nPY", tpl, re.S)
        self.assertIsNotNone(m, 'could not extract prepare_tls_assets python snippet')
        py_code = m.group(1)

        bad_cases = [
            ('non-tls-extension', 'listeners:\n  - certificate: /etc/ssl/subscription.sh\n    private-key: /etc/ssl/server.key\n'),
            ('hidden-file', 'listeners:\n  - certificate: /etc/ssl/.hidden.crt\n    private-key: /etc/ssl/server.key\n'),
            ('unpaired-cert', 'listeners:\n  - certificate: /etc/ssl/server.crt\n'),
        ]
        for label, yaml_text in bad_cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as box:
                cand = Path(box) / 'cand.yaml'
                cand.write_text(yaml_text)
                r = subprocess.run(
                    ['python3', '-c', py_code, str(cand), 'https://sub.example.com/dir/sub.yaml'],
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(r.returncode, 0, f'{label} should be rejected')


if __name__ == '__main__':
    unittest.main()
