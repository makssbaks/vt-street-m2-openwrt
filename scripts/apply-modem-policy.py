#!/usr/bin/env python3
"""Enforce a VT-only image after Kconfig has resolved all dependencies."""
import argparse
from pathlib import Path


# libqmi's full UIM collection and lpac itself have additional checks in vt-lpac.py.
REQUIRED = {
    'vtmodem', 'qmi-utils', 'kmod-usb-net-qmi-wwan', 'kmod-usb-serial-option',
    'uqmi', 'wwan', 'curl', 'ca-bundle', 'ucode-mod-digest',
}


def check(config):
    enabled = {s.removeprefix('CONFIG_PACKAGE_').split('=', 1)[0]
               for s in config if s.startswith('CONFIG_PACKAGE_') and s.endswith(('=y', '=m'))}
    conflicts = sorted(pkg for pkg in enabled
                       if '5gmodem' in pkg.lower() or 'modemmanager' in pkg.lower())
    if conflicts:
        raise ValueError(f'Unexpected modem packages: {", ".join(conflicts)}')
    missing = sorted(pkg for pkg in REQUIRED if f'CONFIG_PACKAGE_{pkg}=y' not in config)
    if missing:
        raise ValueError(f'Missing VT runtime dependencies: {", ".join(missing)}')
    if ('CONFIG_LIBCURL_HTTP=y' not in config or 'CONFIG_LIBCURL_NOSSL=y' in config or
            not any('CONFIG_LIBCURL_' + lib + '=y' in config
                    for lib in ('MBEDTLS', 'WOLFSSL', 'OPENSSL', 'GNUTLS'))):
        raise ValueError('VT requires curl with HTTPS support')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('openwrt', type=Path)
    try:
        check(set((parser.parse_args().openwrt / '.config').read_text().splitlines()))
    except (OSError, ValueError) as error:
        raise SystemExit(f'ERROR: {error}')
    print('VT_MODEM_POLICY_OK: VT Modem, QMI helpers and HTTPS enabled')
