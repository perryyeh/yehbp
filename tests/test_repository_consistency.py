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
        readme = (REPO / 'README.md').read_text()
        table = readme.split('## ⚙️ 脚本菜单说明', 1)[1].split('## 🚀 使用方法', 1)[0]
        documented = set(re.findall(r'^\| (\d+)\s*(?:\||/)', table, re.M))
        self.assertTrue(entries, 'no menu entries found')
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
        self.assertGreaterEqual(len(entries), 12, 'expected at least 12 pinned assets')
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


if __name__ == '__main__':
    unittest.main()
