#!/usr/bin/env python3
"""Fault-path regressions against the actual AT/SMS C sources; no physical modem."""
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / 'package/vtmodem/src'
VALID = '0000029121000862903141931200020041'
OTHER = '0000029121000862903141931200020042'
BAD = '004002912100086290314193120001050003090201'


def compile_c(source, output, *flags):
    subprocess.run([os.environ.get('CC', 'cc'), '-std=c11', '-O2', '-Wall', '-Wextra',
                    '-Werror', '-I', str(SRC), *flags, str(source), '-o', str(output)], check=True)


def emulate(binary, args, responder, timeout=4, stdin=None, sysfs=None, prefix=(), generation=None):
    master, slave = pty.openpty()
    device = os.ttyname(slave)
    if sysfs:
        alias = sysfs / 't99w175-at'
        alias.unlink(missing_ok=True)
        alias.symlink_to(device)
        devno = os.fstat(slave).st_rdev
        link = sysfs / f'{os.major(devno)}:{os.minor(devno)}'
        link.unlink(missing_ok=True)
        link.symlink_to(sysfs / 'usb/iface/ttyUSB7/tty/ttyUSB7')
        device = str(alias)
    command = ([str(binary), '-d', device, *args] if binary.name == 'vt-sms'
               else [str(binary), '-t', '220', device, *args])
    if generation is not None:
        command[3:3] = ['-g', generation]
    proc = subprocess.Popen([*prefix, *command], stdin=stdin,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    pending = b''
    in_pdu = False
    commands, pdus = [], []
    deadline = time.monotonic() + timeout
    try:
        while proc.poll() is None and time.monotonic() < deadline:
            ready, _, _ = select.select([master], [], [], 0.02)
            if not ready:
                continue
            pending += os.read(master, 65536)
            while True:
                terminator = b'\x1a' if in_pdu else b'\r'
                if terminator not in pending:
                    break
                line, pending = pending.split(terminator, 1)
                kind = 'pdu' if in_pdu else 'command'
                (pdus if in_pdu else commands).append(line.decode())
                if not in_pdu and line.startswith(b'AT+CMGS='):
                    in_pdu = True
                elif in_pdu:
                    in_pdu = False
                reply = responder(kind, line.decode(), commands, pdus)
                if isinstance(reply, tuple):
                    for chunk in reply:
                        os.write(master, chunk)
                        time.sleep(0.01)
                elif reply:
                    os.write(master, reply)
        if proc.poll() is None:
            raise AssertionError(f'Operation exceeded test deadline: {commands}')
        out, err = proc.communicate(timeout=1)
        return proc.returncode, out.decode(), err.decode(), commands, pdus
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
        os.close(master)
        os.close(slave)


def sms_reply(kind, line, commands, pdus):
    if kind == 'pdu':
        return b'\r\n+CMGS: 31\r\nOK\r\n'
    if line.startswith('AT+CMGS='):
        return b'\r\n> '
    return b'\r\nOK\r\n'


def check_private_jobs(tmp, sms):
    """Run the actual ucode worker, shell redirection, C helper and PTY together."""
    if not os.environ.get('UCODE_BIN'):
        return  # Standalone C tests. The full web test driver exports both variables.
    root = SRC.parent / 'files/usr/share/vtmodem'
    script = tmp / 'private-jobs.uc'
    body = "Привет\n\n'\"$() 😀\n"
    script.write_text("""
'use strict';
import { worker_command } from %s;
import { run_sms_job } from %s;
let modem = { type: 't99w175', generation: 'usb:4', at_port: ARGV[2] };
let job = { kind: ARGV[3], state: 'queued', generation: modem.generation,
    args: { phone: '+1234567890', text: %s, messages: [ { id: 5, fingerprint: %s } ] } };
let result = run_sms_job(job, modem, (argv, timeout, input) => {
    argv[0] = ARGV[0];
    return worker_command(argv, 2000, input);
}, () => 0);
printf('%%J', result);
""" % tuple(json.dumps(item, ensure_ascii=False) for item in
            (str(root / 'collector-core.uc'), str(root / 'sms-jobs.uc'), body, VALID)))
    prefix = [os.environ['UCODE_BIN'], '-L', os.environ['UCODE_LIB'] + '/*.so', str(script), '--']

    def reply(kind, line, cmds, pdus):
        if line == 'AT+CMGR=5':
            return ('\r\n+CMGR: 0,,16\r\n' + VALID + '\r\nOK\r\n').encode()
        return sms_reply(kind, line, cmds, pdus)

    reference = emulate(sms, ['send', '+1234567890', body], reply)
    for op in ('send', 'delete'):
        rc, out, err, cmds, pdus = emulate(sms, [op], reply, prefix=prefix)
        assert not rc and json.loads(out)['ok'], (rc, out, err, cmds)
        if op == 'send':
            assert len(pdus) == 1 and pdus == reference[4]
        else:
            assert cmds[-2:] == ['AT+CMGR=5', 'AT+CMGD=5']


def check_t99_alias(at, sms, sysfs):
    """Match the opened descriptor's USB parent and interface before writing."""
    port = sysfs / 'usb/iface/ttyUSB7'
    tty = port / 'tty/ttyUSB7'
    tty.mkdir(parents=True)
    (tty / 'device').symlink_to(port)
    for vid, pid, protocol, valid in [('05c6', '9025', '40', True),
                                      ('05c6', '9025', '30', False),
                                      ('05c6', '9025', '60', False),
                                      ('05c6', '9025', None, False),
                                      ('05c6', '9026', '40', False),
                                      ('413c', '9025', '40', False)]:
        (sysfs / 'usb/idVendor').write_text(vid + '\n')
        (sysfs / 'usb/idProduct').write_text(pid + '\n')
        proto = sysfs / 'usb/iface/bInterfaceProtocol'
        if protocol is None:
            proto.unlink()
        else:
            proto.write_text(protocol + '\n')
        for binary, args in [(at, ['AT']), (sms, ['list'])]:
            rc, _, _, cmds, _ = emulate(binary, args, sms_reply, sysfs=sysfs)
            assert (rc == 0) == valid and bool(cmds) == valid, (vid, pid, protocol, rc, cmds)
        if valid:
            ino = (sysfs / 'usb').stat().st_ino
            (sysfs / 'usb/devnum').write_text('4\n')
            for tag in [f'4:{ino}', f'5:{ino}', f'4:{ino + 1}', '4:', '', '4:garbage']:
                rc, _, _, cmds, _ = emulate(at, ['AT'], sms_reply, sysfs=sysfs, generation=tag)
                allowed = tag == f'4:{ino}'
                assert (rc == 0) == allowed and bool(cmds) == allowed, (tag, rc, cmds)
            rc, _, _, cmds, _ = emulate(at, ['AT'], sms_reply, generation=f'4:{ino}')
            assert rc and not cmds, 'Guard cannot be bypassed with an unverified device path'


def check_t99_lock_swap(at, sms, sysfs, lock):
    """Swap between two valid T99 endpoints while each helper waits for flock."""
    alias = sysfs / 't99w175-at'
    pairs = [pty.openpty(), pty.openpty()]
    masters = [master for master, _ in pairs]
    devices = [os.ttyname(slave) for _, slave in pairs]
    links, ttys = [], []

    def replace_link(link, target):
        staging = link.with_name(link.name + '.new')
        staging.symlink_to(target)
        staging.replace(link)

    try:
        for i, (_, slave) in enumerate(pairs):
            usb = sysfs / f'modem{i}'
            port = usb / 'iface/ttyUSB7'
            tty = port / 'tty/ttyUSB7'
            tty.mkdir(parents=True)
            (tty / 'device').symlink_to(port)
            (usb / 'idVendor').write_text('05c6\n')
            (usb / 'idProduct').write_text('9025\n')
            (usb / 'iface/bInterfaceProtocol').write_text('40\n')
            devno = os.fstat(slave).st_rdev
            links.append(sysfs / f'{os.major(devno)}:{os.minor(devno)}')
            ttys.append(tty)
            replace_link(links[i], tty)

        for args in ([at, '-t', '4000', alias, 'AT^LTE_LOCK=213,1275'],
                     [sms, '-t', '4000', '-d', alias, 'list']):
            for reuse_number in (False, True):
                replace_link(alias, devices[0])
                replace_link(links[0], ttys[0])
                with lock.open('r+') as held:
                    fcntl.flock(held, fcntl.LOCK_EX)
                    proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    try:
                        # Observe actual contention, independent of scheduler speed.
                        deadline = time.monotonic() + 2
                        while True:
                            opened = {p.resolve() for p in Path(f'/proc/{proc.pid}/fd').iterdir()}
                            if lock in opened:
                                assert not set(map(Path, devices)) & opened, 'tty opened before flock'
                                break
                            assert proc.poll() is None and time.monotonic() < deadline, args
                            time.sleep(0.005)
                        if reuse_number:
                            # Same tty node and major:minor, new sysfs interface.
                            replace_link(links[0], ttys[1])
                        else:
                            replace_link(alias, devices[1])
                        fcntl.flock(held, fcntl.LOCK_UN)
                        out, err = proc.communicate(timeout=1)
                        assert proc.returncode == 1, (args, out, err)
                        assert not select.select(masters, [], [], 0)[0], 'bytes sent after USB swap'
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                            proc.communicate()
    finally:
        for master, slave in pairs:
            os.close(master)
            os.close(slave)


def check_disconnect(at, sms):
    for binary, args in [(at, ['AT']), (sms, ['list'])]:
        master, slave = pty.openpty()
        device = os.ttyname(slave)
        device_args = ['-d', device] if binary == sms else [device]
        proc = subprocess.Popen([str(binary), '-t', '5000', *device_args, *args],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert select.select([master], [], [], 1)[0]
            assert os.read(master, 2048).startswith(b'AT')
            os.close(master)
            master = -1
            out, _ = proc.communicate(timeout=1)
            assert proc.returncode != 0
            assert not out if binary == at else not json.loads(out)['ok']
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
            if master >= 0:
                os.close(master)
            os.close(slave)


def check_output_contention(at, sms, lock):
    """Linux PTY and a full output pipe: AT blocked only while SMS uses the port."""
    master, slave = pty.openpty()
    readfd, writefd = os.pipe()
    size = fcntl.fcntl(writefd, fcntl.F_GETPIPE_SZ)
    assert os.write(writefd, b'x' * size) == size
    proc = subprocess.Popen([str(sms), '-t', '3500', '-d', os.ttyname(slave), 'list'],
                            stdout=writefd, stderr=subprocess.PIPE)
    os.close(writefd)
    try:
        for i, command in enumerate([b'ATE0', b'AT+CMGF=0', b'AT+CPMS="MT"', b'AT+CMGL=4']):
            assert select.select([master], [], [], 1)[0], command
            assert os.read(master, 2048) == command + b'\r'
            if i == 1:
                result = subprocess.run([str(at), '-t', '150', os.ttyname(slave), 'AT'],
                                        timeout=1, capture_output=True)
                assert result.returncode == 3 and b'modem lock' in result.stderr, result
                assert not select.select([master], [], [], 0)[0]
            # Force an output larger than libc's buffer so the worker must
            # write before returning from list_sms().
            reply = ''.join(f'\r\n+CMGL: {n},0,,16\r\n' + VALID for n in range(50)) if i == 3 else ''
            os.write(master, reply.encode() + b'\r\nOK\r\n')
        deadline = time.monotonic() + 1
        with lock.open('r+') as probe:
            while True:
                try:
                    fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    assert time.monotonic() < deadline, 'blocked stdout retained the modem lock'
                    time.sleep(0.01)
        assert proc.poll() is None
        assert os.read(readfd, size) == b'x' * size
        data = bytearray()
        while True:
            assert select.select([readfd], [], [], 1)[0]
            block = os.read(readfd, 16384)
            if not block:
                break
            data.extend(block)
        assert proc.wait(timeout=1) == 0
        assert len(data) > 8192 and len(json.loads(data)['messages']) == 50
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.communicate()
        os.close(readfd)
        os.close(master)
        os.close(slave)


def run():
    with tempfile.TemporaryDirectory(prefix='vt-c-tests-') as tmp:
        tmp = Path(tmp)
        lock = tmp / 'at.lock'
        lockflag = '-DLOCK_FILE="' + str(lock) + '"'
        at, sms = tmp / 'vt-at', tmp / 'vt-sms'
        sysfs = tmp / 'sys'
        flags = [lockflag, '-DVT_SYS_DEV_CHAR="' + str(sysfs) + '"',
                 '-DVT_T99_AT="' + str(sysfs / 't99w175-at') + '"']
        compile_c(SRC / 'vt-at.c', at, *flags)
        compile_c(SRC / 'vt-sms.c', sms, *flags, '-DSEND_TIMEOUT_MS=220', '-DMAX_MESSAGES=2')
        check_t99_alias(at, sms, sysfs)
        check_t99_lock_swap(at, sms, sysfs, lock)
        check_disconnect(at, sms)
        check_private_jobs(tmp, sms)

        # Terminal result framing and partial answers, including an unterminated OK.
        for payload, expected in [(b'\r\n^SLMODE:1,2\r\n', 3), (b'\r\nOK', 3),
                                  (b'\r\nERROR\r\n', 2),
                                  (b'AT^SLMODE?\r\r\n^SLMODE:1,2\r\nOK\r\n', 0)]:
            result = emulate(at, ['AT^SLMODE?'], lambda *_: payload)
            assert result[0] == expected, result
            if expected == 3:
                assert not result[1], 'Incomplete payload must not look like telemetry'

        # Fragmented responses, including a long payload and trailing URCs.
        payload = b'X' * 1512
        rc, out, *_ = emulate(at, ['AT'], lambda *_: (payload, b'\r\nO', b'K\r\n+URC: 42\r\n'))
        assert rc == 0 and out == payload.decode() + '\n'
        assert emulate(at, ['AT'], lambda *_: b'\r\nNO\x00ISE\r\nOK\r\n')[0] != 0
        rc, out, err, *_ = emulate(at, ['AT+CPIN="1234"'], lambda *_: None)
        assert rc == 3 and '1234' not in err + out
        for cmd in ['AT\x1a', 'AT\x1b', 'AT\r', 'AT\n', 'AT\x7f', 'AT' + 'x' * 509]:
            rc, _, _, cmds, _ = emulate(at, [cmd], lambda *_: b'\r\nOK\r\n')
            assert rc == 64 and not cmds
        full_sms = tmp / 'vt-sms-unlimited'
        compile_c(SRC / 'vt-sms.c', full_sms, *flags)
        check_output_contention(at, full_sms, lock)

        # Both native workers must reject a redirected lock.
        lock.rename(tmp / 'redirected')
        lock.symlink_to(tmp / 'redirected')
        try:
            for binary, args in [(at, ['AT']), (sms, ['list'])]:
                rc, _, _, cmds, _ = emulate(binary, args, sms_reply)
                assert rc != 0 and not cmds
        finally:
            lock.unlink()
            (tmp / 'redirected').rename(lock)

        # Lock contention is included in both programs' total operation deadline.
        with lock.open('w') as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            for args in [[str(at), '-t', '150', '/dev/not-opened', 'AT'],
                         [str(sms), '-t', '150', '-d', '/dev/not-opened', 'list']]:
                begin = time.monotonic()
                p = subprocess.run(args, capture_output=True, timeout=1)
                elapsed = time.monotonic() - begin
                assert p.returncode != 0 and 0.10 < elapsed < 0.8, (p, elapsed)

        # PDU parsing: reject truncation, invalid UDH and invalid UTF16; no stale concat state.
        harness = tmp / 'sms-unit.c'
        harness.write_text(r'''
#define main vt_sms_main
#include "vt-sms.c"
#undef main
#include <assert.h>
#include <sys/socket.h>
int main(void) {
    struct sms_msg m = { .id = 7 };
    /* Keep a full 512-slot inbox under 1 MiB on the MT7621. */
    assert(sizeof(m) * MAX_MESSAGES <= 1024 * 1024);
    uint8_t plain[160], packed[140] = {0}, ucs[140];
    memset(plain, 0x01, sizeof(plain)); /* 160 pound signs */
    pack_septets(packed, 0, plain, sizeof(plain));
    assert(decode_gsm_text(packed, sizeof(packed), 160, 0, m.text, sizeof(m.text)) == 0);
    assert(strlen(m.text) == 320);
    memset(ucs, 0x30, sizeof(ucs)); /* 70 three-byte characters in UTF-8 */
    assert(decode_ucs2_text(ucs, sizeof(ucs), m.text, sizeof(m.text)) == 0);
    assert(strlen(m.text) == 210);
    assert(decode_deliver_pdu("00000291210000629031419312000541", &m) < 0);
    assert(decode_deliver_pdu("004002912100086290314193120001050003090201", &m) < 0);
    assert(!m.concat_ref && !m.concat_total && !m.concat_seq);
    assert(decode_deliver_pdu("0000029121000862903141931200020041", &m) == 0);
    assert(!strcmp(m.text, "A") && m.id == 7 && !m.concat_total);
    assert(decode_deliver_pdu("000002912100086290314193120002D800", &m) < 0);
    assert(decode_deliver_pdu("000002912100086290314193120002DC00", &m) < 0);
    assert(decode_deliver_pdu("00000291210008629031419312000100", &m) < 0);
    assert(decode_deliver_pdu("000002912100086290314193120004D83DDE00", &m) == 0);
    assert(!strcmp(m.text, "\xF0\x9F\x98\x80"));
    struct cpbuf cps = {0};
    assert(utf8_decode_all("\xF0", &cps) < 0);
    assert(utf8_decode_all("\xE0\x80", &cps) < 0);
    assert(utf8_decode_all("\xED\xA0\x80", &cps) < 0);
    /* Preserve alphanumeric sender support from the original patch. */
    uint8_t pdu[64] = {0,0,6,0xd0};
    const uint8_t sender[] = {'A','B','C'};
    pack_septets(pdu + 4, 0, sender, 3);
    const uint8_t tail[] = {0,8,0x62,0x90,0x31,0x41,0x93,0x12,0,2,0,0x41};
    memcpy(pdu + 7, tail, sizeof(tail));
    char hex[129]; hex_encode(pdu, 7 + sizeof(tail), hex, sizeof(hex));
    assert(decode_deliver_pdu(hex, &m) == 0 && !strcmp(m.sender, "ABC"));
    /* Invalid IEs cannot be silently ignored or contaminate a later SMS. */
    uint8_t bad_ie[] = {5,0,3,9,2,0};
    assert(parse_udh(bad_ie, sizeof(bad_ie), &m) < 0);
    int pair[2]; assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    assert(fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0);
    char full[8192] = {0};
    while (write(pair[0], full, sizeof(full)) > 0) {}
    long long start = now_ms();
    assert(write_all(pair[0], "x", 1, start + 120) < 0);
    assert(now_ms() - start >= 100 && now_ms() - start < 500);
    close(pair[0]); close(pair[1]);
    return 0;
}
''')
        compile_c(harness, tmp / 'sms-unit', lockflag)
        subprocess.run([str(tmp / 'sms-unit')], check=True, timeout=3)
        # Same backpressure regression for the independent AT helper implementation.
        ah = tmp / 'at-unit.c'
        ah.write_text(r'''
#define main vt_at_main
#include "vt-at.c"
#undef main
#include <assert.h>
#include <sys/socket.h>
int main(void) {
    int pair[2]; assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    assert(fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0);
    char full[8192] = {0};
    while (write(pair[0], full, sizeof(full)) > 0) {}
    long long start = now_ms();
    assert(write_all(pair[0], "x", 1, start + 120) < 0);
    assert(now_ms() - start >= 100 && now_ms() - start < 500);
    close(pair[0]); close(pair[1]);
    return 0;
}
''')
        compile_c(ah, tmp / 'at-unit', lockflag)
        subprocess.run([str(tmp / 'at-unit')], check=True, timeout=3)

        def list_reply(kind, line, *_):
            if line == 'AT+CMGL=4':
                return ('\r\n+CMGL: 4,0,,20\r\n' + BAD +
                        '\r\n+CMGL: 5,0,,16\r\n' + VALID + '\r\nOK\r\n').encode()
            return b'\r\nOK\r\n'
        rc, out, _, _, _ = emulate(sms, ['list'], list_reply)
        result = json.loads(out)
        assert rc == 0 and len(result['messages']) == 1, result
        msg = result['messages'][0]
        assert msg['id'] == 5 and msg['text'] == 'A' and msg['concat_total'] == 0, msg
        assert msg['fingerprint'] == VALID

        assert 'sim' not in result
        def forward_reply(kind, line, commands, pdus):
            if line == 'AT+ICCID':
                return b'\r\nICCID: 8900000000000000000F\r\nOK\r\n'
            return list_reply(kind, line)
        rc, out, _, commands, _ = emulate(sms, ['list-forward'], forward_reply)
        assert not rc and json.loads(out)['sim'] == '8900000000000000000'
        assert commands[-3:] == ['AT+ICCID', 'AT+CMGL=4', 'AT+ICCID']
        def changed_reply(kind, line, commands, pdus):
            if line == 'AT+ICCID' and commands.count(line) == 2:
                return b'\r\nICCID: 8900000000000000001F\r\nOK\r\n'
            return forward_reply(kind, line, commands, pdus)
        for reply in [changed_reply, list_reply]:
            rc, out, _, _, _ = emulate(sms, ['list-forward'], reply)
            assert rc and not json.loads(out)['ok'] and 'messages' not in json.loads(out)

        # Storage fallback is reserved for an explicit rejection, never lost framing.
        for fail, fallback in [(b'\r\nERROR\r\n', True), (b'\r\n\x00\r\nOK\r\n', False)]:
            def storage_reply(kind, line, *_):
                if line == 'AT+CPMS="MT"':
                    return fail
                return list_reply(kind, line)
            rc, out, _, cmds, _ = emulate(sms, ['list'], storage_reply)
            assert ('AT+CPMS="SM"' in cmds) == fallback and (rc == 0) == fallback
        for prefix in ['+CMGL: 99999999999999999999,0,,16',
                       '+CMGL: 5x,0,,16', '+CMGL: 5,0,,16\r\n+CMT: ,16']:
            def interrupted_reply(kind, line, commands, pdus):
                if line == 'AT+CMGL=4':
                    return ('\r\n' + prefix + '\r\n' + VALID + '\r\nOK\r\n').encode()
                return forward_reply(kind, line, commands, pdus)
            rc, out, _, _, _ = emulate(sms, ['list-forward'], interrupted_reply)
            assert not rc and json.loads(out)['truncated'] and not json.loads(out)['messages']
        def late_reply(kind, line, *_):
            if line == 'AT+CMGL=4':
                return ('\r\nOK\r\n+CMGL: 5,0,,16\r\n' + VALID + '\r\n').encode()
            return b'\r\nOK\r\n'
        rc, out, *_ = emulate(sms, ['list'], late_reply)
        assert not rc and not json.loads(out)['messages']

        # A partial list is explicit to LuCI and must never serve as the
        # notifier's initial snapshot, even if every included PDU is valid.
        def full_reply(kind, line, commands, pdus):
            if line == 'AT+CMGL=4':
                return (''.join(f'\r\n+CMGL: {i},0,,16\r\n' + VALID for i in range(3)) +
                        '\r\nOK\r\n').encode()
            return forward_reply(kind, line, commands, pdus)
        for cmd, count in [('list', 2), ('list-forward', 0)]:
            rc, out, _, _, _ = emulate(sms, [cmd], full_reply)
            result = json.loads(out)
            assert rc == 0 and result['ok'] and result['truncated'] is True
            assert len(result['messages']) == count

        # Delete only the exact item shown to the user, and require a final OK.
        for current, final, expected_rc, unknown in [(OTHER, b'\r\nOK\r\n', 2, False),
                ('+CMT: ,16\r\n' + VALID + '\r\n' + OTHER, b'\r\nOK\r\n', 2, False),
                (VALID + '\r\n+CMGR: 0,,16\r\n' + OTHER, b'\r\nOK\r\n', 2, False),
                (VALID, b'\r\n+CMTI: "MT",9\r\n', 2, True),
                (VALID, b'\r\nOK\r\n', 0, False)]:
            def delete_reply(kind, line, *_):
                if line.startswith('AT+CMGR='):
                    return ('\r\n+CMGR: 0,,16\r\n' + current + '\r\nOK\r\n').encode()
                if line.startswith('AT+CMGD='):
                    return final
                return b'\r\nOK\r\n'
            rc, out, _, cmds, _ = emulate(sms, ['-t', '500', 'delete', '5', VALID], delete_reply)
            result = json.loads(out)
            assert rc == expected_rc and result['outcome_unknown'] == unknown, result
            if current != VALID:
                assert result['code'] == 'message_changed' and not any(c.startswith('AT+CMGD=') for c in cmds)
            # Private deletion checks the same expected PDU and never retries.
            with tempfile.TemporaryFile() as hidden:
                hidden.write(VALID.encode())
                hidden.seek(0)
                rc2, out2, _, cmds2, _ = emulate(sms, ['-t', '500', 'delete-stdin', '5'],
                                                 delete_reply, stdin=hidden)
                assert rc2 == rc and out2 == out and cmds2 == cmds
        for invalid in [b'', b'FF', b'12\n34', b'FF\x00FF', b'AA' * 513]:
            with tempfile.TemporaryFile() as hidden:
                hidden.write(invalid)
                hidden.seek(0)
                rc, out, _, cmds, _ = emulate(sms, ['delete-stdin', '5'], sms_reply, stdin=hidden)
                assert rc == 64 and not cmds and not json.loads(out)['ok']
        missing = subprocess.run([str(sms), 'delete', '5'], capture_output=True)
        assert missing.returncode == 64

        # First part accepted, second rejected or left without a final response.
        for second_reply, unknown in [(b'\r\n+CMS ERROR: 500\r\n', False),
                                      (b'\r\n+CMGS: 32\r\n', True),
                                      (b'\r\nOK\r\n+CMGS: 32\r\n', True),
                                      (b'\r\n+CMGS: 32junk\r\nOK\r\n', True),
                                      (b'\r\nOK\r\n', True)]:
            def partial(kind, line, cmds, pdus):
                if kind == 'pdu' and len(pdus) == 2:
                    return second_reply
                return sms_reply(kind, line, cmds, pdus)
            rc, out, _, _, pdus = emulate(sms, ['-t', '2000', 'send', '+1234567890', 'Я' * 71], partial)
            result = json.loads(out)
            assert rc != 0 and len(pdus) == 2, result
            assert result['parts_total'] == 2 and result['parts_confirmed'] == 1, result
            assert result['failed_part'] == 2 and result['outcome_unknown'] == unknown, result

        # Private input matches the supported CLI exactly, including embedded
        # and trailing newlines, quotes, and Cyrillic. No payload in argv.
        phone, body = '+1234567890', "Привет\n\n'\"$() 😀\n"
        reference = emulate(sms, ['send', phone, body], sms_reply)
        with tempfile.TemporaryFile() as hidden:
            hidden.write((phone + '\n' + body).encode())
            hidden.seek(0)
            private = emulate(sms, ['send-stdin'], sms_reply, stdin=hidden)
            assert private[0] == 0 and private[4] == reference[4] and len(private[4]) == 1
            assert not fcntl.fcntl(hidden, fcntl.F_GETFL) & os.O_NONBLOCK
        for invalid in [b'', b'123', b'123\n', b'\nmessage', b'12\nstuff\x00after',
                        b'123\n\xff', b'+abc\nbody', b'1\n' + b'A' * 16384,
                        b'+12345678901234567890\n' + b'A' * 16384]:
            with tempfile.TemporaryFile() as hidden:
                hidden.write(invalid)
                hidden.seek(0)
                rc, out, _, cmds, _ = emulate(sms, ['send-stdin'], sms_reply, stdin=hidden)
                assert rc == 64 and not cmds and not json.loads(out)['ok']
        readfd, writefd = os.pipe()
        try:
            os.write(writefd, b'+12345\nNo EOF')
            begin = time.monotonic()
            rc, out, _, cmds, _ = emulate(sms, ['-t', '150', 'send-stdin'], sms_reply,
                                          timeout=1, stdin=readfd)
            assert rc == 75 and not cmds and not json.loads(out)['ok']
            assert 0.1 < time.monotonic() - begin < 0.8
        finally:
            os.close(writefd)
            os.close(readfd)

        # Segmentation respects GSM escape pairs and UTF16 surrogate pairs at a boundary.
        for text, encoding in [('a' * 152 + '^' * 77, 'GSM-7'), ('я' * 66 + '😀' * 34, 'UCS-2')]:
            rc, out, _, _, pdus = emulate(sms, ['send', '+1234567890', text], sms_reply)
            result = json.loads(out)
            assert rc == 0 and len(pdus) == 3 and result['parts_confirmed'] == 3, result
            assert result['encoding'] == encoding and not result['outcome_unknown'], result
        print('VT_MODEM_C_TESTS_OK')


if __name__ == '__main__':
    run()
