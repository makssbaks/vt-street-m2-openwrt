#!/usr/bin/env python3
"""Configuration/launcher safety regressions. No router, network or modem access."""
from pathlib import Path
import os
import subprocess
import tempfile
import json
import unittest
R = Path(__file__).resolve().parents[2]
F = R/'package/vtmodem/files'


class StabilityTests(unittest.TestCase):
    def test_no_second_qmi_owner(self):
        seed=(R/'config/seed.config').read_text()
        profile=(R/'port/vertell-profile.mk').read_text()
        self.assertNotIn('CONFIG_PACKAGE_uqmi=y',seed)
        self.assertIn('-uqmi -wwan',profile)
        self.assertIn('+qmi-utils',(R/'package/vtmodem/Makefile').read_text())

    def test_timeout_and_rpc_explicit(self):
        seed=(R/'config/seed.config').read_text()
        for setting in ['CONFIG_BUSYBOX_CUSTOM=y','CONFIG_BUSYBOX_CONFIG_TIMEOUT=y']:
            self.assertIn(setting,seed)
        self.assertIn('+rpcd-mod-ucode',(R/'package/vtmodem/Makefile').read_text())

    def run_service_defaults(self, *, have_vnstat=True, failed=False):
        source = (F/'etc/uci-defaults/21-vt-services').read_text()
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            init = base / 'init.d'
            init.mkdir()
            log = base / 'log'
            log.touch()
            # Simulate sysupgrade with saved settings and old init scripts.
            # Nothing should access UCI or run competing modem services.
            for name in ('vnstat', 'modemmanager', '5gmodem-mm-inhibit', 'network', 'vtmodem-startup', 'uci'):
                if name == 'vnstat' and not have_vnstat:
                    continue
                cmd = (base if name == 'uci' else init) / name
                cmd.write_text(f'#!/bin/sh\nprintf "%s %s\\n" "{name}" "$*" >> "{log}"\n'
                               + ('exit 1\n' if failed else 'exit 0\n'))
                cmd.chmod(0o700)
            result = subprocess.run(['sh','-c',source.replace('/etc/init.d/',str(init)+'/')],
                                    capture_output=True,text=True,timeout=5,
                                    env={**os.environ,'PATH':str(base)+os.pathsep+os.environ['PATH']})
            return result, log.read_text().splitlines()

    def test_only_stock_vnstat_disabled_no_uci_changes(self):
        for present in (True, False):
            with self.subTest(vnstat=present):
                result, calls = self.run_service_defaults(have_vnstat=present)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(calls, ['vnstat disable'] if present else [])
        self.assertIn('procd_open_instance vnstat',(F/'etc/init.d/vtmodem-traffic').read_text())

    def test_service_disable_failure_remains_retryable(self):
        result, calls = self.run_service_defaults(failed=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ['vnstat disable'])

    def test_connection_launcher_busy_does_not_execute(self):
        source=(F/'usr/libexec/vtmodem-connection').read_text()
        with tempfile.TemporaryDirectory() as d:
            d=Path(d); source=source.replace('/var/run/vtmodem-connection',str(d/'state'))
            source=source.replace('flock -n 9','false')
            result=subprocess.run(['sh','-c',source],capture_output=True,text=True,check=True)
            self.assertEqual(json.loads(result.stdout)['error_code'],'busy')

    def test_no_network_or_modem_resets_in_helper(self):
        source=(F/'usr/share/vtmodem/connection.uc').read_text()
        for forbidden in ['AT+CFUN','AT^BAND_PREF','AT^LTE_LOCK','power_usb/value','/etc/init.d/network','qmicli','/sbin/reboot']:
            self.assertNotIn(forbidden,source)
        self.assertIn("'network.interface.modem'",source)
        self.assertIn("io.command('down')",source)
        self.assertIn("io.command('up')",source)

    def test_target_gate_is_mandatory(self):
        collect=(R/'scripts/collect-and-validate.sh').read_text()
        self.assertIn('scripts/test-vtmodem-target.sh',collect)
        self.assertLess(collect.index('scripts/test-vtmodem-target.sh'),collect.index('# Promote the candidate'))
        self.assertNotIn('|| true',collect[collect.index('bash "$REPO_DIR/scripts/test-vtmodem-target.sh"'):].splitlines()[0])


if __name__=='__main__': unittest.main()
