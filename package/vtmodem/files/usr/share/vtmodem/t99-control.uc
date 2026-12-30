'use strict';

import { run_command } from './qmi.uc';
import { realpath, dirname, basename, readfile, stat } from 'fs';

// These helpers run in an isolated process. vt-at.real owns the AT-port lock;
// the caller serializes whole configuration transactions separately.
function token(value) { return value == null ? null : sprintf('%J', value); }

// The alias may be retargeted while a page is open or between two vt-at
// invocations. Follow the same sysfs hierarchy as 03_t99w175, never a tty
// number supplied by the page. A different USB instance invalidates the form.
function radio_generation() {
	let tty = realpath('/dev/t99w175-at');
	if (!tty || !match(tty, /^\/dev\/ttyUSB[0-9]+$/) || stat(tty)?.type != 'char') return null;
	let path = realpath('/sys/class/tty/' + basename(tty) + '/device');
	if (!path) return null;
	let iface = dirname(path), usb = dirname(iface);
	if (trim(readfile(iface + '/bInterfaceProtocol') ?? '') != '40' ||
	    trim(readfile(usb + '/idVendor') ?? '') != '05c6' ||
	    trim(readfile(usb + '/idProduct') ?? '') != '9025') return null;
	let num = trim(readfile(usb + '/devnum') ?? ''), ino = stat(usb)?.inode;
	if (!match(num, /^[0-9]+$/) || !ino) return null;
	return join(':', [basename(usb), num, ino, basename(tty)]);
}

function setting_token(generation, key, value) {
	return value == null ? null : token([generation, key, value]);
}

function transaction(runner, generation) {
	// No retry after an uncertain write. Check USB before each command and
	// after each response, including the final readback.
	generation = generation ?? radio_generation;
	runner = runner ?? run_command;
	let state = { id: generation(), lost: false, wrote: false };
	// Pass the original USB instance across process startup and lock waits.
	let guard = state.id && match(state.id, /^[^:]+:([0-9]{1,3}:[0-9]+):ttyUSB[0-9]+$/);
	if (!guard) state.lost = true;
	let remaining = 55000;
	state.run = (argv, timeout_ms, writing) => {
		if (!state.id || generation() !== state.id) state.lost = true;
		if (state.lost || timeout_ms > remaining) return { ok: false, output: '' };
		remaining -= timeout_ms;
		splice(argv, 3, 0, '-g', guard[1]);
		if (writing) state.wrote = true;
		let reply = null;
		try { reply = runner(argv, timeout_ms); } catch (e) {}
		if (generation() !== state.id) state.lost = true;
		return !state.lost && reply ? reply : { ok: false, output: '' };
	};
	return state;
}

function lines(output) {
	if (type(output) != 'string') return null;
	let result = [];
	for (let line in split(output, '\n')) {
		line = trim(line);
		if (length(line) && line != 'OK') push(result, line);
	}
	return result;
}

function numbers(text, min, max, limit, empty) {
	if (text == '' && empty) return [];
	if (type(text) != 'string' || !match(text, /^[0-9]+(,[0-9]+)*$/)) return null;
	let result = [];
	for (let item in split(text, ',')) {
		let n = +item;
		if (n < min || n > max || index(result, n) >= 0) return null;
		push(result, n);
	}
	return length(result) <= limit ? result : null;
}

function parse_mode(output) {
	let ls = lines(output);
	if (ls == null || length(ls) != 1) return null;
	let m = match(ls[0], /^\^SLMODE: *(0|1),([0-7])$/);
	return m ? { persist: +m[1], mode: +m[2] } : null;
}

function support_range(text, max) {
	if (match(text, /^[0-9]+(,[0-9]+)*$/)) return numbers(text, 0, max, max + 1, false);
	let m = match(text, /^([0-9]+)-([0-9]+)$/);
	if (!m || +m[1] > +m[2] || +m[2] > max) return null;
	let result = [];
	for (let i = +m[1]; i <= +m[2]; i++) push(result, i);
	return result;
}

function parse_mode_support(output) {
	let ls = lines(output);
	if (ls == null || length(ls) != 1) return null;
	let m = match(ls[0], /^\^SLMODE: *\(([0-9,-]+)\),\(([0-9,-]+)\)$/);
	if (!m) return null;
	let persist = support_range(m[1], 1), modes = support_range(m[2], 7);
	return persist != null && modes != null ? { persist, modes } : null;
}

function parse_supported(output) {
	let ls = lines(output), result = {};
	if (ls == null || length(ls) != 3) return null;
	for (let line in ls) {
		let m = match(line, /^(\^SLBAND: *)?(WCDMA|LTE|NR5G),\(([0-9,]+)\)$/);
		if (!m || result[m[2]] != null) return null;
		result[m[2]] = numbers(m[3], 1, 256, 128, false);
		if (result[m[2]] == null) return null;
	}
	return { WCDMA: result.WCDMA, LTE: result.LTE, NR5G: result.NR5G };
}

function parse_bands(output) {
	let ls = lines(output), result = { WCDMA: {}, LTE: {}, NR5G: {} };
	if (ls == null || length(ls) != 6) return null;
	for (let line in ls) {
		let m = match(line, /^(WCDMA|LTE|NR5G), *(Enable|Disable) Bands *: *([0-9,]*)$/);
		if (!m) return null;
		let key = m[2] == 'Enable' ? 'enabled' : 'disabled';
		if (result[m[1]][key] != null) return null;
		let list = replace(m[3], /,$/, '');
		result[m[1]][key] = numbers(list, 1, 256, 128, true);
		if (result[m[1]][key] == null) return null;
	}
	for (let tech in ['WCDMA', 'LTE', 'NR5G']) {
		if (result[tech].enabled == null || result[tech].disabled == null) return null;
		for (let band in result[tech].enabled)
			if (index(result[tech].disabled, band) >= 0) return null;
		// Bands are sets, unlike the ordered priority list.
		sort(result[tech].enabled, (a, b) => a - b);
		sort(result[tech].disabled, (a, b) => a - b);
	}
	return result;
}

function parse_priority(output) {
	let ls = lines(output);
	if (ls == null) return null;
	// Only a documented explicit unset message establishes an empty priority.
	// An empty/OK-only reply is not evidence that a modem setting is unset.
	ls = filter(ls, line => line != 'AT^BAND_PRI?');
	if (length(ls) != 1) return null;
	if (match(ls[0], /^(\^BAND_PRI: *)?Band priority file does not exist$/)) return [];
	let m = match(ls[0], /^\^BAND_PRI: *([0-9]+(,[0-9]+)*),?$/);
	return m ? numbers(m[1], 1, 256, 15, false) : null;
}

function lock_pairs(text) {
	if (type(text) != 'string' || !match(text, /^[0-9]+,[0-9]+(,[0-9]+,[0-9]+)*$/)) return null;
	let parts = split(text, ','), result = [], seen = [];
	if (length(parts) > 16) return null;
	for (let i = 0; i < length(parts); i += 2) {
		let pci = +parts[i], earfcn = +parts[i + 1];
		let key = `${pci},${earfcn}`;
		if (pci > 503 || earfcn > 262143 || index(seen, key) >= 0) return null;
		push(seen, key);
		push(result, { pci, earfcn });
	}
	return result;
}

function parse_lock(output) {
	let ls = lines(output);
	if (ls == null || length(ls) != 1) return null;
	if (ls[0] == '^LTE_LOCK:Have not set cell lock before' ||
	    ls[0] == '^LTE_LOCK: Have not set cell lock before') return [];
	let m = match(ls[0], /^\^LTE_LOCK: *(.*)$/);
	if (!m) return null;
	let text = m[1];
	if (match(text, /^\( *[0-9]+ *, *[0-9]+ *\)( *, *\( *[0-9]+ *, *[0-9]+ *\))*( *, *)?$/))
		text = replace(replace(text, /[() ]/g, ''), /,$/, '');
	return lock_pairs(text);
}

function query(device, command, parser, runner, diagnostics, field) {
	let response = runner(['/usr/bin/vt-at', '-t', '3000', device, command], 3500);
	let ok = type(response) == 'object' && response.ok === true;
	let parsed = ok ? parser(response.output) : null;
	if (parsed == null && diagnostics != null) diagnostics[field] = {
		code: ok ? 'unrecognized_response' : 'query_failed',
		exit_code: response?.exit_code ?? null,
		raw: type(response?.output) == 'string' ? substr(response.output, 0, 256) : ''
	};
	return parsed;
}

function collect_control(device, runner, generation) {
	let result = { ok: false, supported: device === '/dev/t99w175-at', mode: null,
		mode_support: null, bands_supported: null, bands: null, priority: null,
		lock: null, errors: [], diagnostics: {}, tokens: { mode: null, priority: null, lock: null, bands: null } };
	if (!result.supported) {
		push(result.errors, 'Unsupported AT device');
		return result;
	}
	let tx = transaction(runner, generation);
	let commands = [
		['mode', 'AT^SLMODE?', parse_mode],
		['mode_support', 'AT^SLMODE=?', parse_mode_support],
		['bands_supported', 'AT^SLBAND=?', parse_supported],
		['bands', 'AT^BAND_PREF?', parse_bands],
		['priority', 'AT^BAND_PRI?', parse_priority],
		['lock', 'AT^LTE_LOCK?', parse_lock]
	];
	for (let item in commands) {
		result[item[0]] = query(device, item[1], item[2], tx.run, result.diagnostics, item[0]);
		if (tx.lost) {
			push(result.errors, 'AT device changed or unavailable. Read the settings again.');
			return result;
		}
		if (result[item[0]] == null) {
			let d = result.diagnostics[item[0]];
			push(result.errors, `${item[0]}: ${d.code}; ` + (length(d.raw) ? `reply ${sprintf('%J', d.raw)}` : 'no setting data received'));
		}
	}
	for (let key in ['mode', 'priority', 'lock', 'bands'])
		result.tokens[key] = setting_token(tx.id, key, result[key]);
	result.ok = length(result.errors) < length(commands);
	return result;
}

function refused(error, current) {
	return { ok: false, changed: false, verified: false, restart_required: false,
		error, current: current ?? null };
}

function parse_cfun(output) {
	let ls = lines(output);
	if (ls == null || length(ls) != 1) return null;
	let m = match(ls[0], /^\+CFUN: *([0-9]+)$/);
	return m ? +m[1] : null;
}

function minus(a, b) {
	let result = [];
	for (let item in a) if (index(b, item) < 0) push(result, item);
	return result;
}

function joined_set(a, b) {
	let result = [];
	for (let item in a) push(result, item);
	for (let item in b) if (index(result, item) < 0) push(result, item);
	sort(result, (x, y) => x - y);
	return result;
}

function consistent_bands(state, supported) {
	if (state == null || supported == null) return false;
	for (let tech in ['WCDMA', 'LTE', 'NR5G'])
		if (token(joined_set(state[tech].enabled, state[tech].disabled)) != token(joined_set(supported[tech], [])))
			return false;
	return true;
}

function unchanged_other_bands(before, after) {
	return token(before.WCDMA) == token(after.WCDMA) && token(before.NR5G) == token(after.NR5G);
}

function write_failed(current, error) {
	return { ok: false, changed: true, verified: false, restart_required: false,
		current: current ?? null, error };
}

function apply_bands(device, desired, before, runner) {
	let supported = query(device, 'AT^SLBAND=?', parse_supported, runner);
	if (!consistent_bands(before, supported)) return refused('Band state is incomplete or inconsistent with modem capabilities', before);
	// Bound the worst-case transaction. This firmware reports thirty LTE bands.
	if (length(supported.LTE) > 30) return refused('This modem needs a larger band transaction than supported', before);
	for (let band in desired)
		if (index(supported.LTE, band) < 0) return refused('Requested LTE band is not supported', before);
	if (token(desired) == token(before.LTE.enabled))
		return { ok: true, changed: false, verified: true, restart_required: false, current: before };
	let lock = query(device, 'AT^LTE_LOCK?', parse_lock, runner);
	if (lock == null) return refused('Could not read the cell lock', before);
	if (length(lock)) return refused('Clear the LTE cell lock before changing enabled bands', before);
	let missing = minus(desired, before.LTE.enabled);
	if (length(missing) && length(desired) > 15)
		return refused('Enabling bands requires a desired list of at most fifteen bands', before);
	let current = before;
	if (length(missing)) {
		// Hardware verification on T99W175 GC.004 confirmed that operation 2
		// replaces the complete LTE enabled set; it is not additive. Send the
		// exact desired set once and require exact readback before proceeding.
		let reply = runner(['/usr/bin/vt-at', '-t', '10000', device,
			`AT^BAND_PREF=LTE,2,${join(',', desired)}`], 10500, true);
		let after = query(device, 'AT^BAND_PREF?', parse_bands, runner);
		if (type(reply) != 'object' || reply.ok !== true)
			return write_failed(after, 'The band replacement command did not complete cleanly. Settings may have changed; refresh before another action.');
		if (!consistent_bands(after, supported) || !unchanged_other_bands(current, after) ||
		    token(after.LTE.enabled) != token(desired))
			return write_failed(after, 'Unexpected band readback after replacement. No further commands were sent.');
		current = after;
	}
	let extras = minus(current.LTE.enabled, desired);
	while (length(extras)) {
		let chunk = [], expected = null;
		for (let i = 0; i < length(extras) && i < 15; i++) push(chunk, extras[i]);
		expected = minus(current.LTE.enabled, chunk);
		let reply = runner(['/usr/bin/vt-at', '-t', '10000', device,
			`AT^BAND_PREF=LTE,1,${join(',', chunk)}`], 10500, true);
		let after = query(device, 'AT^BAND_PREF?', parse_bands, runner);
		if (type(reply) != 'object' || reply.ok !== true)
			return write_failed(after, 'The disable command did not complete cleanly. Settings may have changed; refresh before another action.');
		if (!consistent_bands(after, supported) || !unchanged_other_bands(current, after) ||
		    token(after.LTE.enabled) != token(expected))
			return write_failed(after, 'Unexpected band readback after disabling. No further commands were sent.');
		current = after;
		extras = minus(current.LTE.enabled, desired);
	}
	return { ok: true, changed: true, verified: true, restart_required: false, current };
}

function apply_setting(device, args, runner, generation) {
	let action = args.action, desired = null, command = null, read = null, parser = null;
	if (action == 'mode') {
		let m = match(args.value, /^(0|1),([0-7])$/);
		if (!m) return refused('Invalid mode');
		desired = { persist: +m[1], mode: +m[2] };
		command = `AT^SLMODE=${desired.persist},${desired.mode}`; read = 'AT^SLMODE?'; parser = parse_mode;
	}
	else if (action == 'priority') {
		desired = numbers(args.value, 1, 256, 15, false);
		if (desired == null) return refused('Enter one to fifteen distinct LTE bands');
		command = `AT^BAND_PRI=${join(',', desired)}`; read = 'AT^BAND_PRI?'; parser = parse_priority;
	}
	else if (action == 'lock' || action == 'unlock') {
		desired = action == 'unlock' ? (args.value == '' ? [] : null) : lock_pairs(args.value);
		if (desired == null) return refused('Enter up to eight valid PCI and EARFCN pairs');
		let pairs = [];
		for (let cell in desired) push(pairs, `${cell.pci},${cell.earfcn}`);
		command = action == 'unlock' ? 'AT^LTE_LOCK' : 'AT^LTE_LOCK=' + join(',', pairs);
		read = 'AT^LTE_LOCK?'; parser = parse_lock;
	}
	else if (action == 'bands') {
		desired = numbers(args.value, 1, 256, 30, false);
		if (desired == null) return refused('Enter one to thirty distinct LTE bands');
		sort(desired, (a, b) => a - b);
		read = 'AT^BAND_PREF?'; parser = parse_bands;
	}
	else return refused('Unsupported configuration action');

	let current = query(device, read, parser, runner);
	if (current == null) return refused('Could not read current settings');
	let key = action == 'unlock' ? 'lock' : action;
	if (args.expected !== setting_token(generation, key, current))
		return refused('Settings or modem changed; refresh before applying', current);
	if (action == 'bands') return apply_bands(device, desired, current, runner);
	if (action == 'mode') {
		let support = query(device, 'AT^SLMODE=?', parse_mode_support, runner);
		if (support == null || index(support.persist, desired.persist) < 0 || index(support.modes, desired.mode) < 0)
			return refused('Requested mode is not confirmed as supported', current);
		let lock = query(device, 'AT^LTE_LOCK?', parse_lock, runner);
		if (lock == null) return refused('Could not read the cell lock', current);
		if (length(lock) && desired.mode != 2) return refused('Clear the LTE cell lock before choosing another mode', current);
		if (query(device, 'AT+CFUN?', parse_cfun, runner) !== 1)
			return refused('The modem must already be in full functionality mode', current);
	}
	if (action == 'priority') {
		let support = query(device, 'AT^SLBAND=?', parse_supported, runner);
		if (support == null) return refused('Could not read supported LTE bands', current);
		for (let band in desired)
			if (index(support.LTE, band) < 0) return refused('Requested LTE band is not supported', current);
	}
	if (token(current) == token(desired))
		return { ok: true, changed: false, verified: true, restart_required: false, current };

	// A missing reply cannot prove that the modem did not store the write.
	// Never retry, roll back, or reset automatically after an uncertain result.
	let written = runner(['/usr/bin/vt-at', '-t', '10000', device, command], 10500, true);
	let after = query(device, read, parser, runner);
	let acknowledged = type(written) == 'object' && written.ok === true;
	let verified = acknowledged && after != null && token(after) == token(desired);
	return { ok: acknowledged && verified, changed: true, verified,
		restart_required: action != 'mode', current: after,
		error: acknowledged && verified ? null : (!acknowledged
			? 'The write did not complete cleanly; settings may have changed. Refresh before another action.'
			: 'The stored settings could not be verified. Refresh before another action.') };
}

function apply_control(device, args, runner, generation) {
	if (device !== '/dev/t99w175-at') return refused('Unsupported AT device');
	// libc regex matching may stop at NUL even when a JSON string continues.
	if (type(args) != 'object' || type(args.action) != 'string' ||
	    type(args.value) != 'string' || length(args.value) > 256 || index(args.value, '\x00') >= 0 ||
	    type(args.expected) != 'string' || length(args.expected) > 8192)
		return refused('Invalid configuration request');
	if (args.confirm !== true) return refused('Explicit confirmation is required');
	let tx = transaction(runner, generation);
	if (!tx.id) return refused('AT device unavailable. Read the settings again.');
	let result = apply_setting(device, args, tx.run, tx.id);
	if (!tx.lost) return result;
	return tx.wrote
		? write_failed(null, 'AT device changed. Write outcome unknown. Read the settings again.')
		: refused('AT device changed. Read the settings again.');
}

export { parse_mode, parse_mode_support, parse_supported, parse_bands,
	parse_priority, parse_lock, collect_control, apply_control };
