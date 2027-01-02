"""Simulate an Ubuntu build directory. Use real board validator, fake fwtool and unsquashfs."""
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess as sp
import tarfile
import tempfile

base=Path(__file__).resolve().parent
repo=base.parents[1]
suite=runpy.run_path(str(repo/'scripts/tests/test-vt-image.py'))

def test_config():
    gate=runpy.run_path(str(repo/'scripts/check-5g-config.py'))
    resolved={'CONFIG_PACKAGE_'+name+'=y' for name in gate['REQUIRED']}
    resolved.update('CONFIG_'+name+'=y' for name in gate['FLAGS'])
    check=gate['check']
    check(resolved)
    for invalid in [resolved - {'CONFIG_PACKAGE_modemmanager=y'},
                    resolved | {'CONFIG_PACKAGE_vtmodem=m'},
                    resolved | {'CONFIG_PACKAGE_luci-app-5gmodem-lite=y'}]:
        try:
            check(invalid)
        except ValueError:
            continue
        raise AssertionError('unsafe package selection accepted')
    print('PASS resolved package selection')


def run():
    test_config()
    with tempfile.TemporaryDirectory() as temp:
        t=Path(temp)
        for file in ('validate-vt-image.py','validate-vt-runtime.py'):
            shutil.copyfile(repo/'scripts'/file,t/file)
        shutil.copyfile(repo/'scripts/collect-5g.sh',t/'collect-5g.sh')
        ow=t/'openwrt'
        root=t/'root'
        target=ow/'bin/targets/ramips/mt7621'
        target.mkdir(parents=True)
        s=ow/'staging_dir/host/bin'
        s.mkdir(parents=True)
        image=target/'openwrt-ramips-mt7621-vertell_vt-mt7621d-squashfs-sysupgrade.bin'
        suite['ImageTests']().archive(image)
        manifest=target/'openwrt-ramips-mt7621.manifest'
        manifest_valid=''.join(f'{name} - 1.0-r1\n' for name in ('luci-base','modemmanager','uqmi','luci-proto-modemmanager','luci-proto-qmi','netifd','kmod-usb3','kmod-usb-net-qmi-wwan','kmod-usb-serial-option'))+'luci-app-5gmodem - 4.3.4-r1\n'
        manifest.write_text(manifest_valid)
        (ow/'.config').write_text('config\n')
        (ow/'feeds.conf').write_text('lock\n')
        def write(p,b,mode=0o644):
            p.parent.mkdir(parents=True,exist_ok=True)
            if isinstance(b,bytes): p.write_bytes(b)
            else: p.write_text(b)
            p.chmod(mode)
            return p
        script='#'+'!/bin/sh\n'
        write(s/'git',script+'echo 6c40bc0bb0e78c67a1f7d8e6d4b048e78951b932\n',0o755)
        write(s/'fwtool',script+"printf '%s' '"+json.dumps(suite['metadata']())+"' > \"$2\"\n",0o755)
        write(s/'unsquashfs4',script+f'cp -a {root} "$3"\n',0o755)
        platform='platform_do_upgrade() {\n\tcase "$board" in\n\tvertell,vt-mt7621d|'+chr(92)+'\n\tother,board)\n\t\tnand_do_upgrade "$1"\n\t\t;;\n\tesac\n}\n'
        write(ow/'target/linux/ramips/mt7621/base-files/lib/upgrade/platform.sh',platform)
        for f in ('bin/ubus','sbin/netifd','sbin/procd','etc/config/5gmodem','usr/share/5gmodem/modem/usb/05c69025',
                  'usr/share/5gmodem/modemband/05c69025','www/luci-static/resources/view/modem5g/5gdetail.js',
                  'etc/hotplug.d/usb/55-5gmodem-usbports','etc/init.d/5gmodem-usbports',
                  'usr/share/5gmodem/usbports.sh','usr/share/5gmodem/modem/resolve.awk',
                  'usr/bin/mmcli','lib/netifd/proto/modemmanager.sh',
                  'etc/hotplug.d/usb/20-compal-t99w175','lib/netifd/proto/qmi.sh','lib/netifd/proto/qmiraw.sh'):
            write(root/f,'# fixture\n')
        write(root/'lib/upgrade/platform.sh',platform)
        catalog=write(root/'usr/share/5gmodem/modem/catalog.tsv','# Bus/ID\tConditions\tProfile properties (space-separated, no shell syntax)\nusb/05c69025\t-\tgeneric_label=T99W175 metrics=usb/05c69025 bands=05c69025 gps=foxconn slots=qmi esim_reset=1 prefer=modemmanager probe=compal esim=1 driver=option1 data=4 adb=1 coldplug=bind at_layout=FOX\n')
        write(root/'usr/share/luci/menu.d/luci-app-5gmodem.json','{"admin":123}\n')
        acl=write(root/'usr/share/rpcd/acl.d/luci-app-5gmodem.json','{"foo":123}\n')
        mips=struct.pack('<16sHHIIIIIHHHHHH',b'\x7fELF\1\1\1',2,8,1,0,0,0,0,52,32,0,40,0,0)
        connector=write(root/'usr/share/5gmodem/qmi-connectors/1-1-8-0',mips,0o755)
        def sums():
            (target/'sha256sums').write_text(''.join(f'{hashlib.sha256(p.read_bytes()).hexdigest()} *{p.name}\n' for p in (manifest,image)))
        sums()
        def verify(label,ok=False):
            out=t/'artifacts'
            job=sp.run(['bash',str(t/'collect-5g.sh'),str(ow),str(out)],capture_output=True,text=True,cwd=t,
                       env={**os.environ,'PATH':str(s)+':'+os.environ['PATH']},timeout=15)
            assert bool(job.returncode==0)==ok,(label,job.stdout,job.stderr)
            if ok:
                assert (out/image.name).read_bytes()==image.read_bytes()
                assert (out/manifest.name).read_bytes()==manifest.read_bytes()
                assert 'Offline checks passed' in (out/'VALIDATION.txt').read_text()
                sp.run(['sha256sum','-c','SHA256SUMS'],cwd=out,capture_output=True,check=True)
            else: assert not list(out.iterdir()),(label,list(out.iterdir()))
            shutil.rmtree(out)
            assert not list(t.glob('.validate-5g.*'))
            print('PASS',label)
        verify('normal',True)
        manifest.write_text(manifest_valid.replace('4.3.4-r1','4.3.4'))
        verify('bad digest')
        sums()
        verify('alternate release',True)
        manifest.write_text(manifest_valid+'vtmodem - 30\n')
        sums()
        verify('vtmodem manifest')
        manifest.write_text(manifest_valid.replace('app-5gmodem','app-5gmodem-lite'))
        sums()
        verify('lite manifest')
        manifest.write_text(manifest_valid.replace('4.3.4','3.9.43'))
        sums()
        verify('wrong app')
        manifest.write_text(manifest_valid)
        sums()
        leftover=write(root/'etc/init.d/vtmodem-collector','old')
        verify('vtmodem residue')
        leftover.unlink()
        (root/'lib/upgrade/platform.sh').write_text(platform.replace('nand_do_upgrade','default_do_upgrade'))
        verify('invalid NAND routing')
        (root/'lib/upgrade/platform.sh').write_text(platform)
        connector.write_bytes(mips[:18]+b'\x3e\x00'+mips[20:])
        verify('non-MIPS')
        connector.write_bytes(mips)
        connector.chmod(0o644)
        verify('QMI connector mode')
        connector.chmod(0o755)
        orig=catalog.read_text()
        catalog.write_text(orig.replace('T99W175','T99W175x'))
        verify('mistyped T99W175')
        catalog.write_text(orig)
        acl.write_text('{}')
        verify('missing ACL')
        acl.write_text('{"group":42}')
        verify('fresh success',True)

if __name__=='__main__': run()
