#!/usr/bin/env python3
"""Verify the resolved OpenWrt config, with no writes to the package or device."""
import sys
from pathlib import Path

REQUIRED = """luci luci-ssl luci-base luci-app-5gmodem modemmanager
luci-proto-modemmanager luci-proto-qmi luci-proto-mbim
uqmi wwan umbim qmi-utils libqmi mbim-utils sms-tool comgt usb-modeswitch
kmod-usb3 kmod-usb-serial-option kmod-usb-net-qmi-wwan kmod-usb-acm
kmod-usb-net-cdc-mbim coreutils-stty adb curl ca-bundle""".split()
FLAGS = """TARGET_ramips_mt7621_DEVICE_vertell_vt-mt7621d MODEMMANAGER_WITH_NETIFD
MODEMMANAGER_WITH_QMI MODEMMANAGER_WITH_MBIM LIBQMI_COLLECTION_FULL
BUSYBOX_CONFIG_TIMEOUT BUSYBOX_CONFIG_FLOCK""".split()

def check(lines):
    selected = set(lines)
    flags = FLAGS + ['PACKAGE_' + p for p in REQUIRED]
    missing = [k for k in flags if f'CONFIG_{k}=y' not in selected]
    if missing:
        raise ValueError(f'Missing target requirements after defconfig: {missing}')
    for item in selected:
        if item.startswith('CONFIG_PACKAGE_') and item.endswith(('=y', '=m')):
            name = item[len('CONFIG_PACKAGE_'):-2]
            if 'vtmodem' in name or name in ('luci-app-5gmodem-lite', 'lpac', '5gmodem-mtk-at'):
                raise ValueError(f'Unexpected package in full 5G Modem image: {name}')

if __name__ == '__main__':
    check((Path(sys.argv[1]) / '.config').read_text().splitlines())
    print('5G Modem full configuration OK')
