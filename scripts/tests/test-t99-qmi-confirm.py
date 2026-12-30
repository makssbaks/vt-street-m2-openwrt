#!/usr/bin/env python3
"""Exercise the actual WDS parser and monitor with simulated qmicli replies."""
import os
from pathlib import Path
import subprocess
import tempfile

LIB = Path(__file__).resolve().parents[2] / 'package/vtmodem/files/usr/share/vtmodem/t99-qmi.sh'
HARNESS = r'''
. "$LIB"
qmi_usb_generation() { cat "$WORK/usb"; }
logger() { echo "$*" >>"$WORK/log"; }
sleep() {
    case "$1" in
        15)
            if [ -e "$WORK/polled" ]; then
                echo next >>"$WORK/log"
                return 1
            fi
            touch "$WORK/polled" ;;
        1)
            flock -n "$WORK/modem/lock" true || exit 12
            case "$EVENT" in
                stop) touch "$QMI_STATE/cancelled" ;;
                replace) echo new >"$WORK/usb" ;;
                new_cid) echo 18 >"$QMI_STATE/cid_4" ;;
            esac ;;
    esac
}
qmi_call() {
    echo "$*" >>"$WORK/calls"
    case "$(wc -l <"$WORK/calls")" in
        1) reply=$FIRST ;;
        2) reply=$SECOND ;;
        *) return 1 ;;
    esac
    case "$reply" in
        fail) echo "Connection status: 'disconnected'"; return 1 ;;
        timeout) return 137 ;;
        *) echo "Connection status: '$reply'" ;;
    esac
}
qmi_monitor modem "$WORK/modem/session.test"
'''


def check(first, second, reads, result, event='', family=4):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        state = root / 'modem/session.test'
        state.mkdir(parents=True)
        (root / 'usb').write_text('old\n')
        (root / 'log').touch()
        for key, value in [('device', '/dev/null'), ('ifname', 'wwan0'),
                           ('generation', 'old'), (f'cid_{family}', '17')]:
            (state / key).write_text(value + '\n')
        env = dict(os.environ, WORK=tmp, QMI_ROOT=tmp, LIB=str(LIB),
                   FIRST=first, SECOND=second, EVENT=event)
        p = subprocess.run(['sh', '-c', HARNESS], env=env, capture_output=True,
                           timeout=5, text=True)
        calls = (root / 'calls').read_text().splitlines()
        log = (root / 'log').read_text()
        details = (first, second, event, calls, log, p.stderr)
        assert len(calls) == reads, details
        assert all('--client-cid=17 ' in c and '--wds-get-packet-service-status' in c
                   for c in calls), details
        assert ('WDS disconnected' in log) == (result == 'lost'), details
        assert ('next' in log) == (result == 'keep'), details
        assert p.returncode == (0 if result == 'keep' else 1), details


check('connected', '', 1, 'keep')
check('disconnected', 'connected', 2, 'keep')
check('disconnected', 'timeout', 2, 'keep')
check('fail', 'disconnected', 1, 'keep')
check('disconnected', 'fail', 2, 'keep')
check('disconnected', 'disconnected', 2, 'lost')
check('disconnected', 'disconnected', 2, 'lost', family=6)
check('disconnected', 'disconnected', 1, 'ended', event='stop')
check('disconnected', 'disconnected', 1, 'ended', event='replace')
check('disconnected', 'disconnected', 1, 'keep', event='new_cid')
print('T99_QMI_CONFIRM_TESTS_OK')

# Advance the real monitor on a synthetic monotonic clock. No live ports or
# network interfaces are opened, including when test output is malformed.
NAS_HARNESS = r'''
. "$LIB"
qmi_usb_generation() { cat "$WORK/usb"; }
logger() { echo "$*" >>"$WORK/log"; }
qmi_now() { cat "$WORK/now"; }
sleep() {
    [ "$1" = 15 ] || return 1
    n=$(($(qmi_now)+15))
    [ "$n" -le 105 ] || return 1
    [ "$EVENT:$n" != gap:75 ] || n=105
    echo "$n" >"$WORK/now"
}
readlink() {
    case "$2" in
      /sys/class/usbmisc/cdc-wdm0/device|/sys/class/net/wwan0/device) echo "$WORK/fake/interface" ;;
      /dev/t99w175-at) echo /dev/ttyUSB2 ;;
      /sys/class/tty/ttyUSB2/device)
        if [ "$EVENT" = foreign ]; then echo "$WORK/fake-2/at/ttyUSB2"
        else echo "$WORK/fake/at/ttyUSB2"; fi ;;
      *) return 1 ;;
    esac
}
qmi_call() {
    n=$(qmi_now)
    case " $* " in
        *' --wds-get-packet-service-status '*)
            [ "$EVENT:$n" != wds_timeout:75 ] || return 1
            echo "Connection status: 'connected'" ;;
        *' --nas-get-serving-system '*)
            echo "$n" >>"$WORK/nas"
            case "$EVENT:$n" in
                roaming:*|transient:45) echo "Registration state: 'registered'"
                    echo "Roaming status: 'on'"; echo "PS: 'attached'"; return 0 ;;
                none:*) echo "Registration state: 'not-registered'" ;;
                searching:*) echo "Registration state: 'not-registered-searching'" ;;
                *) echo "Registration state: 'registration-denied'" ;;
            esac
            [ "$EVENT" != no_ps ] || return 0
            echo "   PS:    'detached'"
            echo "   [0]: 'none'"
            [ "$EVENT" != duplicate ] || echo "PS: 'attached'"
            [ "$EVENT:$n" != nas_fail:75 ] || return 1 ;;
        *) echo "unexpected $*" >>"$WORK/log"; return 1 ;;
    esac
}
qmi_monitor modem "$WORK/modem/session.test"
'''

NAS_AT = r'''#!/bin/sh
echo "$*" >>"$WORK/at"
case "$EVENT" in
    at_fail) echo '+CGATT: 0'; exit 1 ;;
    attached) echo '+CGATT: 1'; exit 0 ;;
    urc) echo '+CEREG: 1' ;;
    stop) touch "$WORK/modem/session.test/cancelled" ;;
    replace) echo new >"$WORK/usb" ;;
    reassign) echo 18 >"$WORK/modem/session.test/cid_4" ;;
    ownership) echo changed >"$WORK/modem/current" ;;
esac
echo '+CGATT: 0'
'''


def nas_case(event, recover=False, families=(4,)):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        state = root / 'modem/session.test'
        state.mkdir(parents=True)
        (root / 'fake').mkdir()
        (root / 'fake/idVendor').write_text('413c' if event == 'dw' else '05c6')
        (root / 'fake/idProduct').write_text('81d7' if event == 'dw' else '9025')
        (root / 'modem/current').write_text(str(state) + '\n')
        (root / 'now').write_text('0\n')
        (root / 'usb').write_text('old\n')
        (root / 'vt-at').write_text(NAS_AT)
        (root / 'vt-at').chmod(0o755)
        for name in ('log', 'nas', 'at'):
            (root / name).touch()
        for key, value in [('device', '/dev/cdc-wdm0'), ('ifname', 'wwan0'), ('generation', 'old')]:
            (state / key).write_text(value + '\n')
        for family in families:
            (state / f'cid_{family}').write_text(str(13 + family) + '\n')
        stamp = root / 'modem/nas-loss'
        if event == 'cooldown':
            stamp.write_text('25\n')
        env = dict(os.environ, WORK=tmp, QMI_ROOT=tmp, LIB=str(LIB), EVENT=event,
                   PATH=tmp + ':' + os.environ['PATH'])
        p = subprocess.run(['sh', '-c', NAS_HARNESS], env=env, capture_output=True,
                           timeout=5, text=True)
        log = (root / 'log').read_text()
        queries = (root / 'nas').read_text().splitlines()
        at = (root / 'at').read_text().splitlines()
        details = (event, log, queries, at, p.returncode, p.stderr)
        assert not p.stderr and 'unexpected' not in log, details
        assert ('sustained loss' in log) == recover, details
        assert (p.returncode == 1) == (recover or event in ('stop', 'replace')), details
        if recover:
            assert queries == ['30', '45', '60', '75', '90'], details
            assert at == ['-t 2000 /dev/t99w175-at AT+CGATT?'], details
            assert stamp.read_text() == '90\n', details
        elif event == 'cooldown':
            assert not at and stamp.read_text() == '25\n', details
        else:
            assert not stamp.exists(), details
        if event == 'dw':
            assert not at and not queries, details
        if event == 'roaming':
            assert not at and queries == ['30', '60', '90'], details


nas_case('denied', True)
nas_case('none', True, (6,))
nas_case('searching', True, (4, 6))
for scenario in ('roaming', 'transient', 'nas_fail', 'wds_timeout', 'no_ps', 'duplicate',
                 'attached', 'at_fail', 'urc', 'stop', 'replace', 'foreign', 'ownership',
                 'reassign', 'dw', 'cooldown', 'gap'):
    nas_case(scenario)
print('T99_QMI_NAS_LOSS_TESTS_OK')

# A persistent denial must neither poll continuously nor extend registration_timeout.
for recovery in ('yes', 'no'):
    with tempfile.TemporaryDirectory() as tmp:
        setup = r'''
. "$LIB"
qmi_owned() { return 0; }
qmi_now() { cat "$WORK/now"; }
sleep() { echo "$(($(qmi_now)+$1))" >"$WORK/now"; }
qmi_call() {
    qmi_now >>"$WORK/nas"
    if [ "$RECOVERY" = yes ] && [ "$(qmi_now)" -ge 11 ]; then
        echo "Registration state: 'registered'"
        echo "PS: 'attached'"
    else
        echo "Registration state: 'registration-denied'"
        echo "PS: 'detached'"
    fi
}
echo 0 >"$WORK/now"
qmi_wait_registered /dev/cdc-wdm0 12
'''
        p = subprocess.run(['sh', '-c', setup], env=dict(os.environ, WORK=tmp, LIB=str(LIB), RECOVERY=recovery),
                           text=True, capture_output=True, timeout=5)
        assert not p.stderr and p.returncode == (0 if recovery == 'yes' else 1), (p.returncode, p.stderr)
        assert (Path(tmp) / 'nas').read_text().splitlines() == ['0', '5', '10', '11']
        assert (Path(tmp) / 'now').read_text().strip() == ('11' if recovery == 'yes' else '12')
print('T99_QMI_NAS_DEADLINE_TESTS_OK')
