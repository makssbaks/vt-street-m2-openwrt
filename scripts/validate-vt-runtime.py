#!/usr/bin/env python3
"""Runtime inventory and ELF dependency closure for the extracted firmware root."""
import argparse
from pathlib import Path
import os
import re
import struct
import subprocess

REQUIRED = [
    'bin/ubus', 'bin/busybox', 'sbin/netifd', 'sbin/procd', 'sbin/logd',
    'usr/bin/qmicli', 'usr/libexec/qmi-proxy', 'usr/bin/ucode', 'usr/lib/ucode/fs.so',
    'usr/lib/rpcd/ucode.so', 'usr/bin/vt-at.real', 'usr/bin/vt-sms.real',
    'usr/libexec/vtmodem-connection', 'usr/share/vtmodem/connection-worker.uc',
    'etc/uci-defaults/21-vt-services',
    'usr/bin/lpac', 'usr/lib/lpac', 'sbin/uqmi',
    'usr/bin/curl', 'etc/ssl/certs/ca-certificates.crt', 'usr/lib/ucode/digest.so',
]
FORBIDDEN = [
    'usr/sbin/wpad', 'usr/sbin/hostapd', 'usr/bin/mmcli',
    'usr/share/vtmodem/bridge.uc', 'usr/libexec/vtmodem-profile',
]


def resolved(root: Path, path: Path) -> Path:
    """Resolve every component with the firmware directory as /."""
    pending = list(path.relative_to(root).parts)
    current = root
    hops = 0
    while pending:
        part = pending.pop(0)
        if part == '..':
            if current == root:
                raise ValueError(f'Link outside firmware root: {path}')
            current = current.parent
            continue
        candidate = current / part
        if not candidate.is_symlink():
            current = candidate
            continue
        hops += 1
        if hops > 40:
            raise ValueError(f'Symlink loop: {path}')
        dest = candidate.readlink()
        if dest.is_absolute():
            current = root
            dest = dest.relative_to(dest.anchor)
        pending[:0] = dest.parts
    return current


def validate(root: Path, elf_only: bool = False) -> tuple[int, int]:
    for rel in [] if elf_only else REQUIRED:
        if not resolved(root, root / rel).is_file():
            raise ValueError(f'Missing required runtime file: {rel}')
    # netifd may retain a harmless wifi stub; only competing clients/daemons are forbidden.
    for rel in [] if elf_only else FORBIDDEN:
        if (root / rel).exists() or (root / rel).is_symlink():
            raise ValueError(f'Unused/conflicting client remains: {rel}')
    elf_count = deps = 0
    for path in root.rglob('*'):
        # Inspect the squashfs itself, including links, all hotplug handlers,
        # D-Bus activation, LuCI entries and remnants from older overlays.
        if not elf_only and any(name in path.name.lower() for name in ('5gmodem', 'modem5g', 'modemmanager')):
            raise ValueError(f'Unexpected modem component: {path.relative_to(root)}')
        if path.is_symlink() or not path.is_file():
            continue
        with path.open('rb') as stream:
            header = stream.read(52)
        if not header.startswith(b'\x7fELF'):
            continue
        if len(header) < 52 or header[:7] != b'\x7fELF\x01\x01\x01' or struct.unpack_from('<H', header, 18)[0] != 8:
            raise ValueError(f'Unexpected executable architecture: {path.relative_to(root)}')
        elf_count += 1
        out = subprocess.run(['readelf', '-dW', str(path)], capture_output=True,
                             text=True, check=True, timeout=10,
                             env={**os.environ, 'LC_ALL': 'C'}).stdout
        for name in re.findall(r'\(NEEDED\).*?\[([^\]]+)\]', out):
            if not re.fullmatch(r'[A-Za-z0-9_.+\-]+', name):
                raise ValueError(f'Unexpected library reference: {name}')
            if not any(resolved(root, root / directory / name).is_file() for directory in ['lib', 'usr/lib']):
                raise ValueError(f'{path.relative_to(root)} needs missing library {name}')
            deps += 1
    return elf_count, deps


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--elf-only', action='store_true', help='Audit older roots without the new inventory policy')
    args = parser.parse_args()
    count, dependencies = validate(args.root.resolve(), args.elf_only)
    print(f'VT_RUNTIME_OK: {count} MIPS ELF files; {dependencies} library references resolved; ELF dependency closure checked')
