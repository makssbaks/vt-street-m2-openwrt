#!/usr/bin/env bash
# Release only the verified VT-STREET-M2 sysupgrade and its supporting records.
set -euo pipefail
export LC_ALL=C
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ow="$(cd "${1:-$PWD/openwrt}" && pwd)"
out="${2:-$PWD/artifacts}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
[[ -z "$(find "$out" -mindepth 1 -maxdepth 1 -print -quit)" ]] || die 'use an empty artifact directory'
tmp="$(mktemp -d "$(dirname "$out")/.validate-5g.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
stage="$tmp/verified"
mkdir "$stage"
target="$ow/bin/targets/ramips/mt7621"
host="$ow/staging_dir/host/bin"
shopt -s nullglob
images=("$target"/*-vertell_vt-mt7621d-squashfs-sysupgrade.bin)
manifests=("$target"/*.manifest)
(( ${#images[@]} == 1 )) || die 'expected one Vertell squashfs sysupgrade image'
(( ${#manifests[@]} == 1 )) || die 'expected one firmware package manifest'
for src in "${images[0]}" "${manifests[0]}"; do
  [[ -f "$src" && -s "$src" && ! -L "$src" ]] || die "missing or invalid build output: $src"
  cp "$src" "$stage/"
done
image="$stage/${images[0]##*/}"
manifest="$stage/${manifests[0]##*/}"
revision="$(git -C "$ow" rev-parse HEAD)"
[[ "$revision" = 6c40bc0bb0e78c67a1f7d8e6d4b048e78951b932 ]] || die 'unexpected OpenWrt revision'
printf '%s\n' "$revision" > "$stage/OPENWRT_COMMIT.txt"
cp "$ow/.config" "$stage/openwrt.config"
cp "$ow/feeds.conf" "$stage/feeds.conf.lock"
printf '%s\n' 'https://github.com/fildunsky/luci-app-5gmodem/tree/a32c4616f1575662e1713f70019f7b56e78e5a35' > "$stage/5GMODEM_SOURCE.txt"

(
  echo "VT-STREET-M2 / 5G Modem    build=${GITHUB_RUN_NUMBER:-local}    source=${GITHUB_SHA:-local}"
  echo "OpenWrt $revision"
  echo "Image ${image##*/}"
  "$host/fwtool" -i "$stage/sysupgrade.metadata.json" "$image"
  python3 "$scripts/validate-vt-image.py" --image "$image" \
    --metadata "$stage/sysupgrade.metadata.json" --extract-to "$tmp/members"
  root="$tmp/root"
  "$host/unsquashfs4" -no-progress -d "$root" "$tmp/members/root" bin sbin etc lib usr www
  python3 "$scripts/validate-vt-image.py" --platform "$root/lib/upgrade/platform.sh"
  cmp "$ow/target/linux/ramips/mt7621/base-files/lib/upgrade/platform.sh" "$root/lib/upgrade/platform.sh"

  # Reuse the board-independent ELF checks only. The default inventory rule
  # in validate-vt-runtime.py requires VT Modem and prohibits 5G Modem.
  python3 - "$scripts/validate-vt-runtime.py" "$root" "$image" "$manifest" "$target/sha256sums" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import runpy
import sys

runtime = runpy.run_path(sys.argv[1])
root, image, manifest, sums = map(Path, sys.argv[2:])

def require(ok, msg):
    if not ok:
        raise SystemExit('ERROR: ' + msg)

# Verify the exact files in staging, including their match to the build's
# checksum index. OpenWrt's sha256sums uses the binary marker "*".
entries = {}
for row in sums.read_text().splitlines():
    m = re.fullmatch(r'([a-fA-F0-9]{64}) [ *](?:\./)?(.+)', row)
    if m and m[2] in (image.name, manifest.name):
        require(m[2] not in entries, 'duplicate checksum ' + m[2])
        entries[m[2]] = m[1].lower()
for file in (image, manifest):
    digest = hashlib.sha256(file.read_bytes()).hexdigest()
    require(entries.get(file.name) == digest, 'missing or incorrect OpenWrt checksum for ' + file.name)
    print(digest, file.name, flush=True)

lines = manifest.read_text().splitlines()
def versions(package):
    pattern = re.compile(re.escape(package) + r'(?:\s+-\s+|\s+|-(?=[0-9]))([^\s]+)(?:\s+.*)?$')
    return [m[1] for line in lines if (m := pattern.fullmatch(line.strip()))]

for name in ['luci-base', 'modemmanager', 'uqmi', 'luci-proto-modemmanager', 'luci-proto-qmi', 'netifd', 'kmod-usb3', 'kmod-usb-net-qmi-wwan', 'kmod-usb-serial-option']:
    require(len(versions(name)) == 1, 'missing or duplicate package ' + name)
for name in ['vtmodem', 'luci-app-vtmodem', 'luci-app-5gmodem-lite', 'lpac']:
    require(not versions(name), 'conflicting package ' + name)
app = versions('luci-app-5gmodem')
require(len(app) == 1 and re.fullmatch(r'4\.3\.4(?:-r?1)?', app[0]), 'unexpected luci-app-5gmodem package ' + repr(app))
print('Manifest OK: luci-app-5gmodem ' + app[0])

# Require actual payload in SquashFS, including the T99 USB binding and
# QMI worker. Resolve symlinks in the firmware namespace only.
def installed(rel):
    p = runtime['resolved'](root, root / rel)
    require(p.is_file() and p.stat().st_size, 'missing firmware file ' + rel)
    return p

for rel in [
    'etc/config/5gmodem', 'usr/share/5gmodem/modem/usb/05c69025',
    'usr/share/5gmodem/modemband/05c69025',
    'www/luci-static/resources/view/modem5g/5gdetail.js',
    'etc/hotplug.d/usb/20-compal-t99w175', 'lib/netifd/proto/qmiraw.sh',
    'etc/hotplug.d/usb/55-5gmodem-usbports', 'etc/init.d/5gmodem-usbports',
    'usr/share/5gmodem/usbports.sh', 'usr/share/5gmodem/modem/resolve.awk',
    'usr/bin/mmcli', 'lib/netifd/proto/modemmanager.sh',
    'lib/netifd/proto/qmi.sh', 'sbin/netifd', 'sbin/procd', 'bin/ubus',
]:
    installed(rel)
for area in ('luci/menu.d', 'rpcd/acl.d'):
    rel = 'usr/share/' + area + '/luci-app-5gmodem.json'
    obj = json.loads(installed(rel).read_text())
    require(isinstance(obj, dict) and obj, 'missing LuCI menu/ACL rules in ' + rel)
catalog = installed('usr/share/5gmodem/modem/catalog.tsv').read_text().splitlines()
rows = [line.split('\t', 2) for line in catalog if line.startswith('usb/05c69025\t')]
require(any(len(row) == 3 and 'generic_label=T99W175' in row[2].split() for row in rows),
        'missing T99W175 mapping for 05c6:9025 in 5G Modem catalog')
worker = installed('usr/share/5gmodem/qmi-connectors/1-1-8-0')
require(worker.stat().st_mode & 0o111 and worker.read_bytes()[:7] == b'\x7fELF\x01\x01\x01',
        'missing executable 32-bit little-endian QMI connector')

for path in root.rglob('*'):
    name = path.name.lower()
    if ('vtmodem' in name or 't99w175qmi' in name or
            name in {'vt-at', 'vt-at.real', 'vt-sms', 'vt-sms.real', 'vt-traffic-db',
                     't99w175-session', 't99w175-net-ready', '03_t99w175', '04_dw5821e',
                     '20-vt-mac', '21-vt-services', 'vt-build.json', 't99-qmi.sh'}):
        raise SystemExit('ERROR: custom modem file in firmware: ' + str(path.relative_to(root)))
print('5G Modem LuCI, T99W175 and QMI files present. VT Modem absent.')
count, deps = runtime['validate'](root, elf_only=True)
require(count > 0, 'empty MIPS runtime')
print(f'MIPS little-endian ELF checks OK: {count} files, {deps} library dependencies.')
PY
  echo 'Offline checks passed. Boot and LTE service must be verified on hardware.'
) 2>&1 | tee "$stage/VALIDATION.txt"

(
  cd "$stage"
  sha256sum -- * > SHA256SUMS
  sha256sum -c SHA256SUMS
)
# Same filesystem as the output directory. Failed checks leave no partial
# image or misleading VALIDATION.txt in the upload path.
mv -T "$stage" "$out"
