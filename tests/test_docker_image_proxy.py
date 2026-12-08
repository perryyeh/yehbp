"""L2 regression: docker-image-proxy/pull.py digest, tag and curl timeout guards."""
import importlib.util
from pathlib import Path
import unittest

REPO = Path(__file__).resolve().parents[1]
PULL = REPO / 'assets/docker-image-proxy/pull.py'


def load_pull():
    spec = importlib.util.spec_from_file_location('yehbp_image_proxy_pull', PULL)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ImageProxyDigestTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pull = load_pull()

    def test_validate_digest_accepts_only_lowercase_sha256(self):
        digest = 'sha256:' + 'ab' * 32
        self.assertEqual(self.pull.validate_digest(digest), digest)
        for bad in ('sha256:' + 'AB' * 32, 'sha256:' + 'a' * 63, 'md5:' + 'a' * 32,
                    'sha256:' + 'g' * 64, None, 7, 'sha256: ' + 'a' * 64):
            with self.assertRaises(ValueError):
                self.pull.validate_digest(bad)

    def test_image_reference_appends_latest_when_tag_missing(self):
        self.assertEqual(self.pull.image_reference('library/nginx'), ('library/nginx', 'latest'))
        self.assertEqual(self.pull.image_reference('nginx'), ('library/nginx', 'latest'))
        self.assertEqual(self.pull.image_reference('docker.io/org/app:1.2'), ('org/app', '1.2'))
        self.assertEqual(self.pull.image_reference('busybox'), ('library/busybox', 'latest'))

    def test_normalize_repo_tag_keeps_explicit_tag_and_fills_latest(self):
        self.assertEqual(self.pull.normalize_repo_tag('nginx:1.27', '1.27'), 'nginx:1.27')
        self.assertEqual(self.pull.normalize_repo_tag('nginx', 'latest'), 'nginx:latest')
        # host:port/repo has no tag (slash follows the colon), so :latest is appended.
        self.assertEqual(self.pull.normalize_repo_tag('localhost:5000/org/app', 'latest'),
                         'localhost:5000/org/app:latest')

    def test_fetch_curl_command_carries_timeout_budget(self):
        source = PULL.read_text()
        fetch = source.split('def fetch(', 1)[1].split('def ', 1)[0]
        for flag in ("'--connect-timeout', '10'", "'--speed-limit', '1024'",
                     "'--speed-time', '30'", "'--max-time', '600'", "'--noproxy', ''"):
            self.assertIn(flag, fetch)

    def test_layer_loop_deduplicates_by_digest(self):
        body = PULL.read_text().split('downloaded = {}', 1)[1].split('config = json.loads', 1)[0]
        self.assertIn('if digest in downloaded:', body)
        self.assertIn('downloaded[digest] = path', body)
        self.assertIn("validate_digest(part['digest'])", body)


if __name__ == '__main__':
    unittest.main()
