'use strict';
import { readfile, open, mkdir, chmod, lstat } from 'fs';
import { CACHE_DIR, read_json, write_json, monotonic_ms, cached_status } from './telemetry-cache.uc';

const private_dir = '/etc/vtmodem/notify';
const settings = private_dir + '/settings.json';
const TEST = CACHE_DIR + '/telegram-test.json';
const REPORT = CACHE_DIR + '/telegram-report.json';

function valid_proxy(v) {
	if (v === '') return true;
	if (type(v) != 'string' || index(v, chr(0)) >= 0) return false;
	let m = match(v, /^(socks5h|http):\/\/([0-9]{1,3}(\.[0-9]{1,3}){3}):([1-9][0-9]{0,4})$/);
	if (!m || +m[4] > 65535) return false;
	for (let octet in split(m[2], '.'))
		if (+octet > 255 || (length(octet) > 1 && substr(octet,0,1) == '0')) return false;
	return true;
}
function valid_account(c) {
	return c?.enabled === true && type(c.token) == 'string' && index(c.token, chr(0)) < 0 &&
		match(c.token, /^[1-9][0-9]{4,15}:[A-Za-z0-9_-]{20,128}$/) != null &&
		type(c.chat) == 'string' && index(c.chat, chr(0)) < 0 && match(c.chat, /^-?[1-9][0-9]{0,18}$/) != null &&
		type(c.sim) == 'string' && index(c.sim, chr(0)) < 0 && match(c.sim, /^[0-9]{19,20}$/) != null &&
		type(c.revision) == 'string' && index(c.revision, chr(0)) < 0 && match(c.revision, /^[0-9a-f-]{36}$/) != null && valid_proxy(c.proxy);
}
function account() {
	if (lstat(private_dir)?.type != 'directory' || lstat(settings)?.type != 'file') return null;
	let c = read_json(settings, 2048);
	return valid_account(c) ? c : null;
}
function telegram_status() {
	let c = account(), report = read_json(REPORT, 2048), req = read_json(TEST, 256);
	if (!c) return { ok: true, enabled: false, revision: '' };
	if (report?.revision != c.revision) report = {};
	let age = monotonic_ms() - (report.checked ?? -120000);
	return { ok: true, enabled: true, revision: c.revision, chat: c.chat, proxy: c.proxy,
		sim_suffix: substr(c.sim, -4), sent: report.sent ?? 0, last_sent: report.last_sent, uncertain: report.uncertain,
		state: !report.checked ? 'starting' : age > 180000 ? 'stale' : report.state,
		test: req?.revision != c.revision ? null : report.test_at == req.at ? report.test :
			(monotonic_ms() - req.at < 95000 ? 'pending' : 'uncertain') };
}
function configure(args, old, revision, status) {
	if (args?.confirm !== true || args.revision !== (old?.revision ?? '') || type(args.enabled) != 'bool')
		return { error: 'stale' };
	if (!args.enabled) return { enabled: false };
	if (status?.type != 't99w175' || !status.iccid || status.telemetry?.stale !== false ||
	    status.telemetry?.sources?.iccid?.stale !== false) return { error: 'sim' };
	// A stored token must not silently authorize a different recipient or SIM.
	if (!args.token && old && (args.chat != old.chat || status.iccid != old.sim || args.proxy != old.proxy))
		return { error: 'reenter' };
	let c = { enabled: true, revision, chat: args.chat, token: args.token || old?.token,
		proxy: args.proxy, sim: status.iccid };
	return valid_account(c) ? c : { error: 'invalid' };
}
function telegram_save(args) {
	let lock = open(CACHE_DIR + '/telegram.lock', 'w');
	if (!lock || !lock.lock('xn')) {
		if (lock) lock.close();
		return { ok: false, error: 'busy' };
	}
	let revision = trim(readfile('/proc/sys/kernel/random/uuid') ?? '');
	let c = configure(args, account(), revision, args.enabled ? cached_status() : null);
	if (c.error) { lock.close(); return { ok: false, error: c.error }; }
	if (lstat(private_dir) == null) mkdir(private_dir, 0700);
	let saved = lstat(private_dir)?.type == 'directory' && chmod(private_dir, 0700) && write_json(settings, c);
	lock.close();
	if (!saved) return { ok: false, error: 'save' };
	// The separate procd instance never restarts the collector or the WAN.
	let rc = system('/etc/init.d/vtmodem-forward reload >/dev/null 2>&1', 4000);
	return rc === 0 ? telegram_status() : { ok: false, error: 'service' };
}
function telegram_test(args) {
	let c = account(), now = monotonic_ms();
	if (!c || args?.confirm !== true || args.revision !== c.revision)
		return { ok: false, error: 'stale' };
	let req = read_json(TEST, 256);
	if (req && req.revision == c.revision && now - req.at < 95000 && read_json(REPORT, 2048)?.test_at != req.at) return { ok: false, error: 'busy' };
	return { ok: write_json(TEST, { revision: c.revision, at: now }) };
}
export { telegram_status, telegram_save, telegram_test, configure, account, valid_account, TEST, REPORT };
