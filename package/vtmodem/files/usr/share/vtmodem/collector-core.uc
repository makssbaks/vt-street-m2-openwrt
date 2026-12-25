'use strict';

import { readfile, mkstemp } from 'fs';
import { parse_signal, parse_radio } from './qmi.uc';
import { parse_temperature, parse_ca, parse_cells, parse_iccid } from './t99-radio.uc';
import { parse_session, parse_link } from './t99-session.uc';
import { empty_status } from './telemetry-cache.uc';

function shellquote(s) { return `'${replace(s, "'", "'\\''")}'`; }
// Isolated singleton process: only one supervised child exists at a time.
// Preserve structured failure output, needed for partial SMS outcomes.
function worker_command(argv, timeout_ms) {
	let fd = mkstemp();
	if (!fd) return { ok: false, output: '', exit_code: null };
	let rc = null, output = '';
	try {
		let args = [];
		for (let arg in argv) push(args, shellquote(arg));
		rc = system(`LC_ALL=C exec ${join(' ', args)} >/proc/self/fd/${fd.fileno()} 2>/dev/null`, int(timeout_ms));
		fd.seek(0); output = fd.read(262145) ?? '';
		if (length(output) > 262144) output = '';
	} catch (e) {}
	fd.close();
	return { ok: rc === 0, exit_code: rc, output };
}
function field_value(out, prefix) {
	for (let line in split(out ?? '', '\n')) {
		line = trim(line);
		if (!length(line) || line == 'ERROR' || line == 'OK') continue;
		if (prefix && index(line, prefix) == 0) return trim(substr(line, length(prefix)));
		if (!prefix) return line;
	}
	return null;
}
function prefixed_lines(out, prefix) {
	let result = [];
	for (let line in split(out ?? '', '\n')) if (index(trim(line), prefix) == 0) push(result, trim(line));
	return result;
}
// qmicli 1.36 emits separate, indexed blocks for network identity and RAT.
function parse_scan(out) {
	let networks = [], row = null;
	for (let raw in split(out, '\n')) {
		let line = trim(raw), h = match(line, /^Network \[([0-9]+)\]:$/);
		if (h) {
			let i = int(h[1]);
			if (i >= 64 || i > length(networks)) return null;
			if (i == length(networks)) push(networks, {});
			row = networks[i];
			continue;
		}
		let m = match(line, /^(MCC|MNC|RAT|Status): *'([a-z0-9, -]+)'$/);
		if (row && m) row[m[1]] = m[2];
	}
	return filter(networks, x => x.MCC && x.MNC && x.RAT);
}

function parse_serving(out) {
	let net = {};
	for (let raw in split(out, '\n')) {
		let m = match(trim(raw), /^(Registration state|PS|MCC|MNC|Forbidden|Status|Roaming status|\[0\]): *'([0-9a-z-]+)'$/);
		if (!m) continue;
		if (m[1] == '[0]') {
			if (index(['lte','umts','none'], m[2]) >= 0) net.rat = m[2];
		}
		else net[m[1]] = m[2];
	}
	return net['Registration state'] ? net : null;
}

function parse_location(out) {
	let site = { neighbors: [] }, current = site, rat = '', channel = null;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		if (line == 'UMTS Info' || line == 'Intrafrequency LTE Info') {
			rat = site.rat = line == 'UMTS Info' ? 'umts' : 'lte';
			current = site;
			continue;
		}
		if (match(line, /^(UMTS Info Neighboring|LTE Info Neighboring|Interfrequency LTE)/)) {
			rat = index(line, 'LTE Info Neighboring WCDMA') == 0 ? 'umts' :
				(index(line, 'GSM') >= 0 ? '' : 'lte');
			channel = null; current = null;
			continue;
		}
		if (match(line, /^(Cell|Frequency) \[[0-9]+\]:/)) { current = null; continue; }
		let m = match(line, /^([^:]+): *'(-?[0-9]+(\.[0-9]+)?)( dBm?)?'/);
		if (!m || !rat) continue;
		let key = m[1], v = +m[2];
		if (key == 'UMTS Cell ID' || key == 'Global Cell ID') site.id = v;
		else if (key == 'Location Area Code' || key == 'Tracking Area Code') site.area = v;
		else if (key == 'Serving Cell ID') site.code = v;
		else if (key == 'UTRA Absolute RF Channel Number' || key == 'EUTRA Absolute RF Channel Number') {
			channel = v;
			if (current && current.neighbors) site.channel = v;
		}
		else if (key == 'Primary Scrambling Code' || key == 'Physical Cell ID') {
			if (current && current.neighbors && site.rat == 'umts' && site.code == null) site.code = v;
			else if (rat == site.rat && channel == site.channel && v == site.code) current = site;
			else {
				current = { rat, channel, code: v };
				if (length(site.neighbors) < 24) push(site.neighbors, current);
			}
		}
		else if (current && index(['RSCP','ECIO','RSRP','RSRQ'], key) >= 0) current[key] = v;
	}
	return site.rat && site.channel != null ? site : null;
}

function mixed_signal(out) {
	if (index(out, 'WCDMA:') < 0) return parse_signal(out);
	let result = {}, active = false;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		if (match(line, /^[^:]+:$/)) active = line == 'WCDMA:';
		let m = match(line, /^(RSSI|RSCP): *'(-?[0-9]+(\.[0-9]+)?) dBm'/);
		if (active && m) result[m[1] == 'RSSI' ? 'rssi_dbm' : 'rscp_dbm'] = +m[2];
	}
	return result.rscp_dbm != null ? result : parse_signal(out);
}
function mixed_radio(out) {
	let band = match(out, /Active Band Class: *'wcdma-([a-z0-9-]+)'/);
	return band ? { wcdma: band[1] } : parse_radio(out);
}

function specs(modem) {
	let result = [];
	function at(name, command, prefix, seconds, parser) {
		push(result, { name, seconds, max_age: max(seconds * 3, 15),
			argv: [ '/usr/bin/vt-at', '-t', '1300', modem.at_port, command ],
			parse: parser ?? (out => field_value(out, prefix)) });
	}
	if (modem.type == 't99w175') {
		if (modem.control_device == '/dev/cdc-wdm0') {
			push(result, { name: 'qmi_signal', seconds: 5, max_age: 15,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-signal-info' ], parse: mixed_signal });
			push(result, { name: 'qmi_radio', seconds: 30, max_age: 90,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-rf-band-info' ], parse: mixed_radio });
			push(result, { name: 'location', seconds: 5, max_age: 15,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-cell-location-info' ], parse: parse_location });
			push(result, { name: 'serving', seconds: 10, max_age: 20,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-serving-system' ], parse: parse_serving });
		}
		at('registration_ps', 'AT+CGREG?', '+CGREG:', 15);
		at('registration_cs', 'AT+CREG?', '+CREG:', 15);
		at('t99_radio', 'AT^DEBUG?', null, 5, parse_cells);
		at('t99_temperature', 'AT^TEMP?', null, 30, parse_temperature);
		at('t99_ca', 'AT^CA_INFO?', null, 30, parse_ca);
		at('iccid', 'AT+ICCID', null, 300, parse_iccid);
		push(result, { name: 't99_session', seconds: 5, max_age: 15,
			argv: [ '/bin/ubus', '-t', '1', 'call', 'network.interface.modem', 'status' ], parse: parse_session });
	}
	else if (modem.type == 'dell-dw5821e') {
		if (modem.control_device == '/dev/cdc-wdm0') {
			push(result, { name: 'qmi_signal', seconds: 5, max_age: 15,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-signal-info' ], parse: parse_signal });
			push(result, { name: 'qmi_radio', seconds: 30, max_age: 90,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-rf-band-info' ], parse: parse_radio });
		}
		at('iccid', 'AT+CCID', '+CCID:', 300);
		push(result, { name: 't99_session', seconds: 5, max_age: 15,
			argv: [ '/bin/ubus', '-t', '1', 'call', 'network.interface.modem', 'status' ], parse: parse_session });
	}
	else {
		at('iccid', 'AT+CCID', '+CCID:', 300);
		at('cesq', 'AT+CESQ', '+CESQ:', 30);
		at('xcesq', 'AT+XCESQ?', '+XCESQ:', 5);
		at('cell_measurement', 'AT+XMCI=1', '+XMCI:', 30);
		at('ca_state', 'AT+XLEC?', '+XLEC:', 30);
		at('temperature', 'AT+MTSM=1', '+MTSM:', 30);
		at('data_channel', 'AT+XDATACHANNEL=2', '+XDATACHANNEL:', 30);
		at('dns', 'AT+XDNS?', null, 30, out => prefixed_lines(out, '+XDNS:'));
	}
	at('sim_state', 'AT+CPIN?', '+CPIN:', 30);
	at('registration', 'AT+CEREG?', '+CEREG:', 30);
	at('operator', 'AT+COPS?', '+COPS:', 30);
	at('attached', 'AT+CGATT?', '+CGATT:', 30);
	at('csq', 'AT+CSQ', '+CSQ:', 30);
	at('cfun', 'AT+CFUN?', '+CFUN:', 300);
	at('manufacturer', 'AT+CGMI', null, 300);
	at('model', 'AT+CGMM', null, 300);
	at('firmware', 'AT+CGMR', null, 300);
	at('imei', 'AT+CGSN', null, 300);
	at('imsi', 'AT+CIMI', null, 300);
	at('pdp_contexts', 'AT+CGDCONT?', null, 300, out => prefixed_lines(out, '+CGDCONT:'));
	return result;
}
function new_cache(modem, now, wall) {
	return { generation: modem?.generation ?? '', status: empty_status(modem),
		sources: {}, monotonic_ms: now, updated_at: wall, busy: null };
}
// AT, WDM and the data interface may appear in separate hotplug events.
// Rebuild the query list without inventing a new USB generation for SMS.
function same_endpoints(cache, modem) {
	return cache != null && cache.generation == (modem?.generation ?? '') &&
		cache.status.type == (modem?.type ?? '') &&
		cache.status.at_port == (modem?.at_port ?? '') &&
		cache.status.control_device == (modem?.control_device ?? '') &&
		cache.status.data_interface == (modem?.data_interface ?? '');
}
function due_queries(queries, attempted, now) {
	let due = [];
	for (let q in queries) if (attempted[q.name] == null || now - attempted[q.name] >= q.seconds * 1000) push(due, q);
	// Oldest first within priority classes: a failed/missing source cannot
	// starve another source indefinitely during the bounded collection round.
	return sort(due, (a, b) => (a.seconds == 5 ? 0 : 1) - (b.seconds == 5 ? 0 : 1) ||
		(attempted[a.name] ?? -1) - (attempted[b.name] ?? -1));
}
function apply_sample(cache, spec, reply, now, wall) {
	let src = cache.sources[spec.name] ?? { monotonic_ms: null, updated_at: null };
	src.max_age = spec.max_age;
	let value = null;
	if (reply.ok) try { value = spec.parse(reply.output); } catch (e) {}
	if (value != null) {
		cache.status[spec.name] = value;
		src.monotonic_ms = now; src.updated_at = wall; src.error = null;
	}
	else src.error = reply.ok ? 'unrecognized_reply' : 'query_failed';
	cache.sources[spec.name] = src;
	cache.monotonic_ms = now; cache.updated_at = wall;
}
function collect_round(cache, modem, queries, attempted, runner, now, wall, interrupted, publish) {
	let end = now() + 4500;
	let due = due_queries(queries, attempted, now());
	for (let spec in due) {
		if (interrupted() || end - now() < 200) break;
		let budget = min(1500, end - now());
		// AT helper's own global deadline must fit the supervisor budget.
		let argv = [];
		for (let arg in spec.argv) push(argv, arg);
		if (argv[0] == '/usr/bin/vt-at') argv[2] = sprintf('%d', max(100, budget - 100));
		// Allow qmicli to release its client before the hard supervisor deadline.
		if (argv[0] == '/usr/bin/qmicli') {
			if (budget < 1450) continue;
			argv = [ 'timeout', '-s', 'INT', '1', ...argv ];
		}
		let reply = runner(argv, budget);
		attempted[spec.name] = now();
		apply_sample(cache, spec, reply, now(), wall());
		publish(cache);
	}
	if (modem.type == 't99w175') {
		cache.status.t99_link = parse_link(readfile('/sys/class/net/wwan0/qmi/raw_ip'),
			readfile('/sys/class/net/wwan0/type'), readfile('/sys/class/net/wwan0/addr_len'),
			readfile('/sys/class/net/wwan0/address'));
	}
	cache.monotonic_ms = now(); cache.updated_at = wall();
	publish(cache);
}
export { parse_scan, worker_command, field_value, specs, new_cache, same_endpoints, due_queries, apply_sample, collect_round };
