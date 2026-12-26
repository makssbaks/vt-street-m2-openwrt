#!/usr/bin/env python3
"""Negative cases for the final firmware inventory/dependency gate."""
import importlib.util
from pathlib import Path
import struct
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
script = Path(__file__).resolve().parents[1] / 'validate-vt-runtime.py'
spec = importlib.util.spec_from_file_location('vt_runtime', script)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for rel in m.REQUIRED:
            p = self.root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text('fixture')
        header = bytearray(52)
        header[:7] = b'\x7fELF\x01\x01\x01'
        struct.pack_into('<H', header, 18, 8)
        self.header = bytes(header)
        self.app = self.root/'usr/bin/unit-app'
        self.app.write_bytes(self.header)

    def test_required_and_mips(self):
        with patch.object(m.subprocess, 'run', return_value=SimpleNamespace(stdout='')):
            self.assertEqual(m.validate(self.root), (1, 0))

    def test_missing_rpc_interpreter_rejected(self):
        (self.root/'usr/lib/rpcd/ucode.so').unlink()
        with self.assertRaisesRegex(ValueError, 'Missing required'):
            m.validate(self.root)

    def test_missing_modem_and_forwarding_dependencies_rejected(self):
        for rel in ('sbin/uqmi', 'usr/bin/lpac', 'usr/lib/lpac', 'usr/bin/curl',
                    'etc/ssl/certs/ca-certificates.crt', 'usr/lib/ucode/digest.so'):
            with self.subTest(path=rel):
                p = self.root / rel
                p.unlink()
                with self.assertRaisesRegex(ValueError, 'Missing required'):
                    m.validate(self.root)
                p.touch()

    def test_legacy_components_rejected_even_without_autostart(self):
        for rel in (
            'usr/sbin/ModemManager', 'usr/bin/mmcli',
            'usr/share/dbus-1/system-services/org.freedesktop.ModemManager1.service',
            'usr/share/luci/menu.d/luci-app-5gmodem.json',
            'usr/share/5gmodem', 'www/luci-static/resources/view/modem5g',
            'etc/config/5gmodem', 'etc/hotplug.d/usb/71-5gmodem-resolve',
            'usr/share/vtmodem/bridge.uc', 'usr/libexec/vtmodem-profile',
        ):
            with self.subTest(path=rel):
                p = self.root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.touch()
                with self.assertRaisesRegex(ValueError, 'Unexpected modem|conflicting client'):
                    m.validate(self.root)
                p.unlink()

    def test_dangling_legacy_links_rejected(self):
        rc = self.root / 'etc/rc.d'
        rc.mkdir()
        for service in ('modemmanager', '5gmodem-mm-inhibit', '5gmodem-sessionwatch'):
            with self.subTest(service=service):
                link = rc / ('S95' + service)
                link.symlink_to('../init.d/' + service)
                with self.assertRaisesRegex(ValueError, 'Unexpected modem'):
                    m.validate(self.root)
                link.unlink()

    def test_host_binary_rejected(self):
        header = bytearray(self.header)
        struct.pack_into('<H', header, 18, 62)
        self.app.write_bytes(header)
        with self.assertRaisesRegex(ValueError, 'architecture'):
            m.validate(self.root)

    def test_missing_shared_library_rejected(self):
        with patch.object(m.subprocess, 'run', return_value=SimpleNamespace(stdout=' 0x1 (NEEDED) Shared library: [libunit.so]\n')):
            with self.assertRaisesRegex(ValueError, 'missing library libunit.so'):
                m.validate(self.root)

    def test_relative_link_cannot_resolve_to_host(self):
        link = self.root / 'usr/bin/qmicli'
        link.unlink()
        link.symlink_to('../../../some-host-file')
        with self.assertRaisesRegex(ValueError, 'outside firmware'):
            m.validate(self.root)

    def test_component_link_is_target_relative(self):
        (self.root/'opt').mkdir()
        (self.root/'opt/tools').symlink_to('/usr/bin')
        self.assertEqual(m.resolved(self.root, self.root/'opt/tools/qmicli'),
                         self.root/'usr/bin/qmicli')

    def test_target_absolute_link(self):
        lib = self.root/'lib'
        lib.mkdir(exist_ok=True)
        (lib/'libunit-real.so').write_bytes(self.header)
        (lib/'libunit.so').symlink_to('/lib/libunit-real.so')
        def readelf(args, **kwargs):
            return SimpleNamespace(stdout=' 0x1 (NEEDED) Shared library: [libunit.so]\n' if args[-1].endswith('unit-app') else '')
        with patch.object(m.subprocess, 'run', side_effect=readelf):
            self.assertEqual(m.validate(self.root), (2, 1))



class LpacTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location('vt_lpac', script.with_name('vt-lpac.py'))
        self.lpac = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.lpac)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in ['usr/lib/libqmi-glib.so.5', 'usr/lib/lpac', 'usr/bin/lpac']:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()

    def test_require_complete_collection(self):
        config = self.root / '.config'
        seed = (script.parents[1] / 'config/seed.config').read_text()
        config.write_text(seed + '\nCONFIG_PACKAGE_uqmi=y\nCONFIG_PACKAGE_qmi-utils=y\n')
        self.lpac.config(self.root)
        config.write_text(config.read_text().replace('COLLECTION_FULL', 'COLLECTION_BASIC'))
        with self.assertRaisesRegex(ValueError, 'LIBQMI_COLLECTION_FULL'):
            self.lpac.config(self.root)

    def test_mips_plt_and_versions(self):
        table = """
  9: 004031c0  0 FUNC GLOBAL DEFAULT [MIPS PLT] UND qmi_client_uim_send_apdu@QMI_1 (2)
 10: 00403210  0 FUNC GLOBAL DEFAULT  13 qmi_client_uim_send_apdu@@QMI_1
 11: 00403220  0 FUNC GLOBAL HIDDEN   13 qmi_client_uim_unavailable
"""
        with patch.object(self.lpac.subprocess, 'check_output', return_value=table):
            for imports in (True, False):
                self.assertEqual(self.lpac.uim_symbols('fixture', imports),
                                 {'qmi_client_uim_send_apdu'})

    def test_sectionless_dynamic_elf(self):
        # Model sstrip without needing the OpenWrt toolchain in the host job.
        lib = self.root / 'usr/lib'
        exports = lib / 'libqmi-glib.so.5'
        app = lib / 'lpac'
        names = sorted(self.lpac.REQUIRED)
        definitions = ''.join(f'void {n}(void) {{}}\n' for n in names)
        program = ''.join(f'extern void {n}(void);\n' for n in names)
        program += 'int main(void) {' + ''.join(f'{n}();' for n in names) + 'return 0;}'
        subprocess.run(['cc', '-shared', '-fPIC', '-x', 'c', '-', '-o', str(exports)],
                       input=definitions, text=True, check=True)
        subprocess.run(['cc', '-x', 'c', '-', '-L' + str(lib), '-l:libqmi-glib.so.5',
                        '-o', str(app)], input=program, text=True, check=True)
        for path in (app, exports):
            data = bytearray(path.read_bytes())
            offset, width, sizes = {1: (32, 4, 46), 2: (40, 8, 58)}[data[4]]
            data[offset:offset + width] = bytes(width)  # e_shoff
            data[sizes:sizes + 6] = bytes(6)  # e_shentsize, e_shnum, e_shstrndx
            path.write_bytes(data)
        self.lpac.check(self.root)

    def test_uim_dependency_gate(self):
        names = self.lpac.REQUIRED | {'qmi_message_uim_get_card_status_output_get_result'}

        def table(symbols, index):
            return '\n'.join(f'  1: 00000000 0 FUNC GLOBAL DEFAULT {index} {name}@QMI_1.0'
                             for name in symbols)

        def verify(imports, exports):
            with patch.object(self.lpac.subprocess, 'check_output',
                              side_effect=[table(imports, 'UND'), table(exports, '12')]):
                self.lpac.check(self.root)

        verify(names, names)
        with self.assertRaisesRegex(ValueError, 'missing QMI imports'):
            verify(set(), names)
        with self.assertRaisesRegex(ValueError, 'missing UIM exports'):
            verify(names, self.lpac.REQUIRED)
        with self.assertRaisesRegex(ValueError, 'qmi_client_uim_send_apdu'):
            verify(names, names - {'qmi_client_uim_send_apdu'})


if __name__ == '__main__': unittest.main()
