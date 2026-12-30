"""Build the pinned lpac with native USB QMI and check the shipped MIPS binaries."""
import argparse
from pathlib import Path
import shutil
import subprocess

REQUIRED = {
    'qmi_client_uim_open_logical_channel',
    'qmi_client_uim_logical_channel',
    'qmi_client_uim_send_apdu',
    'qmi_message_uim_send_apdu_input_set_apdu',
    'qmi_message_uim_send_apdu_output_get_apdu_response',
}


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f'Unexpected lpac recipe at {old!r}')
    return text.replace(old, new)


def prepare(root):
    # Work on a private copy. Never edit the checked-out feed through its link.
    source = root / 'feeds/packages/utils/lpac'
    link = root / 'package/feeds/packages/lpac'
    private = root / 'vt-lpac/lpac'
    if not link.is_symlink() or link.resolve() not in (source, private):
        raise ValueError('Expected the packages feed lpac link')
    recipe = (source / 'Makefile').read_text()
    if 'PKG_VERSION:=2.3.0\n' not in recipe:
        raise ValueError('Review the new lpac source before changing its flags')
    recipe = replace_once(recipe, '+libcurl ', '+libcurl +libqmi +glib2 ')
    recipe = replace_once(recipe, '-DLPAC_WITH_APDU_QMI_QRTR=OFF',
                          '-DLPAC_WITH_APDU_QMI=ON -DLPAC_WITH_APDU_QMI_QRTR=OFF')
    wrapper = (source / 'files/lpac.sh').read_text()
    wrapper = replace_once(wrapper, 'elif [ "$APDU_BACKEND" = "uqmi" ]; then',
                           'elif [ "$APDU_BACKEND" = "qmi" ]; then\n'
                           '    export LPAC_APDU_QMI_DEVICE="$(uci_get lpac qmi device /dev/cdc-wdm0)"\n'
                           'elif [ "$APDU_BACKEND" = "uqmi" ]; then')
    wrapper = replace_once(wrapper, 'uci_get lpac global apdu_backend uqmi',
                           'uci_get lpac global apdu_backend qmi')
    # The pinned OpenWrt uqmi patch reads LPAC_QMI_DEV, unlike native libqmi.
    wrapper = replace_once(wrapper, 'export LPAC_APDU_QMI_DEVICE="$UQMI_DEV"',
                           'case "$UQMI_DEV" in /dev/cdc-wdm[0-9]) ;; *) exit 2 ;; esac\n'
                           '    export LPAC_QMI_DEV="$UQMI_DEV"')
    defaults = replace_once((source / 'files/lpac.uci').read_text(),
                            "apdu_backend\t'uqmi'", "apdu_backend\t'qmi'")
    if private.is_symlink() or private.parent.is_symlink():
        raise ValueError('Invalid lpac staging path')
    if private.exists() and (link.resolve() != private or not private.is_dir()):
        raise ValueError('Refusing to overwrite an unrelated lpac directory')
    if not private.exists():
        shutil.copytree(source, private)
    for name in ('Makefile', 'files', 'files/lpac.sh', 'files/lpac.uci'):
        if (private / name).is_symlink():
            raise ValueError('Unexpected symlink in staged lpac recipe')
    (private / 'Makefile').write_text(recipe)
    (private / 'files/lpac.sh').write_text(wrapper)
    (private / 'files/lpac.uci').write_text(defaults)
    if link.resolve() != private:
        link.unlink()
        link.symlink_to('../../../vt-lpac/lpac')
    if link.resolve() != private:
        raise ValueError('lpac link did not resolve to the private recipe')


def config(root):
    options = set((root / '.config').read_text().splitlines())
    for name in ('PACKAGE_libqmi', 'LIBQMI_COLLECTION_FULL', 'PACKAGE_lpac',
                 'LPAC_WITH_UQMI', 'PACKAGE_uqmi', 'PACKAGE_qmi-utils'):
        if 'CONFIG_' + name + '=y' not in options:
            raise ValueError(f'Missing {name} after defconfig')
    if {'CONFIG_LIBQMI_COLLECTION_BASIC=y', 'CONFIG_LIBQMI_COLLECTION_MINIMAL=y'} & options:
        raise ValueError('Conflicting libqmi collection')
    print('VT_LPAC_CONFIG_OK: full libqmi and lpac with uqmi helper')


def uim_symbols(path, imports):
    # OpenWrt sstrip removes section headers. --dyn-syms can silently return
    # an empty table, so read the loader's dynamic segment instead.
    table = subprocess.check_output(['readelf', '--use-dynamic', '--syms', '--wide', str(path)],
                                    text=True, timeout=20)
    result = set()
    for line in table.splitlines():
        # readelf can insert e.g. [MIPS PLT] before Ndx and a version
        # index after Name. Read Ndx relative to Name, not to the start.
        fields = line.split()
        if len(fields) < 8 or fields[4] not in ('GLOBAL', 'WEAK') or fields[5] != 'DEFAULT':
            continue
        if fields[-1].startswith('('):
            fields.pop()
        index, name = fields[-2], fields[-1].split('@')[0]
        if not name.startswith(('qmi_client_uim_', 'qmi_message_uim_')):
            continue
        if (imports and index == 'UND') or (not imports and index.isdecimal()):
            result.add(name)
    return result


def check(root):
    lib = root / 'usr/lib'
    libraries = [p for p in lib.glob('libqmi-glib.so.*') if not p.is_symlink() and p.is_file()]
    if len(libraries) != 1 or not (root / 'usr/bin/lpac').is_file():
        raise ValueError('Expected the lpac wrapper and a single libqmi-glib binary')
    used = uim_symbols(lib / 'lpac', True)
    exported = uim_symbols(libraries[0], False)
    print(f'lpac UIM imports: {len(used)}, libqmi UIM exports: {len(exported)}', flush=True)
    if REQUIRED - used:
        raise ValueError(f'lpac missing QMI imports: {sorted(REQUIRED - used)}')
    if used - exported:
        raise ValueError(f'libqmi missing UIM exports: {sorted(used - exported)}')
    print(f'VT_LPAC_QMI_OK: {len(used)} UIM imports resolved, including logical channels and APDU')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['prepare', 'config', 'check'])
    parser.add_argument('root', type=Path)
    args = parser.parse_args()
    {'prepare': prepare, 'config': config, 'check': check}[args.action](args.root.resolve())
