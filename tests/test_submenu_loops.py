"""Interactive submenus stay in their loop until 0/empty/EOF."""
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
INSTALL = (REPO / "install.sh").read_text()
NATIVE = (REPO / "assets/mihomo/native-subscription.sh").read_text()

SUBMENU_PROMPTS = {
    "19 mosdns": ("install.sh", "mosdns_menu"),
    "21 Mihomo 外部订阅": ("install.sh", "manage_mihomo_subscription_menu"),
    "65 Dockcheck": ("install.sh", "manage_dockcheck_auto_update"),
    "66 Dockcheck 手动检查": ("install.sh", "run_dockcheck_auto_update_once"),
    "80 rtp2httpd": ("install.sh", "manage_rtp2httpd_menu"),
    "89 SOCKS5 代理": ("install.sh", "manage_socks5_proxy"),
    "22 原生 Mihomo 订阅": ("native-subscription.sh", "manage_native_mihomo_subscription_menu"),
}


def function(text, name):
    start = text.index(name + "() {")
    return text[start:text.index("\n}\n", start) + 3]


def run(code, stdin="", timeout=20):
    return subprocess.run(["/bin/bash", "-c", code], input=stdin, text=True,
                          capture_output=True, timeout=timeout)


class SubmenuLoopSourceTests(unittest.TestCase):
    def test_each_submenu_loops_with_contextual_prompt(self):
        for label, (source, name) in SUBMENU_PROMPTS.items():
            text = INSTALL if source == "install.sh" else NATIVE
            with self.subTest(menu=name):
                body = function(text, name)
                self.assertIn("while true; do", body)
                self.assertIn(f'"[{label}] 请输入要操作的序号（0 返回主菜单）: "', body)
                self.assertIn('read -r -p "[%s]' % label, body)
                self.assertIn("↩️ 已返回主菜单。", body)
                self.assertIn("❌ 无效选项，请重新输入。", body)
                self.assertIn('return "$rc"', body)
                self.assertIn('rc=$?', body)

    def test_main_menu_prompt_is_labeled(self):
        self.assertIn('read -r -p "[主菜单] 请选择功能（0 显示菜单，99 退出）：" choice',
                      INSTALL)

    def test_run_dockcheck_auto_update_once_keeps_guard_outside_loop(self):
        body = function(INSTALL, "run_dockcheck_auto_update_once")
        guard = body.index('需要 root 权限')
        lookup = body.index('find_dockcheck_auto_update_base')
        loop = body.index("while true; do")
        self.assertLess(guard, loop)
        self.assertLess(lookup, loop)


class DockcheckSubmenuLoopTests(unittest.TestCase):
    STUBS = """
show_dockcheck_auto_update_status() { echo ACTION-status; }
install_dockcheck_auto_update() { echo ACTION-install; }
cleanup_dockcheck_auto_update() { echo ACTION-cleanup; }
sync_dockcheck_auto_update_components() { echo ACTION-sync; }
manage_dockcheck_auto_update
"""

    def code(self):
        return function(INSTALL, "manage_dockcheck_auto_update") + self.STUBS

    def test_consecutive_actions_stay_in_submenu(self):
        result = run(self.code(), "1\n1\n0\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("ACTION-status"), 2)
        self.assertEqual(result.stdout.count("----------------------------"), 2)
        self.assertEqual(result.stdout.count("🛠️ 安装/设置/删除/升级 Dockcheck"), 3)
        self.assertTrue(result.stdout.rstrip().endswith("↩️ 已返回主菜单。"))

    def test_invalid_option_stays_in_submenu(self):
        result = run(self.code(), "9\n4\n0\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("❌ 无效选项，请重新输入。"), 1)
        self.assertIn("ACTION-sync", result.stdout)
        self.assertTrue(result.stdout.rstrip().endswith("↩️ 已返回主菜单。"))

    def test_empty_input_returns_to_main_menu(self):
        result = run(self.code(), "\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("↩️ 已返回主菜单。", result.stdout)
        self.assertNotIn("ACTION-", result.stdout)

    def test_eof_exits_cleanly_after_action(self):
        result = run(self.code(), "1\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("ACTION-status"), 1)
        self.assertIn("↩️ 已返回主菜单。", result.stdout)

    def test_eof_on_first_prompt_exits_cleanly(self):
        result = run(self.code(), "")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("↩️ 已返回主菜单。", result.stdout)
        self.assertEqual(result.stdout.count("🛠️ 安装/设置/删除/升级 Dockcheck"), 1)


class DockcheckManualSubmenuLoopTests(unittest.TestCase):
    def code(self, log, base):
        body = function(INSTALL, "run_dockcheck_auto_update_once")
        body = body.replace('"${EUID:-$(id -u)}"', '"0"')
        return body + f'''
find_dockcheck_auto_update_base() {{ echo FIND >> "{log}"; echo "{base}"; }}
run_dockcheck_manual_action() {{ echo "ACTION:$*"; }}
run_dockcheck_auto_update_once
'''

    def test_base_lookup_and_root_guard_stay_outside_loop(self):
        with tempfile.TemporaryDirectory() as box:
            log = Path(box) / "log"
            result = run(self.code(log, box), "2\n2\n0\n")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(log.read_text().splitlines(), ["FIND"])
            self.assertEqual(result.stdout.count("安装目录：" + box), 3)
            self.assertEqual(result.stdout.count("--check-only"), 2)
            self.assertTrue(result.stdout.rstrip().endswith("↩️ 已返回主菜单。"))

    def test_invalid_option_stays_in_action_loop(self):
        with tempfile.TemporaryDirectory() as box:
            log = Path(box) / "log"
            result = run(self.code(log, box), "9\n2\n0\n")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("❌ 无效选项，请重新输入。", result.stdout)
            self.assertEqual(result.stdout.count("--check-only"), 1)

    def test_non_root_still_returns_immediately(self):
        body = function(INSTALL, "run_dockcheck_auto_update_once")
        # Force a non-root effective UID so the guard behaves the same when tests run as root.
        body = body.replace('"${EUID:-$(id -u)}"', '"1000"')
        code = body + '''
find_dockcheck_auto_update_base() { echo UNEXPECTED-LOOKUP; return 0; }
run_dockcheck_manual_action() { echo UNEXPECTED-ACTION; }
run_dockcheck_auto_update_once
'''
        result = run(code, "2\n")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("需要 root 权限", result.stdout)
        self.assertNotIn("请输入要操作的序号", result.stdout)
        self.assertNotIn("UNEXPECTED", result.stdout)


class OtherSubmenuLoopTests(unittest.TestCase):
    def test_mosdns_loads_schedule_asset_only_for_valid_action(self):
        code = function(INSTALL, "mosdns_menu") + """
install_mosdns() { echo ACTION-install; }
load_mosdns_schedule_asset() { echo ACTION-load; }
mosdns_configure_existing() { echo ACTION-configure; }
mosdns_menu
"""
        invalid = run(code, "9\n0\n")
        self.assertEqual(invalid.returncode, 0, invalid.stdout + invalid.stderr)
        self.assertIn("❌ 无效选项，请重新输入。", invalid.stdout)
        self.assertNotIn("ACTION-load", invalid.stdout)
        valid = run(code, "2\n0\n")
        self.assertEqual(valid.returncode, 0, valid.stdout + valid.stderr)
        self.assertIn("ACTION-load", valid.stdout)
        self.assertIn("ACTION-configure", valid.stdout)

    def test_external_mihomo_subscription_loads_asset_only_for_valid_action(self):
        code = function(INSTALL, "manage_mihomo_subscription_menu") + """
load_mihomo_subscription_asset() { echo ACTION-load; }
mihomo_subscription_show_log() { echo ACTION-log; }
mihomo_subscription_add_or_replace() { echo ACTION-add; }
mihomo_subscription_manual_update() { echo ACTION-update; }
mihomo_subscription_delete() { echo ACTION-delete; }
manage_mihomo_subscription_menu
"""
        invalid = run(code, "9\n0\n")
        self.assertEqual(invalid.returncode, 0, invalid.stdout + invalid.stderr)
        self.assertNotIn("ACTION-load", invalid.stdout)
        valid = run(code, "4\n0\n")
        self.assertEqual(valid.returncode, 0, valid.stdout + valid.stderr)
        self.assertIn("ACTION-load", valid.stdout)
        self.assertIn("ACTION-log", valid.stdout)

    def test_socks5_menu_refreshes_proxy_status_each_iteration(self):
        with tempfile.TemporaryDirectory() as box:
            counter = Path(box) / "counter"
            conf = Path(box) / "proxy.conf"
            code = function(INSTALL, "manage_socks5_proxy") + f"""
SOCKS5_PROXY_CONFIG="{conf}"
configured_socks5_proxy() {{
    c=$(cat "{counter}" 2>/dev/null || echo 0); c=$((c + 1)); echo "$c" > "{counter}"
    echo "socks5h://127.0.0.1:${{c}}080"
}}
normalize_socks5_proxy() {{ echo "$1"; }}
manage_socks5_proxy
"""
            result = run(code, "9\n0\n")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("❌ 无效选项，请重新输入。", result.stdout)
            self.assertIn("当前代理：socks5h://127.0.0.1:1080", result.stdout)
            self.assertIn("当前代理：socks5h://127.0.0.1:2080", result.stdout)

    def test_socks5_invalid_address_keeps_submenu(self):
        with tempfile.TemporaryDirectory() as box:
            conf = Path(box) / "proxy.conf"
            code = function(INSTALL, "manage_socks5_proxy") + f"""
SOCKS5_PROXY_CONFIG="{conf}"
configured_socks5_proxy() {{ :; }}
normalize_socks5_proxy() {{ return 1; }}
manage_socks5_proxy
"""
            result = run(code, "1\nbad host\n0\n")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("地址无效", result.stdout)
            self.assertIn("↩️ 已返回主菜单。", result.stdout)
            self.assertFalse(conf.exists())

    def test_socks5_failure_before_eof_keeps_nonzero_exit(self):
        with tempfile.TemporaryDirectory() as box:
            conf = Path(box) / "proxy.conf"
            base_code = function(INSTALL, "manage_socks5_proxy") + f"""
SOCKS5_PROXY_CONFIG="@CONFIG@"
configured_socks5_proxy() {{ :; }}
normalize_socks5_proxy() {{ echo "$1"; }}
manage_socks5_proxy
"""
            invalid = run(base_code.replace("@CONFIG@", str(conf)).replace(
                'normalize_socks5_proxy() { echo "$1"; }', "normalize_socks5_proxy() { return 1; }"),
                "1\nbad host\n")
            self.assertEqual(invalid.returncode, 1, invalid.stdout + invalid.stderr)
            self.assertFalse(conf.exists())

            # 写入失败：目标路径是目录，printf 重定向失败后 EOF 仍应返回非零。
            target = Path(box) / "as-dir"
            target.mkdir()
            unwritable = run(base_code.replace("@CONFIG@", str(target)), "1\n127.0.0.1:1080\n")
            self.assertEqual(unwritable.returncode, 1, unwritable.stdout + unwritable.stderr)

    def test_asset_load_failure_before_eof_keeps_nonzero_exit(self):
        for name, loader, stdin in [
            ("mosdns_menu", "load_mosdns_schedule_asset", "2\n"),
            ("manage_rtp2httpd_menu", "load_rtp2httpd_asset", "1\n"),
            ("manage_mihomo_subscription_menu", "load_mihomo_subscription_asset", "1\n"),
        ]:
            with self.subTest(menu=name):
                code = function(INSTALL, name) + f"""
{loader}() {{ return 7; }}
mosdns_configure_existing() {{ echo UNEXPECTED-configure; }}
rtp2httpd_show_config() {{ echo UNEXPECTED-show; }}
mihomo_subscription_add_or_replace() {{ echo UNEXPECTED-add; }}
{name}
"""
                result = run(code, stdin)
                self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
                self.assertIn("❌ 外部脚本加载失败。", result.stdout)
                self.assertIn("↩️ 已返回主菜单。", result.stdout)
                self.assertNotIn("UNEXPECTED", result.stdout)

    def test_native_mihomo_submenu_loops_and_keeps_platform_check_outside(self):
        code = function(NATIVE, "manage_native_mihomo_subscription_menu") + """
PLATFORM=openwrt
native_mihomo_add_or_replace() { echo ACTION-add; }
native_mihomo_manual_update() { echo ACTION-update; }
native_mihomo_delete_subscription() { echo ACTION-delete; }
native_mihomo_show_status() { echo ACTION-status; }
manage_native_mihomo_subscription_menu
"""
        invalid = run(code, "9\n3\n0\n")
        self.assertEqual(invalid.returncode, 0, invalid.stdout + invalid.stderr)
        self.assertIn("❌ 无效选项，请重新输入。", invalid.stdout)
        self.assertIn("ACTION-delete", invalid.stdout)
        self.assertIn("↩️ 已返回主菜单。", invalid.stdout)
        eof = run(code, "1\n")
        self.assertEqual(eof.returncode, 0, eof.stdout + eof.stderr)
        self.assertIn("ACTION-add", eof.stdout)
        self.assertIn("↩️ 已返回主菜单。", eof.stdout)

        non_openwrt = function(NATIVE, "manage_native_mihomo_subscription_menu") + """
PLATFORM=debian
manage_native_mihomo_subscription_menu
"""
        blocked = run(non_openwrt, "1\n")
        self.assertEqual(blocked.returncode, 0, blocked.stdout + blocked.stderr)
        self.assertIn("仅支持 OpenWrt procd", blocked.stdout)
        self.assertNotIn("请输入要操作的序号", blocked.stdout)


class MainLoopPromptTests(unittest.TestCase):
    def code(self):
        tail = INSTALL[INSTALL.index("# ========== 主循环 =========="):]
        return tail

    def test_main_loop_returns_to_prompt_after_submenu(self):
        code = self.code().replace('if [ "${YEHBP_SOURCE_ONLY:-0}" != "1" ]',
                                   'install_dependencies() { return 0; }\n'
                                   'show_menu() { echo MENU; }\n'
                                   'mosdns_menu() { echo IN-MOSDNS; return 0; }\n'
                                   'if [ "${YEHBP_SOURCE_ONLY:-0}" != "1" ]', 1)
        # Bash only prints read -p prompts on a terminal, so the labeled prompt is asserted
        # statically in SubmenuLoopSourceTests; here the loop behaviour itself is exercised.
        result = run(code, "19\n0\n99\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("IN-MOSDNS", result.stdout)
        self.assertEqual(result.stdout.count("MENU"), 2)
        self.assertIn("退出脚本。", result.stdout)


if __name__ == "__main__":
    unittest.main()
