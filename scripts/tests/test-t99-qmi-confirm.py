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
