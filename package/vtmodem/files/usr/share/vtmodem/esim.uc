'use strict';

import { access, open, unlink } from 'fs';
import { CACHE_DIR, detect_modem, monotonic_ms, read_json, write_json } from './telemetry-cache.uc';

const REQUEST = CACHE_DIR + '/esim-pending.json';
const RESULT = CACHE_DIR + '/esim-result.json';

// Only return known fields. In particular neither the ICCID nor the full EID
// may enter the cache, logs, or the ubus reply, even for an unrecognized SIM.
function parse_slots(out) {
	let slots = [], slot = null;
	for (let raw in split(out ?? '', '\n')) {
		let line = trim(raw);
		let m = match(line, /^Physical slot ([1-9][0-9]?):$/);
		if (m) {
			if (length(slots) >= 8 || +m[1] != length(slots) + 1) return null;
			slot = { number: +m[1], card: null, active: null, euicc: null, eid_suffix: null };
			push(slots, slot);
			continue;
		}
		if (!slot) continue;
		m = match(line, /^Card status: *(present|absent|unknown)$/);
		if (m) slot.card = m[1];
		m = match(line, /^Slot status: *(active|inactive)$/);
		if (m) slot.active = m[1] == 'active';
		m = match(line, /^(Is )?eUICC: *(yes|no)$/);
		if (m) slot.euicc = m[2] == 'yes';
		m = match(line, /^EID: *([0-9]{32})$/);
		if (m && slot.euicc === true) slot.eid_suffix = substr(m[1], -4);
	}
	for (let s in slots) {
		if (!s.card || s.active == null) return null;
		if (s.card != 'present') s.euicc = null;
		if (s.euicc !== true) s.eid_suffix = null;
	}
	return length(slots) ? slots : null;
}

function supported(m) {
	return m?.type == 't99w175' && m.control_device == '/dev/cdc-wdm0' && !!m.generation;
}

function esim_status() {
	let m = detect_modem();
	if (!supported(m)) return { state: 'unsupported' };
	let data = read_json(REQUEST) ?? read_json(RESULT);
	let age = monotonic_ms() - (data?.start ?? 0);
	if (data?.generation != m.generation || age < 0 || age > 600000)
		return { state: 'idle', generation: m.generation };
	if (data.state == 'pending' && age > 20000)
		return { state: 'timeout', generation: m.generation };
	return data;
}

// One pending operation across all tabs. Do not retry an interrupted probe.
function esim_start(generation) {
	let fd = open(CACHE_DIR + '/esim.lock', 'w');
	if (!fd || !fd.lock('xn')) {
		if (fd) fd.close();
		return { state: 'busy' };
	}
	let status = esim_status(), now = monotonic_ms();
	let heartbeat = read_json(CACHE_DIR + '/heartbeat.json');
	if (!generation || generation !== status.generation)
		status = { state: 'changed' };
	else if (status.state != 'pending') {
		if (type(heartbeat?.monotonic_ms) != 'int' || now - heartbeat.monotonic_ms > 15000 ||
		    now - (status.start ?? -10000) < 10000)
			status = { state: 'busy' };
		else {
			status = { state: 'pending', generation, start: now };
			if (!write_json(REQUEST, status)) status = { state: 'unavailable' };
		}
	}
	fd.close();
	return status;
}

// Only the singleton collector calls this. Claim the request before reading
// the modem, with a shorter deadline than the collector heartbeat threshold.
function run_esim(m, run) {
	if (!access(REQUEST)) return;
	let fd = open(CACHE_DIR + '/esim.lock', 'w');
	if (!fd || !fd.lock('xn')) {
		if (fd) fd.close();
		return;
	}
	let job = read_json(REQUEST);
	if (job?.state != 'pending' || !supported(m) || job.generation !== m.generation) {
		unlink(REQUEST);
		fd.close();
		return;
	}
	if (monotonic_ms() - job.start > 15000) {
		job.state = 'timeout';
		if (write_json(RESULT, job)) unlink(REQUEST);
		fd.close();
		return;
	}
	if (!write_json(RESULT, job) || !unlink(REQUEST)) { fd.close(); return; }
	job.state = 'failed';
	try {
		let reply = run([ 'timeout', '-s', 'INT', '3', '/usr/bin/qmicli', '-d',
			'/dev/cdc-wdm0', '-p', '--uim-get-slot-status' ], 4000);
		if (reply.ok) {
			job.slots = parse_slots(reply.output);
			job.state = job.slots ? 'done' : 'unknown';
		}
	} catch (e) {}
	job.checked_at = time();
	write_json(RESULT, job);
	fd.close();
}

export { esim_status, esim_start, run_esim, parse_slots };
