#!/usr/bin/ucode
'use strict';
// Local cached measurements only. No raw identifiers, SMS, addresses,
// coordinates, error payloads, active radio queries or configuration changes.
import { popen, readfile } from 'fs';
function read_status() {
	let fd = popen('/bin/ubus -t 3 call vtmodem status 2>/dev/null');
	if (!fd) return null;
	let body = fd.read(262145) ?? '', rc = fd.close();
	if (rc || !length(body) || length(body) > 262144) return null;
	try {
		let s = json(body);
		if (type(s) == 'object' && type(s.telemetry) == 'object') return s;
	} catch (e) {}
	return null;
}
function metric(n, low, high) {
	return (type(n) == 'int' || type(n) == 'double') && n >= low && n <= high ? n : null;
}
function tag(t, options) { return type(t) == 'string' && index(options, t) >= 0 ? t : '?'; }
function valid(src, limit) {
	return src?.stale === false && !src.error && metric(src.age_seconds, 0, limit) != null;
}
function val(n) { return n == null ? '-' : '' + n; }
function triplet(x) {
	return join('/', [val(metric(x?.rsrp_dbm,-199,-1)),val(metric(x?.rsrq_db,-99,99)),val(metric(x?.snr_db,-99,99))]);
}
function branches(a) {
	if (type(a) != 'array' || !length(a) || length(a) > 16) return '-';
	let levels = [];
	for (let n in a) push(levels,val(metric(n,-199,-1)));
	return join('/',levels);
}
function conflict(a,b) { return a != null && b != null && a !== b; }
let cells = {}, counts = {}, seen = {}, good = 0;
function sample(s, index_no) {
	let t = s.telemetry, src = t.sources ?? {};
	if (index_no == 1) {
		let v = s.build?.vtmodem_version;
		printf('build=%s vt=%s kernel=%s\n', val(metric(s.build?.build_run,1,999999)),
			type(v) == 'string' && length(v) <= 16 && match(v,/^release-[0-9]+$/) ? v : '?',
			match(readfile('/proc/sys/kernel/osrelease', 80) ?? '', /^[0-9.]+/)?.[0] ?? '?');
	}
	if (!s.present || t.stale !== false || t.busy || t.error) {
		printf('%02d %s\n', index_no, !s.present ? 'absent' : (t.busy ? 'busy' : 'stale')); return;
	}
	let net = valid(src.serving,20) ? s.serving : null;
	let loc = valid(src.location,15) ? s.location : null;
	let at = valid(src.t99_radio,15) ? s.t99_radio : null, main = null;
	if (type(at?.cells) == 'array') for (let c in at.cells) if (c?.role == 'primary') { main = c; break; }
	let sig = valid(src.qmi_signal,15) ? s.qmi_signal : null;
	let rf = valid(src.qmi_radio,40) ? s.qmi_radio : null;
	let wan = valid(src.t99_session,15) ? s.t99_session : null;
	let rat = tag(net?.rat ?? loc?.rat, ['lte','umts','none']);
	let reg = tag(net ? net['Registration state'] : null,
		['registered','registration-denied','not-registered','not-registered-searching','unknown']);
	let ps = tag(net?.PS, ['attached','detached','unknown']);
	let forbidden = tag(net?.Forbidden, ['yes','no']);
	let no_service = net?.rat == 'none' || index(['no-service','none','power-save'], net?.Status) >= 0 ||
		index(['registration-denied','not-registered','not-registered-searching'], reg) >= 0 || forbidden == 'yes';
	// A negative fresh serving report also overrides measurements which
	// an older firmware still marks current during a detach.
	if (no_service) { loc = null; sig = null; at = null; main = null; rf = null; }
	let clash = conflict(net?.rat,loc?.rat) || conflict(net?.id,loc?.id) || conflict(net?.area,loc?.area);
	if (rat == 'lte') clash ||= conflict(net?.id,at?.cell_id) || conflict(loc?.id,at?.cell_id) ||
		conflict(loc?.channel,main?.earfcn) || conflict(loc?.code,main?.pci) ||
		conflict(net?.area,at?.tac) || conflict(loc?.area,at?.tac);
	else { main = null; at = null; rf = null; }
	let id = net?.id ?? loc?.id ?? at?.cell_id;
	let chan = metric(loc?.channel ?? main?.earfcn,0,262143), pci = metric(loc?.code ?? main?.pci,0,511);
	let band = metric(main?.band,1,256);
	let related = rat == 'lte' && !clash && chan != null && !conflict(main?.band,rf?.band) &&
		rf?.earfcn === chan && pci != null && rf?.pci === pci;
	if (related) band ??= metric(rf.band,1,256);
	let key = null;
	if (!clash && !no_service && reg == 'registered' && id != null && chan != null && pci != null) {
		key = sprintf('%J', [s.generation, net.MCC, net.MNC, rat, id, chan, pci]);
		cells[key] ??= length(keys(cells)) + 1;
	}
	let extra = [];
	if (related && key && type(rf?.secondary) == 'array') {
		for (let c in rf.secondary)
			if (c?.state == 'activated' && metric(c.band,1,256)) push(extra, 'B' + c.band);
	}
	let mark = sig ? src.qmi_signal.monotonic_ms : null;
	let fresh = type(mark) == 'int' && !seen[mark];
	if (fresh) seen[mark] = true;
	if (fresh && key && rat == 'lte' && metric(sig?.rsrp_dbm,-199,-1) != null) {
		counts[key] ??= [];
		push(counts[key],sig.rsrp_dbm); good++;
	}
	printf('%02d wan=%s rat=%s reg=%s ps=%s forbidden=%s%s cell=%s band=%s arfcn=%s pci_psc=%s QMI=%s age_s=%s %s AT=%s rx_dBm=%s RSCP=%s SCC=%s\n',
		index_no, wan?.up === true ? 'up' : (wan?.up === false ? 'down' : '?'), rat,
		reg, ps, forbidden, wan?.up === true && (no_service || ps == 'detached') ? ' wan_nas_conflict' : '',
		clash ? 'conflict' : (key ? '#' + cells[key] : '?'), band ? 'B' + band : '-',
		val(chan), val(pci), triplet(sig), val(metric(src.qmi_signal?.age_seconds,0,86400)),
		mark == null ? 'stale' : (fresh ? 'new' : 'repeat'),triplet(main),
		clash ? '-' : branches(at?.antenna_rsrp_dbm),
		rat == 'umts' ? val(metric(sig?.rscp_dbm,-199,-1)) : '-',
		length(extra) ? join('+',extra) : (related && key && type(rf?.secondary) == 'array' ? 'none-active' : '?'));
}
print('QMI/AT = RSRP dBm / RSRQ dB / SNR dB. Cell labels are local to this run.\n');
for (let i=1; i<=13; i++) {
	let s = read_status();
	if (s) sample(s,i);
	else printf('%02d status unavailable\n',i);
	if (i < 13) sleep(5000);
}
for (let key, values in counts) {
	sort(values, (a,b) => a-b);
	let n = length(values), m = int(n/2);
	printf('cell=#%d n=%d QMI_RSRP_dBm min=%g median=%g max=%g\n',cells[key],n,values[0],
		(values[m]+values[int((n-1)/2)])/2.0,values[-1]);
}
if (!good) print('No distinct LTE samples with a matching serving cell.\n');
