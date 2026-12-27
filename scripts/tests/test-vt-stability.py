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

    def test_diagnostics_require_a_confirmed_idle_interface(self):
        """Exercise the shipped worker with fake USB, AT, netifd and NAS."""
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            worker = (F/'usr/libexec/vtmodem-diagnostic').read_text().replace('vt-at ', 'fake_at ')
            for prefix in ('/tmp/', '/var/run/', '/sys/bus/usb/devices/'):
                worker = worker.replace(prefix, '$FIXTURE/')
            (base/'t99w175-hotplug.ready').write_text('1-1\n')
            (base/'1-1').mkdir()
            (base/'vtmodem').mkdir()
            log = base/'calls'
            harness = r'''
uci() { echo t99w175qmi; [ "$TEST" != bad_uci ]; }
fake_at() {
    case "$4" in
        AT+CGMM) echo T99W175; [ "$TEST" != bad_model ] ;;
        AT+CGATT?) echo '+CGATT: 0'; [ "$TEST" != bad_attach ] ;;
        *) echo reset >> "$CALLS"; exit 1 ;;
    esac
}
ifstatus() {
    echo snapshot
    [ "$TEST" != changed ] || echo 8 > "$dev"
    [ "$TEST" != bad_status ]
}
jsonfilter() {
    case "$TEST:$4" in
        wrong:@.proto) echo dhcp ;;
        *:@.proto) echo t99w175qmi ;;
        connected:@.up|pending:@.pending) echo true ;;
        missing:@.pending) return 1 ;;
        partial:@.pending) echo false; return 1 ;;
        reconnect:@.pending) if [ -s "$CALLS" ]; then echo true; else echo false; fi ;;
        *:@.pending|*:@.up) echo false ;;
        *) return 1 ;;
    esac
}
'''
            # The scan uses exec, so timeout must be an external test stub.
            stub = base/'timeout'
            stub.write_text('#!/bin/sh\necho nas >> "$CALLS"\n'
                            'case "$*" in *--nas-get-serving-system*) echo ClientIdsExhausted; exit 1 ;; esac\n')
            stub.chmod(0o700)
            for test in ('idle', 'wrong', 'bad_uci', 'bad_status', 'connected', 'pending',
                         'missing', 'partial', 'bad_model', 'bad_attach', 'changed', 'reconnect'):
                with self.subTest(test=test):
                    log.write_text('')
                    (base/'1-1/devnum').write_text('7\n')
                    action = 'recover' if test == 'reconnect' else 'scan'
                    result = subprocess.run(['sh', '-c', harness + worker, 'test', action, '1-1:7'],
                        env=dict(os.environ, PATH=d + ':' + os.environ['PATH'], CALLS=str(log), TEST=test, FIXTURE=d),
                        text=True, capture_output=True, timeout=3)
                    self.assertEqual(result.returncode == 0, test == 'idle', result.stderr)
                    reason = {'idle': '', 'bad_uci': 'PROTOCOL', 'bad_model': 'MODEL',
                              'bad_attach': 'ATTACHED_OR_UNKNOWN', 'changed': 'DEVICE_CHANGED'}
                    self.assertEqual(result.stdout.strip(), reason.get(test, 'CONNECTED_OR_UNKNOWN'))
                    self.assertEqual(log.read_text(), 'nas\n' if test in ('idle', 'reconnect') else '')
                    self.assertFalse((base/'vtmodem/reset.stamp').exists())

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
