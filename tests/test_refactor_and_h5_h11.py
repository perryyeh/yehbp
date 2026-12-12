"""Regression tests for single-file self-contained install.sh, asset loader, Docker app skeleton, and H5-H11 fixes."""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
SCRATCH = os.environ.get('TMPDIR')
INSTALL = REPO / 'install.sh'
MIHOMO_SUB = REPO / 'assets/mihomo/subscription.sh'
NATIVE_MIHOMO_SUB = REPO / 'assets/mihomo/native-subscription.sh'


def extract_function(path, name):
    text = Path(path).read_text()
    marker = name + '() {'
    start = text.index(marker)
    end = text.index('\n}\n', start) + 3
    return text[start:end]


def run_bash(script, stdin='', env=None, cwd=None):
    merged = dict(os.environ)
    if env:
        merged.update(env)
    return subprocess.run(
        ['bash', '-c', script],
        input=stdin,
        text=True,
        capture_output=True,
        errors='replace',
        timeout=15,
        env=merged,
        cwd=cwd,
    )


class ModuleLoaderTests(unittest.TestCase):
    def loader_helpers(self):
        return '\n'.join(
            extract_function(INSTALL, fn)
            for fn in (
                'yehbp_local_asset_path',
                'yehbp_sha256_file',
                'yehbp_expected_asset_sha256',
                'yehbp_verify_asset_sha256',
                'yehbp_checked_asset_path',
                'yehbp_install_checked_asset',
                'yehbp_load_asset',
                'yehbp_prefetch_image',
            )
        )

    def test_single_file_install_is_self_contained_without_assets_or_network(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            standalone = Path(box) / 'yehbp'
            shutil.copyfile(INSTALL, standalone)
            code = f'''
source "{standalone}" || exit 1
download_yehbp_asset() {{ echo UNEXPECTED_NETWORK; return 99; }}
for fn in \
    format_disk \
    optimize_journald_to_volatile \
    create_macvlan_bridge \
    yehbp_install_compose_app \
    install_portainer \
    configure_portainer_agent_secret_one \
    install_dockcheck_auto_update \
    delete_docker_container_and_image \
    migrate_docker_datadir_openwrt
do
    declare -F "$fn" >/dev/null || {{ echo "MISSING:$fn"; exit 2; }}
done
echo OK
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('OK', r.stdout)
            self.assertNotIn('UNEXPECTED', r.stdout + r.stderr)

    def test_local_repo_loads_independent_assets_without_network(self):
        code = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{REPO}"
download_yehbp_asset() {{ echo UNEXPECTED_NETWORK; return 99; }}
yehbp_load_asset "assets/mosdns/schedule.sh" "mosdns 规则计划脚本" || exit 1
declare -F mosdns_offer_rule_configuration >/dev/null || exit 2
yehbp_load_asset "assets/iptv/rtp2httpd.sh" "rtp2httpd 功能脚本" || exit 3
declare -F rtp2httpd_show_config >/dev/null || exit 4
yehbp_load_asset "assets/mihomo/subscription.sh" "Mihomo 外部订阅功能脚本" || exit 5
declare -F mihomo_subscription_add_or_replace >/dev/null || exit 6
yehbp_load_asset "assets/mihomo/native-subscription.sh" "原生 Mihomo 订阅功能脚本" || exit 7
declare -F manage_native_mihomo_subscription_menu >/dev/null || exit 8
echo OK
'''
        r = run_bash(code)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('OK', r.stdout)
        self.assertNotIn('UNEXPECTED', r.stdout + r.stderr)

    def test_standalone_binary_falls_back_to_remote_download_verifies_sha256_and_cleans_temp(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            tmp = Path(box) / 'tmp'
            tmp.mkdir()
            code = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{box}/standalone-bin"
YEHBP_ASSET_REF="main"
TMPDIR="{tmp}"
download_yehbp_asset() {{
    echo "FETCH:$1"
    cp "{REPO}/$1" "$2"
}}
yehbp_load_asset "assets/mosdns/schedule.sh" "mosdns 规则计划脚本" || exit 1
declare -F mosdns_offer_rule_configuration >/dev/null || exit 2
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(r.stdout.count('FETCH:assets/mosdns/schedule.sh'), 1)
            self.assertEqual(list(tmp.glob('yehbp-asset.*')), [])

            # Tampered remote payload must fail SHA-256 verification and clean temp file.
            tampered_code = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{box}/standalone-bin"
YEHBP_ASSET_REF="main"
TMPDIR="{tmp}"
download_yehbp_asset() {{
    printf '#!/bin/bash\\necho tampered\\n' > "$2"
}}
yehbp_load_asset "assets/mosdns/schedule.sh" "mosdns 规则计划脚本"
'''
            r_bad = run_bash(tampered_code)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn('SHA-256 校验失败', r_bad.stdout + r_bad.stderr)
            self.assertNotIn('下载失败', r_bad.stdout + r_bad.stderr)
            self.assertEqual(list(tmp.glob('yehbp-asset.*')), [])

    def test_checked_asset_prefers_local_repo_and_rejects_bad_remote(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            root = Path(box)
            dest = root / 'pull.py'
            code = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{REPO}"
download_yehbp_asset() {{ echo UNEXPECTED_NETWORK; return 99; }}
yehbp_checked_asset_path "assets/docker-image-proxy/pull.py" "{dest}" asset_path || exit 1
printf 'LOCAL:%s\\n' "$asset_path"
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn(f'LOCAL:{REPO}/assets/docker-image-proxy/pull.py', r.stdout)
            self.assertNotIn('UNEXPECTED', r.stdout + r.stderr)
            self.assertFalse(dest.exists())

            remote_dest = root / 'remote-pull.py'
            bad = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{root}/missing"
YEHBP_ASSET_DIR=""
YEHBP_ASSET_REF="main"
download_yehbp_asset() {{ printf 'tampered\\n' > "$2"; }}
yehbp_checked_asset_path "assets/docker-image-proxy/pull.py" "{remote_dest}" asset_path
'''
            r_bad = run_bash(bad)
            self.assertEqual(r_bad.returncode, 2, r_bad.stdout + r_bad.stderr)
            self.assertIn('SHA-256 校验失败', r_bad.stdout + r_bad.stderr)
            self.assertFalse(remote_dest.exists())

    def test_install_checked_asset_copies_local_file_atomically(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            root = Path(box)
            dest_dir = root / 'dest'
            dest_dir.mkdir()
            dest = dest_dir / 'macvlan-bridge.init'
            code = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{REPO}"
download_yehbp_asset() {{ echo UNEXPECTED_NETWORK; return 99; }}
yehbp_install_checked_asset "assets/openwrt/macvlan-bridge.init" "{dest}" 0755 || exit 1
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertNotIn('UNEXPECTED', r.stdout + r.stderr)
            self.assertEqual(dest.read_bytes(), (REPO / 'assets/openwrt/macvlan-bridge.init').read_bytes())
            self.assertEqual(dest.stat().st_mode & 0o777, 0o755)
            self.assertEqual(list(dest_dir.glob('.macvlan-bridge.init.*')), [])

    def test_prefetch_image_runs_local_pull_py_without_network(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            code = self.loader_helpers() + f'''
YEHBP_SCRIPT_DIR="{REPO}"
download_yehbp_asset() {{ echo UNEXPECTED_NETWORK; return 99; }}
yehbp_curl() {{ echo UNEXPECTED_CURL; return 99; }}
configured_socks5_proxy() {{ printf '%s\\n' 'socks5h://127.0.0.1:1080'; }}
docker() {{
    case "$1" in
        info) printf '%s\\n' 'linux/amd64' ;;
        image) return 0 ;;
    esac
}}
python3() {{ printf 'PY:%s\\n' "$1"; return 0; }}
yehbp_prefetch_image 'example/app:1' "{box}" || exit 1
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn(f'PY:{REPO}/assets/docker-image-proxy/pull.py', r.stdout)
            self.assertNotIn('UNEXPECTED', r.stdout + r.stderr)
            self.assertEqual(list(Path(box).glob('.yehbp-image.*')), [])


class SkeletonH10AndPwdTests(unittest.TestCase):
    def test_all_six_apps_pass_actual_container_name_and_preserve_pwd(self):
        cases = [
            ('install_librespeed', 'librespeed', 'my_speed\n'),
            ('install_adguardhome', 'adguardhome', '2\nmy_adg\n'),
            ('install_mosdns', 'mosdns', 'my_mos\nn\n'),
            ('install_mihomo', 'mihomo', '2\nmy_mihomo\n'),
            ('install_ddnsgo', 'ddnsgo', '2\nmy_ddns\n'),
            ('install_lucky', 'lucky', '2\nmy_lucky\n'),
        ]
        for fn_name, app_id, answers in cases:
            with self.subTest(app=fn_name), tempfile.TemporaryDirectory(dir=SCRATCH) as box:
                root = Path(box).resolve()
                caller_dir = root / 'caller'
                caller_dir.mkdir()
                work_dir = root / 'work'
                work_dir.mkdir()
                (work_dir / 'compose.yaml').write_text(f'services:\n  {app_id}:\n    container_name: {app_id}\n    hostname: {app_id}\n')
                (work_dir / 'compose.macvlan.yaml').write_text(f'services:\n  {app_id}:\n    container_name: {app_id}\n    hostname: {app_id}\n')
                (work_dir / 'config.macvlan.yaml').write_text('external-ui: ui\nexternal-ui-url: https://example.invalid/ui.tgz\n')
                (work_dir / 'subscription.macvlan.yaml').write_text('dns:\n  enable: true\n')
                (work_dir / 'dns.yaml').write_text('udp://198.18.0.2:53\n')
                (work_dir / 'config.yaml').write_text('log:\n  level: warn\n')
                (work_dir / 'AdGuardHome.yaml').write_text('dns:\n  upstream_dns:\n    - 10.0.1.119:53\n')

                code = f'''
source "{INSTALL}"
write_env_file() {{
    local path="$1" line; shift
    : > "$path" || return 1
    for line in "$@"; do printf '%s\\n' "$line" >> "$path" || return 1; done
}}
select_macvlan_or_exit() {{ SELECTED_MACVLAN=mv_test; }}
macvlan_ipv6_enabled() {{ return 1; }}
prompt_ipv4_last_octet() {{ echo 115; }}
calculate_ip_mac() {{ calculated_ip=192.0.2.115; calculated_ip6=; calculated_mac=02:00:00:00:00:73; calculated_gateway=192.0.2.1; }}
select_mihomo_upstream() {{ MIHOMO_ENDPOINT4=192.0.2.120:53; MIHOMO_ENDPOINT6=; }}
select_dockerapps_dir() {{ SELECTED_DOCKERAPPS_DIR="{root}"; }}
validate_compose_app_name() {{ return 0; }}
repo_stage_update() {{ WORK_DIR="{work_dir}"; TARGET_DIR="{root}/target"; BAK_DIR="{root}/bak-1"; }}
rename_compose_app_fields() {{ return 0; }}
env_require_vars() {{ return 0; }}
remove_compose_ipv6_fields() {{ return 0; }}
remove_config_ipv6_fields() {{ return 0; }}
disable_mosdns_fakeipv6() {{ return 0; }}
load_mosdns_schedule_asset() {{ :; }}
mosdns_apply_rules_enabled() {{ :; }}
mosdns_apply_my_mode() {{ :; }}
mosdns_offer_rule_configuration() {{ :; }}
install_mihomo_external_ui() {{ :; }}
sed() {{ :; }}
compose_deploy_with_repo_switch() {{ echo "DEPLOY:$1"; return 0; }}
repo_offer_delete_backup() {{ echo "BACKUP:$1|$2|$3"; }}
before_pwd="$PWD"
{fn_name} || exit 1
[ "$PWD" = "$before_pwd" ] || {{ echo "PWD_POLLUTED:$PWD"; exit 99; }}
echo "PWD_OK"
'''
                r = run_bash(code, stdin=answers, cwd=str(caller_dir))
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                expected_name = answers.splitlines()[1 if fn_name in ('install_adguardhome', 'install_mihomo', 'install_ddnsgo', 'install_lucky') else 0]
                self.assertIn(f'BACKUP:{app_id}|{root}/bak-1|{expected_name}', r.stdout)
                self.assertIn('PWD_OK', r.stdout)


class H5FormatDiskTests(unittest.TestCase):
    def run_format(self, stdin, extra_mocks='', fstab_path=None):
        code = f'''
source "{INSTALL}"
YEHBP_FSTAB_PATH="{fstab_path}"
sudo() {{ "$@"; }}
sleep() {{ :; }}
partprobe() {{ printf 'partprobe %s\\n' "$*" >> "$LOG"; }}
udevadm() {{ printf 'udevadm %s\\n' "$*" >> "$LOG"; }}
wipefs() {{ printf 'wipefs %s\\n' "$*" >> "$LOG"; }}
parted() {{ printf 'parted %s\\n' "$*" >> "$LOG"; }}
mkfs.ext4() {{ printf 'mkfs %s\\n' "$*" >> "$LOG"; }}
mount() {{ printf 'mount %s\\n' "$*" >> "$LOG"; }}
blkid() {{ echo "uuid-1234"; }}
{extra_mocks}
format_disk
'''
        return run_bash(code, stdin=stdin, env={'LOG': str(Path(fstab_path).parent / 'log')})

    def test_rejects_disk_with_mounted_partition(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            fstab = Path(box) / 'fstab'
            fstab.write_text('')
            mocks = '''
format_disk_is_block_device() { return 0; }
lsblk() {
    if [ "$1" = -rn ]; then
        printf 'sda disk \\nsda1 part /mnt/data\\n'
    fi
}
'''
            r = self.run_format('sda\ny\n', mocks, fstab)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('已挂载', r.stdout)
            self.assertFalse((Path(box) / 'log').exists())
            self.assertEqual(fstab.read_text(), '')

    def test_nvme_uses_p1_and_writes_fstab_only_after_all_steps_succeed(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            fstab = Path(box) / 'fstab'
            fstab.write_text('')
            mnt = Path(box) / 'data'
            mocks = '''
format_disk_is_block_device() { [ "$1" = "/dev/nvme0n1" ] || [ "$1" = "/dev/nvme0n1p1" ]; }
lsblk() {
    if [ "$1" = -rn ] && [ "$3" = "NAME,TYPE,MOUNTPOINT" ]; then
        printf 'nvme0n1 disk \\n'
    fi
}
'''
            r = self.run_format(f'nvme0n1\ny\n{mnt}\n', mocks, fstab)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            log = (Path(box) / 'log').read_text()
            self.assertIn('mkfs -F /dev/nvme0n1p1', log)
            self.assertIn(f'mount /dev/nvme0n1p1 {mnt}', log)
            self.assertEqual(fstab.read_text().strip(), f'UUID=uuid-1234 {mnt} ext4 defaults,nofail 0 2')

    def test_failures_in_mkfs_mount_or_blkid_never_write_fstab(self):
        for fail in ('mkfs', 'mount', 'blkid_empty', 'bad_mount_dir'):
            with self.subTest(fail=fail), tempfile.TemporaryDirectory(dir=SCRATCH) as box:
                fstab = Path(box) / 'fstab'
                fstab.write_text('')
                mnt = '/bad dir' if fail == 'bad_mount_dir' else str(Path(box) / 'mnt')
                extra = '''
format_disk_is_block_device() { [ "$1" = "/dev/sdb" ] || [ "$1" = "/dev/sdb1" ]; }
lsblk() {
    if [ "$1" = -rn ] && [ "$3" = "NAME,TYPE,MOUNTPOINT" ]; then
        printf 'sdb disk \\n'
    fi
}
'''
                if fail == 'mkfs':
                    extra += 'mkfs.ext4() { return 1; }\n'
                elif fail == 'mount':
                    extra += 'mount() { return 1; }\n'
                elif fail == 'blkid_empty':
                    extra += 'blkid() { echo ""; }\n'
                r = self.run_format(f'sdb\ny\n{mnt}\n', extra, fstab)
                self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertEqual(fstab.read_text(), '')


class H6DeleteContainerTests(unittest.TestCase):
    def test_uses_bound_image_id_protects_shared_and_system_dirs(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            root = Path(box).resolve()
            shared_dir = root / 'dockerapps' / 'stack'
            shared_dir.mkdir(parents=True)
            (shared_dir / 'keep').write_text('important')

            # Safe dir test: two containers share shared_dir, bound image ID differs from tag.
            code = f'''
source "{INSTALL}"
docker() {{
    case "$*" in
        info) return 0 ;;
        'ps -a --no-trunc --format {{{{.ID}}}}\\t{{{{.Names}}}}\\t{{{{.Image}}}}\\t{{{{.Status}}}}')
            printf 'cid1\\tapp1\\tnginx:latest\\tUp\\ncid2\\tapp2\\tredis:latest\\tUp\\n' ;;
        'ps -aq --no-trunc')
            printf 'cid1\\ncid2\\n' ;;
        'inspect -f {{{{.HostConfig.NetworkMode}}}} cid1'|'inspect -f {{{{.HostConfig.NetworkMode}}}} cid2')
            echo host ;;
        'inspect -f {{{{.Config.Image}}}} cid1')
            echo 'nginx:latest' ;;
        'inspect -f {{{{.Image}}}} cid1')
            echo 'sha256:bound-old-image' ;;
        'inspect -f {{{{.Image}}}} cid2')
            echo 'sha256:other-image' ;;
        'inspect -f {{{{.Name}}}} cid2')
            echo '/app2' ;;
        *'working_dir'*'cid1'|*'working_dir'*'cid2')
            echo '{shared_dir}' ;;
        'rm -f cid1')
            echo 'RM_CONTAINER:cid1' >> "{root}/calls" ;;
        'image rm -f sha256:bound-old-image')
            echo 'RM_IMAGE:sha256:bound-old-image' >> "{root}/calls" ;;
        'image inspect'*)
            echo 'UNEXPECTED_TAG_INSPECT' >&2; return 99 ;;
        *) return 0 ;;
    esac
}}
delete_docker_container_and_image
'''
            r = run_bash(code, stdin='1\n3\ny\n')
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            calls = (root / 'calls').read_text()
            self.assertIn('RM_CONTAINER:cid1', calls)
            self.assertIn('RM_IMAGE:sha256:bound-old-image', calls)
            self.assertTrue((shared_dir / 'keep').exists(), 'shared compose_dir must not be deleted')
            self.assertIn('共享同一 Compose 目录', r.stdout)

    def test_is_safe_compose_dir_rejects_critical_and_dockerapps_root(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            root = Path(box).resolve()
            dockerapps = root / 'dockerapps'
            app = dockerapps / 'myapp'
            app.mkdir(parents=True)
            link = root / 'link'
            link.symlink_to(app)
            code = f'''
source "{INSTALL}"
HOME="{root}"
for bad in "/" "/etc" "/root" "/var" "/usr" "/tmp" "{root}" "{dockerapps}" "{link}"; do
    if is_safe_compose_dir_to_delete "$bad"; then
        echo "BAD_ACCEPTED:$bad"
        exit 1
    fi
done
is_safe_compose_dir_to_delete "{app}" || {{ echo "SAFE_REJECTED"; exit 2; }}
echo ALL_OK
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('ALL_OK', r.stdout)


class H7MacvlanBridgeSysctlAndLocalsTests(unittest.TestCase):
    def test_vlan_parent_dots_converted_to_slashes_and_no_global_leaks(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            bin_dir = Path(box) / 'bin'
            sysd_dir = Path(box) / 'systemd'
            bin_dir.mkdir()
            sysd_dir.mkdir()
            code = (
                '\n'.join(extract_function(INSTALL, fn) for fn in ('ipv4_to_int', 'mask_from_len', 'cidr_last_usable_ipv4', 'ip_to_mac'))
                + f'\nsource "{INSTALL}"\n'
                + f'''
YEHBP_BRIDGE_BIN_DIR="{bin_dir}"
YEHBP_SYSTEMD_DIR="{sysd_dir}"
is_openwrt() {{ return 1; }}
select_macvlan_or_exit() {{ SELECTED_MACVLAN=macvlan_eth0_88; return 0; }}
sudo() {{ "$@"; }}
systemctl() {{ return 0; }}
docker() {{
    case "$1 $2" in
        'network inspect')
            printf '%s\\n' '[{{"Options":{{"parent":"eth0.88"}},"IPAM":{{"Config":[{{"Subnet":"192.0.2.0/24","IPRange":"192.0.2.128/25"}}]}}}}]' ;;
        'ps -a') return 0 ;;
    esac
}}
parent_if=SENTINEL_PARENT
bridge_if=SENTINEL_BRIDGE
FAKE_IP_GW=SENTINEL_GW
create_macvlan_bridge || exit 1
[ "$parent_if" = SENTINEL_PARENT ] || {{ echo "LEAK_PARENT:$parent_if"; exit 10; }}
[ "$bridge_if" = SENTINEL_BRIDGE ] || {{ echo "LEAK_BRIDGE:$bridge_if"; exit 11; }}
[ "$FAKE_IP_GW" = SENTINEL_GW ] || {{ echo "LEAK_GW:$FAKE_IP_GW"; exit 12; }}
echo "NO_LEAKS"
'''
            )
            r = run_bash(code, stdin='y\n')
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('NO_LEAKS', r.stdout)
            script_text = (bin_dir / 'macvlan_eth0_88.sh').read_text()
            self.assertIn('sysctl -w "net.ipv4.conf.eth0/88.arp_ignore=1"', script_text)
            self.assertIn('sysctl -w "net.ipv4.conf.eth0/88.arp_announce=2"', script_text)
            self.assertIn('sysctl -w "net.ipv4.conf.eth0/88.rp_filter=0"', script_text)
            self.assertNotIn('net.ipv4.conf.eth0.88.', script_text)


class H8UmaskIsolationTests(unittest.TestCase):
    def test_portainer_secret_preserves_caller_umask(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            comp_dir = Path(box) / 'portainer'
            comp_dir.mkdir()
            comp_file = comp_dir / 'compose.yaml'
            comp_file.write_text('services:\n  portainer:\n    container_name: portainer\n    image: portainer/portainer-ce:lts\n')
            code = f'''
source "{INSTALL}"
PORTAINER_AGENT_SECRET="my-secret-value"
docker() {{
    case "$*" in
        *'working_dir'*) echo '{comp_dir}' ;;
        *'config_files'*) echo '{comp_file}' ;;
        *'com.docker.compose.service'*) echo 'portainer' ;;
        *'com.docker.compose.project"'*) echo 'portainer' ;;
        'compose version') return 0 ;;
        'compose '*) return 0 ;;
        *'State.Running'*) echo 'true' ;;
        *'Config.Env'*) echo 'AGENT_SECRET=my-secret-value' ;;
    esac
}}
umask 0022
before="$(umask)"
configure_portainer_agent_secret_one cid1 portainer || exit 1
after="$(umask)"
[ "$before" = "$after" ] || {{ echo "UMASK_LEAK:$before->$after"; exit 99; }}
echo "UMASK_OK:$after"
'''
            r = run_bash(code)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('UMASK_OK:0022', r.stdout)
            self.assertEqual(stat.S_IMODE((comp_dir / '.env').stat().st_mode), 0o600)

    def test_mihomo_and_native_subscription_preserve_caller_umask(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            target = Path(box) / 'mihomo'
            target.mkdir()
            (target / 'config.yaml').write_text('mixed-port: 7890\n')
            code1 = f'''
source "{MIHOMO_SUB}"
mihomo_subscription_select_target() {{ MIHOMO_SUBSCRIPTION_CONTAINER=m1; MIHOMO_SUBSCRIPTION_DIR="{target}"; MIHOMO_SUBSCRIPTION_MODE=macvlan; }}
mihomo_subscription_enable_runtime() {{ return 0; }}
mihomo_subscription_install_scheduler() {{ return 0; }}
mihomo_subscription_install_script() {{ return 0; }}
mihomo_subscription_run_update() {{ return 0; }}
mihomo_subscription_remove_legacy_timer() {{ return 0; }}
umask 0022
before="$(umask)"
mihomo_subscription_add_or_replace || exit 1
after="$(umask)"
[ "$before" = "$after" ] || {{ echo "UMASK_LEAK:$before->$after"; exit 99; }}
echo "UMASK_OK"
'''
            r1 = run_bash(code1, stdin='https://example.invalid/sub.yaml\n0\nn\n')
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn('UMASK_OK', r1.stdout)
            self.assertEqual(stat.S_IMODE((target / 'subscription.conf').stat().st_mode), 0o600)

            native_dir = Path(box) / 'native'
            native_dir.mkdir()
            code2 = f'''
source "{NATIVE_MIHOMO_SUB}"
native_mihomo_select_target() {{ NATIVE_MIHOMO_DIR="{native_dir}"; NATIVE_MIHOMO_BIN=/bin/true; }}
native_mihomo_require_python3() {{ return 0; }}
umask 0022
before="$(umask)"
native_mihomo_add_or_replace || exit 1
after="$(umask)"
[ "$before" = "$after" ] || {{ echo "UMASK_LEAK:$before->$after"; exit 99; }}
echo "UMASK_OK"
'''
            r2 = run_bash(code2, stdin='https://example.invalid/sub.yaml\n')
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn('UMASK_OK', r2.stdout)
            self.assertEqual(stat.S_IMODE((native_dir / 'subscription.conf').stat().st_mode), 0o600)


class H9JournaldVolatileTests(unittest.TestCase):
    def _run_journald(self, root, restart_rc=0, has_analyze=True, analyze_storage='volatile'):
        conf = root / 'journald.conf'
        conf.write_text('[Journal]\nStorage=auto\n')
        dropin_dir = root / 'journald.conf.d'
        journal_dir = root / 'journal'
        journal_dir.mkdir()
        (journal_dir / 'system.journal').write_text('old-logs')

        # Override EUID check via temp file so bash -c argv stays well under Linux MAX_ARG_STRLEN.
        patched_install = root / 'install_patched.sh'
        patched_install.write_text(INSTALL.read_text().replace('${EUID:-$(id -u)}', '0'))
        analyze_mock = (
            f'systemd-analyze() {{ printf "[Journal]\\nStorage={analyze_storage}\\n"; }}\n'
            if has_analyze else
            'command() { if [ "$1" = -v ] && [ "$2" = systemd-analyze ]; then return 1; fi; builtin command "$@"; }\n'
        )
        code = f'''
YEHBP_SOURCE_ONLY=1
source "{patched_install}"
YEHBP_JOURNALD_CONF="{conf}"
YEHBP_JOURNALD_DROPIN_DIR="{dropin_dir}"
YEHBP_JOURNALD_PERSISTENT_DIR="{journal_dir}"
systemctl() {{
    if [ "$1" = restart ]; then return {restart_rc}; fi
    return 0
}}
journalctl() {{ echo "Archived and active journals take up 8.0M in the file system."; }}
{analyze_mock}
optimize_journald_to_volatile
'''
        return run_bash(code), conf, dropin_dir, journal_dir

    def test_success_verifies_effective_storage_without_false_disk_usage_warning(self):
        for has_analyze in (True, False):
            with self.subTest(has_analyze=has_analyze), tempfile.TemporaryDirectory(dir=SCRATCH) as box:
                r, _conf, dropin_dir, journal_dir = self._run_journald(Path(box), has_analyze=has_analyze)
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertIn('✅ journald 已切换为内存日志', r.stdout)
                self.assertNotIn('⚠️ 警告', r.stdout)
                self.assertFalse(journal_dir.exists())
                self.assertTrue((dropin_dir / 'volatile.conf').exists())
                self.assertEqual(list(Path(box).glob('journal.bak-*')), [])

    def test_restart_failure_rolls_back_dropin_and_restores_journal_dir(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            r, _conf, dropin_dir, journal_dir = self._run_journald(Path(box), restart_rc=1)
            self.assertNotEqual(r.returncode, 0)
            self.assertFalse((dropin_dir / 'volatile.conf').exists())
            self.assertTrue((journal_dir / 'system.journal').exists())
            self.assertEqual((journal_dir / 'system.journal').read_text(), 'old-logs')


class H11MihomoTemplateValidationTests(unittest.TestCase):
    def test_validates_without_pyyaml_and_rejects_bad_templates(self):
        with tempfile.TemporaryDirectory(dir=SCRATCH) as box:
            root = Path(box)
            # Shadow yaml module so `import yaml` raises ModuleNotFoundError.
            no_yaml_hook = root / 'noyaml'
            no_yaml_hook.mkdir()
            (no_yaml_hook / 'yaml.py').write_text('raise ModuleNotFoundError("No module named \'yaml\'")\n')

            valid_tpl = root / 'valid.yaml'
            valid_tpl.write_text('---\n# mihomo override\nmixed-port: 7890\ndns:\n  enable: true\n  nameserver:\n    - 223.5.5.5\n')

            env = {'PYTHONPATH': str(no_yaml_hook)}
            r_ok = run_bash(f'source "{MIHOMO_SUB}"; mihomo_subscription_validate_replace_template "{valid_tpl}"', env=env)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

            bad_samples = {
                'html': '<!DOCTYPE html><html><body>Not Found</body></html>\n',
                '404': '404: Not Found\n',
                'sequence': '- item1\n- item2\n',
                'empty': '   \n# only comments\n',
                'tab': 'dns:\n\tenable: true\n',
            }
            for label, content in bad_samples.items():
                with self.subTest(bad=label):
                    bad_file = root / f'{label}.yaml'
                    bad_file.write_text(content)
                    r_bad = run_bash(f'source "{MIHOMO_SUB}"; mihomo_subscription_validate_replace_template "{bad_file}"', env=env)
                    self.assertNotEqual(r_bad.returncode, 0, label)


if __name__ == '__main__':
    unittest.main()
