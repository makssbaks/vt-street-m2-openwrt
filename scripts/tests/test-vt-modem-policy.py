#!/usr/bin/env python3
"""Exercise the resolved Kconfig gate without an OpenWrt toolchain or hardware."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
FILES = REPO / 'package/vtmodem/files'
SCRIPT = REPO / 'scripts/apply-modem-policy.py'
spec = importlib.util.spec_from_file_location('vt_modem_policy', SCRIPT)
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


class ModemPolicyTests(unittest.TestCase):
    def setUp(self):
        self.seed = set((REPO / 'config/seed.config').read_text().splitlines())
        self.resolved = self.seed | {f'CONFIG_PACKAGE_{pkg}=y' for pkg in policy.REQUIRED}

    def test_gate_runs_after_dependency_resolution(self):
        apply = (REPO / 'scripts/apply-port.sh').read_text()
        self.assertLess(apply.index('make defconfig'), apply.index('scripts/apply-modem-policy.py'))
        with tempfile.TemporaryDirectory() as root:
            config = Path(root) / '.config'
            config.write_text('\n'.join(sorted(self.resolved)) + '\n')
            before = config.read_bytes()
            subprocess.run(['python3', str(SCRIPT), root], check=True, timeout=5)
            self.assertEqual(before, config.read_bytes())

    def test_conflicts_excluded_even_when_available_or_selected_transitively(self):
        for package in ('luci-app-5gmodem', 'luci-app-5gmodem-lite', '5gmodem-mtk-at',
                        'modemmanager', 'luci-proto-modemmanager'):
            self.assertIn(f'# CONFIG_PACKAGE_{package} is not set', self.seed)
            for value in ('y', 'm'):
                with self.subTest(package=package, option=value):
                    with self.assertRaisesRegex(ValueError, 'Unexpected modem packages'):
                        policy.check(self.resolved | {f'CONFIG_PACKAGE_{package}={value}'})

    def test_selected_package_must_be_in_image(self):
        for package in ('vtmodem', 'qmi-utils', 'uqmi', 'wwan', 'kmod-usb-net-qmi-wwan',
                        'kmod-usb-serial-option', 'curl', 'ca-bundle', 'ucode-mod-digest'):
            with self.subTest(package=package):
                config = self.resolved - {f'CONFIG_PACKAGE_{package}=y'}
                with self.assertRaisesRegex(ValueError, 'Missing VT runtime'):
                    policy.check(config | {f'CONFIG_PACKAGE_{package}=m'})

    def test_require_curl_https(self):
        for missing in ('CONFIG_LIBCURL_HTTP=y', 'CONFIG_LIBCURL_MBEDTLS=y'):
            with self.assertRaisesRegex(ValueError, 'HTTPS'):
                policy.check(self.resolved - {missing})
        with self.assertRaisesRegex(ValueError, 'HTTPS'):
            policy.check(self.resolved | {'CONFIG_LIBCURL_NOSSL=y'})

    def test_only_native_vt_workers_and_hotplug(self):
        self.assertFalse((FILES / 'usr/libexec/vtmodem-profile').exists())
        self.assertFalse((FILES / 'usr/share/vtmodem/bridge.uc').exists())
        hotplug = (FILES / 'etc/hotplug.d/usb/03_t99w175').read_text()
        self.assertNotIn('vtmodem-profile', hotplug)
        self.assertIn("network.modem.proto='t99w175qmi'", hotplug)
        for helper in ('vt-at', 'vt-sms'):
            worker = (FILES.parent / 'src' / (helper + '.c')).read_text()
            self.assertIn('#define LOCK_FILE "/tmp/vtmodem-at.lock"', worker)
            wrapper = (FILES / 'usr/bin' / (helper + '-locked')).read_text()
            self.assertIn(f'exec /usr/bin/{helper}.real "$@"', wrapper)
            self.assertNotIn('5gmodem', wrapper)


if __name__ == '__main__':
    unittest.main()
