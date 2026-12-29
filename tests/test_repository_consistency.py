"""Repository contracts previously checked by temporary review probes."""
import hashlib
from pathlib import Path
import re
import unittest

REPO = Path(__file__).resolve().parents[1]


class RepositoryConsistencyTests(unittest.TestCase):
    def test_version_matches_installer(self):
        version = (REPO / 'VERSION').read_text().strip()
        self.assertRegex(version, r'^\d{4}\.\d{2}\.\d{2}\.\d{2}$')
        source = (REPO / 'install.sh').read_text()
        versions = re.findall(r'^APP_VERSION="([^"]+)"$', source, re.M)
        self.assertEqual(versions, [version])

    def test_readme_documents_all_numeric_menu_entries(self):
        source = (REPO / 'install.sh').read_text()
        menu = source.split('function show_menu()', 1)[1].split('# ========== 工具函数', 1)[0]
        entries = set(re.findall(r'echo "(\d+)）', menu))
        self.assertTrue(entries, 'no menu entries found')
        readme_sections = [
            ('README.md', '## ⚙️ Menu Reference', '## 🚀 Quick Start'),
            ('README.zh-CN.md', '## ⚙️ 脚本菜单说明', '## 🚀 快速开始'),
        ]
        for filename, start_heading, end_heading in readme_sections:
            with self.subTest(readme=filename):
                readme = (REPO / filename).read_text()
                table = readme.split(start_heading, 1)[1].split(end_heading, 1)[0]
                documented = set(re.findall(r'^\| (\d+)\s*(?:\||/)', table, re.M))
                self.assertEqual(entries, documented)

    def test_asset_ref_defaults_to_main(self):
        source = (REPO / 'install.sh').read_text()
        self.assertRegex(
            source,
            re.compile(r'^YEHBP_ASSET_REF="\$\{YEHBP_ASSET_REF:-main\}"$', re.M),
        )

    def test_expected_asset_sha256_manifest_matches_repo_files(self):
        source = (REPO / 'install.sh').read_text()
        block = source.split('yehbp_expected_asset_sha256()', 1)[1].split('}', 1)[0]
        entries = re.findall(
            r'^\s*(assets/[^\s\)]+)\)\s+printf\s+\'%s\\n\'\s+"([0-9a-fA-F]{64})"\s*;;',
            block,
            re.M,
        )
        self.assertGreaterEqual(len(entries), 6, 'expected at least 6 pinned assets')
        seen = set()
        for rel, expected in entries:
            self.assertNotIn(rel, seen, f'duplicate manifest entry: {rel}')
            seen.add(rel)
            asset_path = REPO / rel
            self.assertTrue(asset_path.is_file(), f'missing asset file: {rel}')
            actual = hashlib.sha256(asset_path.read_bytes()).hexdigest()
            self.assertEqual(
                actual.lower(),
                expected.lower(),
                f'SHA-256 mismatch for {rel}: manifest={expected} actual={actual}',
            )

    def test_sourced_or_executed_assets_are_pinned(self):
        install = (REPO / 'install.sh').read_text()
        block = install.split('yehbp_expected_asset_sha256()', 1)[1].split('}', 1)[0]
        pinned = {
            rel
            for rel, _digest in re.findall(
                r'^\s*(assets/[^\s\)]+)\)\s+printf\s+\'%s\\n\'\s+"([0-9a-fA-F]{64})"\s*;;',
                block,
                re.M,
            )
        }
        texts = [install]
        texts.extend(path.read_text() for path in (REPO / 'assets').rglob('*.sh'))
        referenced = set()
        raw = set()
        for text in texts:
            referenced.update(re.findall(
                r'yehbp_(?:load_asset|checked_asset_path|install_checked_asset)\s+"(assets/[^"]+)"',
                text,
            ))
            raw.update(re.findall(r'download_yehbp_asset\s+"(assets/[^"]+)"', text))
        self.assertTrue(referenced, 'no checked asset references found')
        self.assertEqual(
            referenced - pinned,
            set(),
            'sourced or executed assets missing from the SHA-256 manifest',
        )
        # These are copied into an install directory and syntax-checked there.
        # yehbp does not source or execute them while it is downloading them.
        allowed_raw = {
            'assets/docker-auto-update/docker-auto-update.sh',
            'assets/docker-auto-update/check-compose-macs.py',
            'assets/docker-auto-update/auto-update.conf.tpl',
            'assets/docker-auto-update/docker-auto-update.service.tpl',
            'assets/docker-auto-update/docker-auto-update.timer.tpl',
            'assets/iptv/rtp2httpd.conf.tpl',
            'assets/iptv/rtp2httpd.service.tpl',
        }
        self.assertEqual(
            raw - allowed_raw,
            set(),
            'download_yehbp_asset bypasses the checked-asset helper',
        )

    def test_bundled_app_assets_are_pinned(self):
        import subprocess

        install = (REPO / 'install.sh').read_text()
        block = install.split('yehbp_expected_asset_sha256()', 1)[1].split('}', 1)[0]
        pinned = {
            rel
            for rel, _digest in re.findall(
                r'^\s*(assets/[^\s\)]+)\)\s+printf\s+\'%s\\n\'\s+"([0-9a-fA-F]{64})"\s*;;',
                block,
                re.M,
            )
        }
        subdirs = sorted(set(re.findall(r'yehbp-assets://([A-Za-z0-9._/-]+)', install)))
        self.assertTrue(subdirs, 'expected at least one yehbp-assets:// reference')
        missing = []
        for subdir in subdirs:
            r = subprocess.run(
                ['bash', '-c', f'YEHBP_SOURCE_ONLY=1 source "{REPO / "install.sh"}"; yehbp_app_asset_files "{subdir}"'],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 0, f'yehbp_app_asset_files failed for {subdir}: {r.stderr}')
            files = [line.strip() for line in r.stdout.splitlines() if line.strip()]
            self.assertTrue(files, f'no files returned for {subdir}')
            for fname in files:
                rel = f'assets/{subdir}/{fname}'
                if rel not in pinned:
                    missing.append(rel)
        self.assertEqual(missing, [], f'bundled app assets missing from SHA-256 manifest: {missing}')


if __name__ == '__main__':
    unittest.main()
