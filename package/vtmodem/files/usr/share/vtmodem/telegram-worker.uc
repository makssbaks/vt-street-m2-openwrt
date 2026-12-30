'use strict';
import { mkstemp, access, open } from 'fs';
import { sha256 } from 'digest';
import { account, TEST, REPORT } from './telegram.uc';
import { candidates, chunks, payload, outcome } from './telegram-core.uc';
import { CACHE_DIR, monotonic_ms, write_json, read_json, detect_modem } from './telemetry-cache.uc';
import { worker_command } from './collector-core.uc';

// Neither message content nor the bot URL can appear in ps, logread or a
// named temporary file. argv only contains inherited descriptor numbers.
function post(config, text) {
	if (account()?.revision != config.revision) return 'changed';
	let url = mkstemp(), body = mkstemp();
	if (!url || !body) {
		if (url) url.close();
		if (body) body.close();
		return 'offline';
	}
	let spec = 'url = "https://api.telegram.org/bot' + config.token + '/sendMessage"\n';
	let data = payload(config.chat, text);
	if (url.write(spec) !== length(spec) || body.write(data) !== length(data) ||
	    !url.seek(0) || !body.seek(0)) {
		body.close(); url.close();
		return 'offline';
	}
	let reply = worker_command(['/usr/bin/curl', '-q', '--silent', '--proto', '=https',
		'--cacert', '/etc/ssl/certs/ca-certificates.crt', '--connect-timeout', '5', '--max-time', '12',
		'--max-filesize', '65536', '--proxy', config.proxy, '--config', '/proc/self/fd/' + url.fileno(),
		'--header', 'Content-Type: application/json', '--data-binary', '@/proc/self/fd/' + body.fileno()], 13500);
	body.close(); url.close();
	return outcome(reply);
}

let config = account();
if (!config) exit(0);
let lock = open(CACHE_DIR + '/telegram-worker.lock', 'w');
if (!lock || !lock.lock('xn')) exit(1);
let seen = null, progress = {}, report = { revision: config.revision, sent: 0, state: 'starting' };
let next = 0, source = null;
function save_report() {
	report.checked = monotonic_ms();
	write_json(REPORT, report);
}
function poll() {
	let m = detect_modem();
	if (m?.type != 't99w175') return 'absent';
	if (access(CACHE_DIR + '/jobs/active') || read_json(CACHE_DIR + '/status.json')?.busy) return 'busy';
	let r = worker_command(['/usr/bin/vt-sms','-t','9000','-d',m.at_port,'list-forward'], 9500);
	if (!r.ok || detect_modem()?.generation != m.generation) return 'read';
	let listed = json(r.output);
	if (!listed?.ok || type(listed.messages) != 'array') return 'read';
	if (listed.sim !== config.sim) { source = null; return 'sim'; }
	// Once space is freed, newly visible old messages must be baselined again.
	if (listed.truncated) { source = null; return 'overflow'; }
	if (listed.storage != 'MT' && listed.storage != 'SM') return 'read';
	let identity = m.generation + '/' + listed.storage;
	let batch = candidates(listed.messages, seen ?? {}, sha256);
	// At boot and after any reconfiguration the existing inbox is a baseline.
	// Nothing in it (even a partially assembled SMS) may be sent retroactively.
	// A temporary empty listing must not turn old messages into new ones.
	// Retain the hashes across omissions. Rebaseline on device/storage
	// changes and at a fixed cap instead of evicting individual receipts.
	if (!seen || identity != source || length(keys(seen)) >= 2048) {
		source = identity;
		seen = batch.visible;
		progress = {};
		return 'ready';
	}
	for (let id in keys(progress)) if (!batch.visible[id]) {
		seen[id] = true;
		delete progress[id];
	}
	let budget = 5;
	for (let message in batch.made) {
		let key = message.ids[0], pieces = chunks(message);
		for (let i = progress[key] ?? 0; i < length(pieces); i++) {
			if (budget-- <= 0) return 'pending';
			let state = post(config, pieces[i]);
			if (state == 'uncertain') {
				for (let id in message.ids) seen[id] = true;
				report.uncertain = time();
			}
			if (state != 'sent') return state;
			progress[key] = i + 1;
			sleep(1100);
		}
		delete progress[key];
		for (let id in message.ids) seen[id] = true;
		report.sent++;
		report.last_sent = time();
	}
	return batch.waiting ? 'parts' : 'ready';
}
while (account()?.revision == config.revision) {
	let req = read_json(TEST, 256);
	if (req && !req.claimed && req.revision == config.revision && monotonic_ms() - req.at < 75000) {
		// Claim before sending. A restarted worker never repeats an uncertain POST.
		req.claimed = true;
		if (write_json(TEST, req)) {
			report.test = post(config, 'VT Modem · Проверка связи с Telegram');
			report.test_at = req.at;
			save_report();
		}
	}
	if (monotonic_ms() >= next) {
		try { report.state = poll(); } catch (e) { report.state = 'read'; }
		save_report();
		next = monotonic_ms() + (report.state == 'limit' ? 120000 : 30000);
	}
	sleep(3000);
}
