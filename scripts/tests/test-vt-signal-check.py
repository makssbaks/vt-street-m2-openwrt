"""Run from the root of the patched repository. Uses only synthetic samples."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

def check():
    source = Path('scripts/vt-signal-check.uc').read_text(encoding="utf-8")
    selector = '/bin/ubus -t 3 call vtmodem status 2>/dev/null'
    assert source.count(selector) == 1
    code = source.replace(selector, 'cat ./sample.json').replace('sleep(5000)', 'sleep(1)')
    assert '/bin/ubus' not in code
    with tempfile.TemporaryDirectory() as work:
        def run(obj):
            Path(work, 'sample.json').write_text(json.dumps(obj))
            r = subprocess.run([os.environ['UCODE_BIN'], '-L', os.environ['UCODE_LIB']+'/*.so', '-'],
                               input=code, text=True, capture_output=True, timeout=5, cwd=work, check=True)
            assert not r.stderr, r.stderr
            for token in ['123456789','SENSITIVE','987654321']:
                assert token not in r.stdout
            return r.stdout
        t={'present':True,'build':{'build_run':70,'vtmodem_version':'release-29'}, 'iccid':'SENSITIVE',
           'telemetry':{'stale':False,'sources':{k:{'monotonic_ms':501,'age_seconds':2,'stale':False}
                         for k in ['qmi_signal','qmi_radio','t99_session','serving','t99_radio','location']}},
           't99_radio':{'cell_id':123456789,'antenna_rsrp_dbm':[-110,-119,None,-999],
               'cells':[{'role':'primary','band':3,'pci':211,'earfcn':1234,'rsrp_dbm':-109,'rsrq_db':-10.2,'snr_db':3}]},
           'qmi_signal':{'rsrp_dbm':-110,'rsrq_db':-10,'snr_db':0},
           'serving':{'rat':'lte','id':123456789,'Registration state':'registered'},
           'location':{'id':123456789,'channel':1234,'code':211,'rat':'lte'},
           'qmi_radio':{'pci':211,'earfcn':1234,'band':3,'secondary':[{'band':20,'state':'activated'}]},
           't99_session':{'up':True}}
        a=run(t)
        assert all(s in a for s in ['n=1 ', 'SCC=B20','median=-110','repeat', 'rx_dBm=-110/-119/-/-','QMI=-110/-10/0'])
        print('LTE: dedup, activation, zero SNR, antenna levels, redaction passed')
        t['location']['id']=987654321
        b=run(t)
        assert 'conflict' in b and 'median=' not in b and 'rx_dBm=-110' not in b
        t['serving']={'rat':'none','Registration state':'registration-denied','PS':'detached','Forbidden':'yes'}
        denied = run(t)
        assert 'wan=up rat=none reg=registration-denied ps=detached forbidden=yes wan_nas_conflict' in denied
        assert 'median=' not in denied and 'QMI=-110' not in denied and 'AT=-109' not in denied
        t['telemetry']['sources']['serving']['age_seconds'] = 21
        old = run(t)
        assert 'wan_nas_conflict' not in old and 'registration-denied' not in old
        t['telemetry']['sources']['serving']['age_seconds'] = 0
        t['serving']={'rat':'SENSITIVE', 'Registration state':'SENSITIVE', 'PS':'SENSITIVE', 'Forbidden':'SENSITIVE'}
        assert 'reg=? ps=? forbidden=?' in run(t)
        t['telemetry']['stale']=True
        assert '01 stale' in run(t)
        assert 'status unavailable' in run({})
        print('Conflict, stale and missing status passed')
        print('VT_SIGNAL_CHECK_OK')

if __name__ == '__main__':
    # Fast checks run before OpenWrt builds its pinned host interpreter.
    # scripts/test-vtmodem-web.sh requires and exports both variables.
    if 'UCODE_BIN' in os.environ or 'UCODE_LIB' in os.environ:
        check()
    else:
        print('SKIP vt-signal-check fixtures until the OpenWrt host ucode build')
