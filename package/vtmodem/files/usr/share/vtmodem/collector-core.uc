'use strict';

import { readfile, mkstemp } from 'fs';
import { parse_signal, parse_radio } from './qmi.uc';
import { parse_temperature, parse_ca, parse_cells, parse_iccid } from './t99-radio.uc';
import { parse_session, parse_link } from './t99-session.uc';
import { empty_status } from './telemetry-cache.uc';

function shellquote(s) { return `'${replace(s, "'", "'\\''")}'`; }
// Isolated singleton process: only one supervised child exists at a time.
// Preserve structured failure output, needed for partial SMS outcomes.
function worker_command(argv, timeout_ms, input) {
	let fd = mkstemp();
	if (!fd) return { ok: false, output: '', exit_code: null };
	let rc = null, output = '', source = null, redirect = '';
	try {
		// mkstemp() unlinks immediately. Only the fd number crosses the shell.
		if (input != null) {
			source = mkstemp();
			if (!source || source.write(input) !== length(input) || !source.seek(0))
				die('Unable to prepare private input');
			redirect = ' </proc/self/fd/' + source.fileno();
		}
		let args = [];
		for (let arg in argv) push(args, shellquote(arg));
		rc = system(`LC_ALL=C exec ${join(' ', args)}${redirect} >/proc/self/fd/${fd.fileno()} 2>/dev/null`, int(timeout_ms));
		fd.seek(0); output = fd.read(262145) ?? '';
		if (length(output) > 262144) output = '';
	} catch (e) {}
	if (source) source.close();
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
	let net = {}, full = {}, op = net, identities = {};
	// qmicli uses identical [n] labels for radio interfaces and advertised
	// data capabilities. Only the first list can identify the serving RAT.
	let radios = true;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		if (match(line, /^Radio interfaces:/)) radios = true;
		else if (match(line, /^(Roaming status|Data service capabilities|Current PLMN|Roaming indicators):/)) radios = false;
		let iface = match(line, /^\[[0-9]+\]:[ \t]*'([a-z0-9-]+)'$/);
		if (iface && radios && (!net.rat || net.rat == 'none') &&
		    index(['lte','umts','none'], iface[1]) >= 0) net.rat = iface[1];
		if (line == 'Current PLMN:') op = net;
		else if (line == 'Full operator code info:') op = full;
		else if (line == 'CDMA system info:' || match(line, /PLMN.*:$/)) op = {};
		let identity = match(line, /^(3GPP cell ID|3GPP location area code|LTE tracking area code):[ \t]*'([0-9]{1,10})'$/);
		if (identity) identities[identity[1]] = +identity[2];
		let m = match(line, /^(Registration state|PS|MCC|MNC|MNC with PCS digit|Forbidden|Status|Roaming status):[ \t]*'([0-9a-z-]+)'$/);
		if (!m) continue;
		if (m[1] == 'MCC' || m[1] == 'MNC') {
			if (match(m[2], /^[0-9]{1,3}$/)) op[m[1]] = m[2];
		}
		else if (m[1] == 'MNC with PCS digit') full.pcs = m[2] == 'yes';
		else net[m[1]] = m[2];
	}
	// qmicli prints integers. Restore omitted zeroes using PCS only for
	// the same visited PLMN, never mix the home and serving networks.
	if (!net.MCC && !net.MNC && full.MCC && full.MNC) {
		net.MCC = full.MCC;
		net.MNC = full.MNC;
	}
	if (net.MCC && net.MNC) {
		let pcs = full.pcs && full.MCC === net.MCC && full.MNC === net.MNC;
		net.MCC = substr('000' + net.MCC, -3);
		if (pcs || length(net.MNC) < 2)
			net.MNC = substr('00' + net.MNC, pcs ? -3 : -2);
	}
	// A single NAS snapshot can also identify the cell when the separate
	// location command and AT debug metadata are unavailable. Never reuse
	// a previous registration or apply a 3G LAC to an LTE cell.
	if (net['Registration state'] == 'registered' && (net.rat == 'lte' || net.rat == 'umts')) {
		let id = identities['3GPP cell ID'];
		let area = identities[net.rat == 'lte' ? 'LTE tracking area code' : '3GPP location area code'];
		if (id != null && id > 0 && id <= 268435455) net.id = id;
		if (area != null && area > 0 && area < 65535 && area != 65534) net.area = area;
	}
	return net['Registration state'] ? net : null;
}

function parse_location(out) {
	let site = {}, current = null, rat = '', channel = null, header = false;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		if (line == 'UMTS Info' || line == 'Intrafrequency LTE Info') {
			rat = line == 'UMTS Info' ? 'umts' : 'lte';
			site = { rat, neighbors: [] };
			header = true;
			channel = null;
			current = site;
			continue;
		}
		// This is a separate, top-level TLV after the neighbor list.
		let id = match(raw, /^UMTS Cell ID: *'([0-9]{1,9})'/);
		if (id && site.rat == 'umts' && +id[1] > 0 && +id[1] <= 268435455)
			site.id = +id[1];
		if (match(line, /^(UMTS Info Neighboring|LTE Info Neighboring|Interfrequency LTE)/)) {
			rat = index(line, 'LTE Info Neighboring WCDMA') == 0 ? 'umts' :
				(index(line, 'GSM') >= 0 ? '' : 'lte');
			channel = null; current = null; header = false;
			continue;
		}
		if (match(line, /^(Neighboring GERAN Cell|Cell|Frequency) \[[0-9]+\]:/)) {
			current = null; header = false; continue;
		}
		if (!site.rat || !rat) continue;
		let plmn = match(line, /^PLMN: *'([0-9]{3})([0-9]{2,3})'$/);
		if (header && plmn && plmn[1] != '000') {
			site.MCC = plmn[1]; site.MNC = plmn[2];
		}
		let m = match(line, /^([^:]+): *'(-?[0-9]+(\.[0-9]+)?)( dBm?)?'/);
		if (!m) continue;
		let key = m[1], v = +m[2];
		if (header && key == 'Global Cell ID' && rat == 'lte' && v > 0 && v <= 268435455 && int(v) == v) site.id = v;
		else if (header && key == 'Cell ID' && rat == 'umts' && v >= 0 && v < 65535) site.short_id = v;
		else if (header && (key == 'Location Area Code' || key == 'Tracking Area Code') && v >= 0 && v <= 65535) site.area = v;
		else if (header && key == 'Serving Cell ID' && v >= 0 && v <= 503) site.code = v;
		else if (key == 'UTRA Absolute RF Channel Number' || key == 'EUTRA Absolute RF Channel Number') {
			channel = v;
			if (header) site.channel = v;
		}
		else if (key == 'Primary Scrambling Code' || key == 'Physical Cell ID') {
			if (header && site.rat == 'umts' && site.code == null) site.code = v;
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

function signal_sample(out) {
	let value = parse_signal(out);
	for (let k in keys(value)) if (value[k] != null) return value;
	return null;
}
function radio_sample(out) {
	let value = parse_radio(out);
	return value.band != null && value.earfcn != null ? value : null;
}
// NAS may include measurements for more than one technology. Never let a
// WCDMA neighbor overwrite the serving LTE metrics, or vice versa.
function select_rat(lte, umts, rat) {
	if (rat == 'lte') return lte;
	if (rat == 'umts') return umts;
	if (lte && umts) return null;
	return lte ?? umts;
}
function mixed_signal(out, rat) {
	let result = {}, active = false;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		if (match(line, /^[^:]+:$/)) active = line == 'WCDMA:';
		let m = match(line, /^(RSSI|RSCP):[ \t]*'(-?[0-9]+(\.[0-9]+)?)[ \t]+dBm'$/);
		if (active && m && +m[2] > -200 && +m[2] < 0)
			result[m[1] == 'RSSI' ? 'rssi_dbm' : 'rscp_dbm'] = +m[2];
	}
	return select_rat(signal_sample(out), result.rscp_dbm != null ? result : null, rat);
}
function mixed_radio(out, rat) {
	let band = match(out, /Active Band Class:[ \t]*'wcdma-([a-z0-9-]+)'/);
	return select_rat(radio_sample(out), band ? { wcdma: band[1] } : null, rat);
}

// AT^CA_INFO? lists carriers but has no SCell activation field. qmicli
// prints either a numbered SCell array or a single unnumbered legacy SCell.
// Only an explicit empty array means no secondary cells were reported.
function parse_cphy(out) {
	let result = { primary: null, secondary: [] }, cell = null, empty = false;
	for (let raw in split(out, '\n')) {
		let line = trim(raw);
		if (line == 'Primary Cell Info') {
			if (result.primary) return null;
			cell = result.primary = {};
			continue;
		}
		if (line == 'No Secondary Cells') {
			empty = true;
			cell = null;
			continue;
		}
		if (match(line, /^Secondary Cell( [0-9]+)? Info$/)) {
			if (length(result.secondary) >= 32) return null;
			cell = {};
			push(result.secondary, cell);
			continue;
		}
		if (!cell) continue;
		let m = match(line, /^Physical Cell ID: *'([0-9]+)'$/);
		if (m && +m[1] <= 503) cell.pci = +m[1];
		m = match(line, /^RX Channel: *'([0-9]+)'/);
		if (m && +m[1] <= 262143) cell.earfcn = +m[1];
		m = match(line, /^LTE Band: *'eutran-([1-9][0-9]{0,2})'$/);
		if (m) cell.band = +m[1];
		m = match(line, /^DL Bandwidth: *'(1[.-]4|3|5|10|15|20)( MHz)?'$/);
		if (m) cell.bandwidth_mhz = +replace(m[1], '-', '.');
		m = match(line, /^State: *'(activated|deactivated|deconfigured)'$/);
		if (m) cell.state = m[1];
	}
	if (!result.primary || !result.primary.band || result.primary.pci == null ||
	    result.primary.earfcn == null || (empty && length(result.secondary))) return null;
	for (let s in result.secondary) {
		if (!s.state || (s.state != 'deconfigured' &&
		    (!s.band || s.pci == null || s.earfcn == null))) return null;
	}
	return { ...result.primary, secondary: empty || length(result.secondary) ? result.secondary : null };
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
			push(result, { name: 'location', seconds: 5, max_age: 15,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-cell-location-info' ], parse: parse_location });
			push(result, { name: 'serving', seconds: 10, max_age: 20,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-serving-system' ], parse: parse_serving });
			push(result, { name: 'qmi_radio', seconds: 30, max_age: 40,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-rf-band-info' ], parse: mixed_radio });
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
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-signal-info' ], parse: signal_sample });
			push(result, { name: 'qmi_radio', seconds: 30, max_age: 90,
				argv: [ '/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-rf-band-info' ], parse: radio_sample });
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
	attempted.waiting ??= {};
	let due = [], waiting = attempted.waiting;
	for (let q in queries) {
		if (attempted[q.name] != null && now - attempted[q.name] < q.seconds * 1000) continue;
		if (now < ((attempted.retry ?? {})[q.name] ?? 0)) continue;
		waiting[q.name] ??= now;
		push(due, q);
	}
	// Prioritize the serving RAT and live readings. Promote skipped requests
	// after two rounds so slow QMI or serial failures cannot starve the rest.
	function rank(q) {
		if (now - waiting[q.name] >= 10000) return 0;
		return q.name == 'serving' ? 1 : (q.seconds == 5 ? 2 : 3);
	}
	return sort(due, (a, b) => rank(a) - rank(b) ||
		waiting[a.name] - waiting[b.name] || (attempted[a.name] ?? -1) - (attempted[b.name] ?? -1));
}
function apply_sample(cache, spec, reply, now, wall) {
	let src = cache.sources[spec.name] ?? { monotonic_ms: null, updated_at: null };
	src.max_age = spec.max_age;
	let value = null, rat = null;
	let serving = cache.sources.serving, net = cache.status.serving;
	if (serving && !serving.error && now >= serving.monotonic_ms &&
	    now - serving.monotonic_ms <= serving.max_age * 1000 && net && net['Registration state'] == 'registered')
		rat = net.rat;
	if (reply.ok) try { value = spec.parse(reply.output, rat); } catch (e) {}
	if (spec.name == 'serving' && value) {
		// Invalidate previous RAT-specific samples immediately on transition.
		// Their timestamps describe the last good reading, not this event.
		for (let k in [ 'qmi_signal', 'qmi_radio' ]) {
			let old = cache.status[k];
			if (!old || !cache.sources[k]) continue;
			let old_rat = (old.wcdma != null || old.rscp_dbm != null) ? 'umts' : 'lte';
			if (value.rat != old_rat || value['Registration state'] != 'registered')
				cache.sources[k].error = 'serving_changed';
		}
	}
	if (cache.status.qmi_radio?.secondary != null) {
		// CPHY has no global cell ID. A newer NAS snapshot can invalidate
		// it even when the same operator reuses the channel and PCI.
		let prev = cache.status[spec.name];
		if (spec.name == 'serving') {
			// Consistently omitted optional fields are fine. If identity
			// changes or becomes incomplete, wait for another CPHY sample.
			if (value?.rat != 'lte' || value['Registration state'] != 'registered' ||
			    prev?.MCC !== value.MCC || prev?.MNC !== value.MNC ||
			    prev?.id !== value.id || prev?.area !== value.area)
				cache.status.qmi_radio.secondary = null;
		}
		// Some modems never include ECI/TAC in the serving-system reply.
		// A confirmed handover in either independent feed still counts.
		else if (prev && value && (spec.name == 'location' || spec.name == 't99_radio')) {
			let id = spec.name == 'location' ? 'id' : 'cell_id';
			let area = spec.name == 'location' ? 'area' : 'tac';
			if ((spec.name == 'location' && value.rat != 'lte') ||
			    (prev[id] != null && value[id] != null && prev[id] != value[id]) ||
			    (prev[area] != null && value[area] != null && prev[area] != value[area]))
				cache.status.qmi_radio.secondary = null;
		}
	}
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
		// Reuse the RF slot, not a second NAS client. CPHY also supplies
		// primary-band info. Keep standard RF for 3G or unsupported modems.
		let cphy = false;
		if (modem.type == 't99w175' && spec.name == 'qmi_radio') {
			let net = cache.status.serving, src = cache.sources.serving;
			cphy = net?.rat == 'lte' && net['Registration state'] == 'registered' &&
				src && !src.error && now() - src.monotonic_ms <= 20000 &&
				now() >= (attempted.cphy_retry ?? 0);
			if (cphy) spec = { ...spec, parse: parse_cphy, argv: [
				'/usr/bin/qmicli', '-d', '/dev/cdc-wdm0', '-p', '--nas-get-lte-cphy-ca-info' ] };
		}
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
		delete attempted.waiting[spec.name];
		apply_sample(cache, spec, reply, now(), wall());
		if (cphy) {
			// An occasional timeout must not suppress CA for five minutes.
			// Back off on persistent failure or a structurally unusable reply.
			attempted.cphy_failures = reply.ok ? 0 : (attempted.cphy_failures ?? 0) + 1;
			if (cache.sources.qmi_radio.error && (reply.ok || attempted.cphy_failures >= 2)) {
				attempted.cphy_retry = now() + 300000;
				attempted.cphy_failures = 0;
			}
		}
		// Rate-limit repeated failed NAS calls independently. Preserve WDS,
		// the AT fallback and the ability to service queued user requests.
		if (spec.argv[0] == '/usr/bin/qmicli') {
			attempted.failures ??= {}; attempted.retry ??= {};
			let failures = reply.ok ? 0 : min(3, (attempted.failures[spec.name] ?? 0) + 1);
			attempted.failures[spec.name] = failures;
			attempted.retry[spec.name] = failures >= 2 ? now() + (failures == 2 ? 15000 : 30000) : 0;
		}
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
