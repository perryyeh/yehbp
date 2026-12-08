"""Tests for M4: native Mihomo subscription locking and instance detection."""
from pathlib import Path
import os
import stat
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / "assets/mihomo/native-subscription.sh"


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class NativeMihomoSubscriptionTests(unittest.TestCase):
    def _run_bash(self, body: str, env_extra=None) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        if env_extra:
            env.update(env_extra)
        script = f"""
set -u
source "{SCRIPT}"
{body}
"""
        return subprocess.run(
            ["bash", "-c", script],
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
        )

    def test_instance_running_checks_proc_cmdline_not_blind_pidof(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            proc_root = root / "proc"
            (proc_root / "self").mkdir(parents=True)
            (proc_root / "self/cmdline").write_bytes(b"bash\x00")
            (proc_root / "101").mkdir(parents=True)
            (proc_root / "101/cmdline").write_bytes(b"/usr/bin/mihomo\x00-d\x00/etc/other-mihomo\x00")
            (proc_root / "202").mkdir(parents=True)
            (proc_root / "202/cmdline").write_bytes(b"/usr/bin/mihomo\x00-d=/etc/target-mihomo/\x00")

            _write_executable(fake_bin / "pidof", "#!/bin/sh\necho '101 202'\n")

            env = {
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                "NATIVE_MIHOMO_PROC_ROOT": str(proc_root),
            }

            # Matches -d= with trailing slash normalized
            res_match = self._run_bash(
                'native_mihomo_instance_running /usr/bin/mihomo /etc/target-mihomo ""',
                env,
            )
            self.assertEqual(res_match.returncode, 0, res_match.stderr)

            # Does not blindly trust pidof when no PID matches target dir
            res_miss = self._run_bash(
                'native_mihomo_instance_running /usr/bin/mihomo /etc/missing-mihomo ""',
                env,
            )
            self.assertNotEqual(res_miss.returncode, 0)

    def test_instance_running_matches_separate_d_flag_and_wait_for_process(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            proc_root = root / "proc"
            (proc_root / "self").mkdir(parents=True)
            (proc_root / "self/cmdline").write_bytes(b"bash\x00")
            (proc_root / "303").mkdir(parents=True)
            (proc_root / "303/cmdline").write_bytes(b"/usr/bin/mihomo\x00-d\x00/etc/my-mihomo\x00")

            _write_executable(fake_bin / "pidof", "#!/bin/sh\necho '303'\n")

            env = {
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                "NATIVE_MIHOMO_PROC_ROOT": str(proc_root),
            }
            res = self._run_bash(
                'native_mihomo_wait_for_process /usr/bin/mihomo /etc/my-mihomo ""',
                env,
            )
            self.assertEqual(res.returncode, 0, res.stderr)

    def test_delete_subscription_shares_lock_and_cleans_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "mihomo"
            target.mkdir()
            conf = target / "subscription.conf"
            log = target / "subscription.log"
            lock = target / ".subscription.lock"
            conf.write_text('SUBSCRIPTION_URL="https://example.com/sub"\n', encoding="utf-8")
            log.write_text("ok\n", encoding="utf-8")

            # Pre-hold lock: delete must refuse and leave files intact
            lock.mkdir()
            res_busy = self._run_bash(
                f"""
native_mihomo_select_target() {{ NATIVE_MIHOMO_DIR="{target}"; }}
printf 'y\\n' | native_mihomo_delete_subscription
"""
            )
            self.assertNotEqual(res_busy.returncode, 0)
            self.assertTrue(conf.exists())
            self.assertTrue(lock.exists())

            # Release lock: delete succeeds and cleans up lock
            lock.rmdir()
            res_ok = self._run_bash(
                f"""
native_mihomo_select_target() {{ NATIVE_MIHOMO_DIR="{target}"; }}
printf 'y\\n' | native_mihomo_delete_subscription
"""
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
            self.assertFalse(conf.exists())
            self.assertFalse(log.exists())
            self.assertFalse(lock.exists())

    def test_manual_update_shares_lock_and_trap_cleans_on_failure_and_signal(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "mihomo"
            target.mkdir()
            conf = target / "subscription.conf"
            lock = target / ".subscription.lock"
            conf.write_text('SUBSCRIPTION_URL="https://example.com/sub"\n', encoding="utf-8")

            # 1) Pre-held lock blocks manual update
            lock.mkdir()
            res_busy = self._run_bash(
                f"""
native_mihomo_select_target() {{ NATIVE_MIHOMO_DIR="{target}"; }}
native_mihomo_require_python3() {{ return 0; }}
native_mihomo_manual_update
"""
            )
            self.assertNotEqual(res_busy.returncode, 0)
            self.assertTrue(lock.exists())
            lock.rmdir()

            # 2) Failure mid-update cleans lock via EXIT trap
            res_fail = self._run_bash(
                f"""
native_mihomo_select_target() {{ NATIVE_MIHOMO_DIR="{target}"; }}
native_mihomo_require_python3() {{ return 0; }}
download_file_with_optional_proxy() {{ return 1; }}
native_mihomo_manual_update
"""
            )
            self.assertNotEqual(res_fail.returncode, 0)
            self.assertFalse(lock.exists(), "lock directory leaked after failed update")

            # 3) Signal (TERM) inside subshell cleans lock via trap
            res_sig = self._run_bash(
                f"""
native_mihomo_select_target() {{ NATIVE_MIHOMO_DIR="{target}"; }}
native_mihomo_require_python3() {{ return 0; }}
download_file_with_optional_proxy() {{ kill -TERM $$ ; sleep 2; }}
native_mihomo_manual_update
"""
            )
            self.assertNotEqual(res_sig.returncode, 0)
            self.assertFalse(lock.exists(), "lock directory leaked after SIGTERM")


if __name__ == "__main__":
    unittest.main()
