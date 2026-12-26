'use strict';

import { readfile } from 'fs';
import { live_counters, monotonic_ms } from './traffic.uc';

// Linux user/nice already include guest/guest_nice, so keep only fields 1..8.
// Intervals are computed by each browser, with no RPC sleep or shared state.
function cpu_ticks(raw) {
	let rows = {};
	for (let line in split(raw ?? '', '\n')) {
		if (index(line, 'cpu') != 0) break;
		let fields = split(trim(line), /[ \t]+/);
		let name = shift(fields);
		if (!match(name, /^cpu[0-9]{0,3}$/) || length(fields) < 8) continue;
		let ticks = [];
		for (let i = 0; i < 8; i++) {
			if (!match(fields[i], /^[0-9]{1,15}$/)) break;
			push(ticks, +fields[i]);
		}
		if (length(ticks) == 8) rows[name] = ticks;
	}
	return rows;
}

function setting(option) {
	if (option == null) return 'default';
	if (type(option) != 'string') return null;
	if (match(lc(option), /^(1|on|yes|true)$/)) return 'on';
	if (match(lc(option), /^(0|off|no|false)$/)) return 'off';
	return null;
}

function offload_settings(cursor) {
	let values = null;
	try {
		// Read just the two options in firewall defaults. An unavailable UCI
		// source is different from an omitted option (fw4 defaults to false).
		let uci = cursor ?? require('uci').cursor();
		uci.load('firewall');
		uci.foreach('firewall', 'defaults', function(s) {
			values = { software: setting(s.flow_offloading), hardware: setting(s.flow_offloading_hw) };
			return false;
		});
	} catch (e) { return null; }
	return values;
}

function performance_status() {
	let cpus = cpu_ticks(readfile('/proc/stat', 8192));
	let live = live_counters('wwan0', readfile);
	return { cpus, live, offload: offload_settings(),
		monotonic_ms: live?.monotonic_ms ?? monotonic_ms(readfile('/proc/uptime')),
		boot_id: live?.boot_id ?? trim(readfile('/proc/sys/kernel/random/boot_id') ?? '') };
}

export { performance_status, cpu_ticks, offload_settings };
