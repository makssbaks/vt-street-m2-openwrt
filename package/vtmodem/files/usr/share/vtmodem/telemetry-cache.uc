'use strict';

import { access, realpath, stat, basename, dirname, glob, readfile, open, writefile, rename, chmod } from 'fs';

const CACHE_DIR = '/tmp/run/vtmodem';
function monotonic_ms() {
	let now = clock(true);
	return now[0] * 1000 + int(now[1] / 1000000);
}
function read_json(path, limit) {
	let fd = open(path, 'r');
	if (!fd) return null;
	let out = fd.read((limit ?? 131072) + 1) ?? '';
	fd.close();
	if (length(out) > (limit ?? 131072)) return null;
	try { return json(out); } catch (e) { return null; }
}
function write_json(path, value) {
	let out = sprintf('%J\n', value);
	let temp = path + '.new';
	return writefile(temp, out) === length(out) && chmod(temp, 0600) && rename(temp, path);
}
function telemetry_number(value) {
	return (type(value) == 'int' || type(value) == 'double') &&
		value >= -1.7976931348623157e308 && value <= 1.7976931348623157e308;
}

function qmi_fields(value, names) {
	if (value == null)
		return null;
	if (type(value) != 'object')
		return false;

	let result = {};
	for (let name in names) {
		let v = value[name];
		if (v != null && !telemetry_number(v))
			return false;
		result[name] = v ?? null;
	}
	return result;
}

function t99_carriers(value) {
	if (value == null)
		return null;
	if (type(value) != 'array' || length(value) > 32)
		return false;
	let carriers = [];
	for (let entry in value) {
		if (type(entry) != 'object' || type(entry.role) != 'string' ||
			!match(entry.role, /^(pcc|scc[1-9][0-9]*)$/))
			return false;
		let carrier = qmi_fields(entry, [ 'band', 'bandwidth_mhz' ]);
		if (carrier === false)
			return false;
		carrier.role = entry.role;
		push(carriers, carrier);
	}
	return carriers;
}

function t99_cells(value) {
	if (value == null)
		return null;
	let radio = qmi_fields(value, [ 'cell_id', 'tac', 'tx_power_dbm' ]);
	if (radio === false || type(value.cells) != 'array' || length(value.cells) > 32)
		return false;
	radio.cells = [];
	for (let entry in value.cells) {
		if (type(entry) != 'object' || (entry.role != 'primary' && entry.role != 'secondary'))
			return false;
		let cell = qmi_fields(entry, [ 'band', 'bandwidth_mhz', 'earfcn', 'pci',
			'rsrp_dbm', 'rsrq_db', 'rssi_dbm', 'snr_db' ]);
		if (cell === false)
			return false;
		cell.role = entry.role;
		push(radio.cells, cell);
	}
	radio.antenna_rsrp_dbm = null;
	if (value.antenna_rsrp_dbm != null) {
		if (type(value.antenna_rsrp_dbm) != 'array' || length(value.antenna_rsrp_dbm) > 16)
			return false;
		radio.antenna_rsrp_dbm = [];
		for (let antenna in value.antenna_rsrp_dbm) {
			if (antenna != null && !telemetry_number(antenna))
				return false;
			push(radio.antenna_rsrp_dbm, antenna);
		}
	}
	return radio;
}

function t99_sim_id(value) {
	if (value == null)
		return null;
	return type(value) == 'string' && match(value, /^[0-9]{19,20}$/) ? value : false;
}

function t99_session_info(value) {
	if (value == null)
		return null;
	if (type(value) != 'object' || type(value.up) != 'bool' ||
		(value.pending != null && type(value.pending) != 'bool') ||
		(value.available != null && type(value.available) != 'bool') ||
		(value.interface != null && value.interface != 'wwan0') ||
		(value.up && value.interface != 'wwan0') ||
		type(value.ipv4) != 'array' || length(value.ipv4) > 32 ||
		type(value.dns) != 'array' || length(value.dns) > 16)
		return false;
	let session = {
		up: value.up, pending: value.pending ?? null,
		available: value.available ?? null, interface: value.interface ?? null,
		ipv4: [], dns: []
	};
	// The isolated session parser checks complete IP address semantics.
	// This boundary checks type, shape and bounds without importing it into rpcd.
	for (let entry in value.ipv4) {
		if (type(entry) != 'object' || type(entry.address) != 'string' ||
			length(entry.address) > 15 || !match(entry.address, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) ||
			!telemetry_number(entry.mask) || entry.mask < 0 || entry.mask > 32 || int(entry.mask) != entry.mask)
			return false;
		push(session.ipv4, { address: entry.address, mask: int(entry.mask) });
	}
	for (let address in value.dns) {
		if (type(address) != 'string' || !length(address) || length(address) > 45 ||
			!match(address, /^[0-9a-fA-F:.]+$/) || (index(address, '.') < 0 && index(address, ':') < 0))
			return false;
		push(session.dns, address);
	}
	if (!session.up) {
		session.ipv4 = [];
		session.dns = [];
	}
	return session;
}

function t99_link_info(value) {
	if (value == null)
		return null;
	if (type(value) != 'object' || (value.raw_ip != null && type(value.raw_ip) != 'bool') ||
		(value.mac != null && (type(value.mac) != 'string' ||
			!match(value.mac, /^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}$/))))
		return false;
	return { raw_ip: value.raw_ip ?? null, mac: value.raw_ip === true ? null : (value.mac ?? null) };
}

function decode_t99_status(out) {
	let result = {
		qmi_signal: null, qmi_radio: null, t99_temperature: null,
		t99_ca: null, t99_radio: null, t99_iccid: null,
		t99_session: null, t99_link: null
	};
	if (type(out) != 'string' || !length(out) || length(out) > 8192)
		return result;

	try {
		let parsed = json(out);
		if (type(parsed) != 'object')
			return result;
		let signal = qmi_fields(parsed.qmi_signal, [ 'rssi_dbm', 'rsrp_dbm', 'rsrq_db', 'snr_db' ]);
		let radio = qmi_fields(parsed.qmi_radio, [ 'band', 'earfcn', 'bandwidth_mhz' ]);
		let temperature = qmi_fields(parsed.t99_temperature, [ 'tsens_c', 'pa_c', 'skin_c' ]);
		let carriers = t99_carriers(parsed.t99_ca);
		let cells = t99_cells(parsed.t99_radio);
		let iccid = t99_sim_id(parsed.t99_iccid);
		let session = t99_session_info(parsed.t99_session);
		let link = t99_link_info(parsed.t99_link);
		// Each optional source is independent: malformed CA must not hide
		// valid signal measurements or temperatures returned in this reply.
		result.qmi_signal = signal === false ? null : signal;
		result.qmi_radio = radio === false ? null : radio;
		result.t99_temperature = temperature === false ? null : temperature;
		result.t99_ca = carriers === false ? null : carriers;
		result.t99_radio = cells === false ? null : cells;
		result.t99_iccid = iccid === false ? null : iccid;
		result.t99_session = session === false ? null : session;
		result.t99_link = link === false ? null : link;
	}
	catch (e) {
		return result;
	}
	return result;
}

function find_usb() {
	let devices = {};
	for (let p in glob('/sys/bus/usb/devices/*/idVendor')) {
		let d = dirname(p), vid = lc(trim(readfile(p) ?? ''));
		if (index(['05c6','413c','8087'], vid) < 0) continue;
		let id = vid + ':' + lc(trim(readfile(d + '/idProduct') ?? ''));
		// Ambiguous identical products must not share a single AT alias.
		devices[id] = exists(devices, id) ? null : d;
	}
	return devices;
}
function owned_path(root, link) {
	let path = realpath(link);
	return path && index(path, root + '/') == 0 ? path : null;
}
function serial_owner(root, alias, protocol) {
	let tty = realpath(alias);
	if (!tty || stat(tty)?.type != 'char' || !match(tty, /^\/dev\/tty(USB|ACM)[0-9]+$/)) return false;
	let path = owned_path(root, '/sys/class/tty/' + basename(tty) + '/device');
	return path && (!protocol || trim(readfile(dirname(path) + '/bInterfaceProtocol') ?? '') == protocol);
}
function find_l860_data_if(root) {
	let fallback = '';
	for (let p in glob('/sys/class/net/*/address')) {
		if (!owned_path(root, dirname(p) + '/device')) continue;
		if (lc(trim(readfile(p) ?? '')) == '00:00:11:12:13:14') return basename(dirname(p));
		if (basename(dirname(p)) == 'wwan0') fallback = 'wwan0';
	}
	return fallback;
}
function detect_modem() {
	let devices = find_usb();
	for (let profile in [
		{ type: 'fibocom-l860', id: '8087:095a' },
		{ type: 't99w175', id: '05c6:9025', port: '/dev/t99w175-at', protocol: '40' },
		{ type: 'dell-dw5821e', id: '413c:81d7', port: '/dev/dw5821e-at' }
	]) {
		let d = devices[profile.id];
		if (!d) continue;
		let root = realpath(d), num = trim(readfile(d + '/devnum') ?? '');
		if (!root || !match(num, /^[0-9]+$/)) continue;
		let at = profile.port, control = '', data = '';
		if (!at) {
			// Preserve the known L860 port if it belongs to this device.
			// Accept a renumbered ACM only when there is a single candidate.
			let candidates = filter(glob('/dev/ttyACM*'), t => serial_owner(root, t));
			at = index(candidates, '/dev/ttyACM0') >= 0 ? '/dev/ttyACM0' :
				(length(candidates) == 1 ? candidates[0] : null);
			if (!at) continue;
			data = find_l860_data_if(root);
		}
		else {
			if (!serial_owner(root, at, profile.protocol)) continue;
			let qmi = owned_path(root, '/sys/class/usbmisc/cdc-wdm0/device');
			if (qmi && stat('/dev/cdc-wdm0')?.type == 'char') {
				control = '/dev/cdc-wdm0';
				if (realpath('/sys/class/net/wwan0/device') === qmi) data = 'wwan0';
			}
		}
		if (trim(readfile(d + '/devnum') ?? '') != num) continue;
		return { type: profile.type, usb_id: profile.id, usb_device: basename(d),
			generation: basename(d) + ':' + num, at_port: at,
			control_device: control, data_interface: data };
	}
	return null;
}


function empty_status(m) {
	return { present: m != null, type: m?.type ?? '', usb_id: m?.usb_id ?? '',
		usb_device: m?.usb_device ?? '', at_port: m?.at_port ?? '',
		control_device: m?.control_device ?? '', data_interface: m?.data_interface ?? '',
		data_mac: '', sms_supported: m?.type == 't99w175', manufacturer: '', model: '',
		firmware: '', imei: '', cfun: '', sim_state: '', iccid: '', imsi: '', operator: '',
		registration: '', registration_cs: '', attached: '', csq: '', cesq: '',
		pdp_contexts: [], xcesq: '', cell_measurement: '', ca_state: '', temperature: '',
		data_channel: '', dns: [], qmi_signal: null, qmi_radio: null,
		t99_temperature: null, t99_ca: null, t99_radio: null, t99_session: null, t99_link: null };
}
function cached_status_at(cache, m, now) {
	let valid = type(cache) == 'object' && cache.generation == (m?.generation ?? '') &&
		type(cache.status) == 'object' && type(cache.sources) == 'object' &&
		cache.status.type === (m?.type ?? '') && cache.status.at_port === (m?.at_port ?? '') &&
		cache.status.control_device === (m?.control_device ?? '') &&
		cache.status.data_interface === (m?.data_interface ?? '') &&
		type(cache.monotonic_ms) == 'int' && now >= cache.monotonic_ms;
	let s = valid ? { ...cache.status } : empty_status(m);
	let sources = {};
	let has_sample = false;
	if (valid) for (let key, src in cache.sources) {
		let timestamp_valid = type(src?.monotonic_ms) == 'int' && src.monotonic_ms >= 0 && src.monotonic_ms <= now;
		let max_age_valid = (type(src?.max_age) == 'int' || type(src?.max_age) == 'double') && src.max_age > 0;
		let age = timestamp_valid ? (now - src.monotonic_ms) / 1000 : null;
		if (timestamp_valid) has_sample = true;
		sources[key] = { monotonic_ms: timestamp_valid ? src.monotonic_ms : null, updated_at: timestamp_valid ? src.updated_at : null,
			age_seconds: age, stale: age == null || !max_age_valid || age > src.max_age || src.error != null,
			error: !timestamp_valid || !max_age_valid ? (src?.error ?? 'missing_sample') : (src.error ?? null) };
	}
	// A stale data-session cache must never claim an active connection.
	if (!sources.t99_session || sources.t99_session.stale) s.t99_session = null;
	let age = valid ? max(0, (now - cache.monotonic_ms) / 1000) : null;
	s.telemetry = { sample_id: valid ? cache.monotonic_ms : null,
		monotonic_ms: valid ? cache.monotonic_ms : null, updated_at: valid ? cache.updated_at : null,
		age_seconds: age, stale: !valid || !has_sample || age > 15 || cache.busy != null,
		error: !m ? 'modem_absent' : (!valid || !has_sample ? 'starting' : (age > 15 ? 'collector_stale' : null)),
		busy: valid ? cache.busy : null, sources };
	return s;
}
function cached_status() {
	let modem = detect_modem();
	let status = cached_status_at(read_json(CACHE_DIR + '/status.json'), modem, monotonic_ms());
	status.generation = modem?.generation;
	let d = read_json(CACHE_DIR + '/diagnostic.json');
	if (d && monotonic_ms() - d.start < 600000 &&
	    (d.generation == status.generation || d.action == 'recover')) {
		if (!d.done && monotonic_ms() - d.start > 150000) {
			d.done = true; d.ok = false; d.reason = 'TIMEOUT';
		}
		status.diagnostic = d;
	}
	status.build = read_json('/etc/vt-build.json', 8192);
	return status;
}
export { CACHE_DIR, monotonic_ms, read_json, write_json, detect_modem, empty_status,
	decode_t99_status, cached_status_at, cached_status };
