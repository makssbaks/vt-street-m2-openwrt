'use strict';

import { readfile } from 'fs';
import { parse_slots } from '../../package/vtmodem/files/usr/share/vtmodem/esim.uc';

let sim = `[/dev/cdc-wdm0] Successfully got slots status
 Physical slot 1:
    Card status: present
    Slot status: active
    Logical slot: 1
    ICCID: 8999000000000000000
    Is eUICC: no
`;
let dual = sim + ` Physical slot 2:
    Card status: present
    Slot status: inactive
    Is eUICC: yes
    EID: 89000000000000000000000000005678
`;
let first = parse_slots(sim);
assert(length(first) == 1 && first[0].active && first[0].euicc === false, 'Single physical SIM, no eUICC');
let slots = parse_slots(replace(dual, '\n', '\r\n'));
assert(length(slots) == 2 && slots[1].euicc && !slots[1].active && slots[1].eid_suffix == '5678',
	'Inactive second eUICC has a masked suffix');
assert(index(sprintf('%J', slots), '89000000') < 0 && index(sprintf('%J', slots), '89990000') < 0,
	'Redact full identifiers before publishing data');
assert(parse_slots(replace(dual, '5678', 'ABCD'))[1].eid_suffix == null, 'Invalid EID never reaches output');
assert(parse_slots(replace(sim, 'Is eUICC: no', ''))[0].euicc === null, 'Missing flag is unknown');
assert(parse_slots(replace(sim, 'present', 'absent'))[0].euicc === null, 'Absent card yields no eUICC claim');
assert(parse_slots('') == null && parse_slots(sim + sim) == null &&
	parse_slots('Physical slot 1:\nCard status: present') == null, 'Reject empty, duplicate or incomplete reply');

// In-memory filesystem and USB enumeration. No hardware commands are run.
let src = readfile('package/vtmodem/files/usr/share/vtmodem/esim.uc');
let begin = index(src, 'const REQUEST'), end = index(src, 'export {');
let api = loadstring(`
const CACHE_DIR = '/test';
let m = { generation: '1-1:4', type: 't99w175', control_device: '/dev/cdc-wdm0' };
let files = {}, tick = 100000;
function detect_modem() { return m; }
function monotonic_ms() { return tick; }
function time() { return 1700000000; }
function access(p) { return files[p] != null; }
function open(p, mode) { return { lock: op => op == 'xn', close: () => true }; }
function unlink(p) { delete files[p]; return true; }
function write_json(p, d) { files[p] = sprintf('%J', d); return true; }
function read_json(p) { return files[p] ? json(files[p]) : null; }
function advance(dt) { tick += dt; write_json('/test/heartbeat.json', { monotonic_ms: tick }); }
` + substr(src, begin, end - begin) +
'\nreturn { status: esim_status, start: esim_start, run: runner => run_esim(m, runner), m, files, advance };',
{ raw_mode: true })();
let calls = 0;
function runner(argv, budget) {
	calls++;
	assert(join(' ', argv) == 'timeout -s INT 3 /usr/bin/qmicli -d /dev/cdc-wdm0 -p --uim-get-slot-status' &&
		budget == 4000, 'One bounded QMI UIM read via proxy');
	return { ok: true, output: dual };
}
let generation = api.m.generation;
assert(api.status().state == 'idle' && api.start('other').state == 'changed', 'USB generation is mandatory');
assert(api.start(generation).state == 'busy', 'Do not queue without collector heartbeat');
api.run(runner);
assert(calls == 0, 'No probe at rest');
api.advance(0);
assert(api.start(generation).state == 'pending' && api.start(generation).state == 'pending', 'Concurrent starts collapse');
api.run(runner);
api.run(runner);
assert(calls == 1 && api.status().state == 'done' && api.status().slots[1].eid_suffix == '5678',
	'Query executed exactly once, cached status available');
assert(index(sprintf('%J', api.files), '89000000') < 0 && index(sprintf('%J', api.files), '89990000') < 0,
	'No raw EID or ICCID on disk');
assert(api.start(generation).state == 'busy', 'Debounce repeated clicks');
api.advance(11000);
api.start(generation);
api.advance(16000);
api.run(runner);
assert(calls == 1 && api.status().state == 'timeout', 'Expired queue entry is never issued or confused with old result');
api.start(generation);
api.m.generation = '1-1:5';
api.run(runner);
assert(calls == 1 && api.status().state == 'idle', 'New modem cannot inherit a query or a result');
api.start(api.m.generation);
api.run(() => ({ ok: false, output: dual }));
assert(api.status().state == 'failed' && api.status().slots == null, 'Ignore failed command output');
api.m.type = 'dell-dw5821e';
assert(api.status().state == 'unsupported', 'T99 only');
print('VTMODEM_ESIM_OK\n');
