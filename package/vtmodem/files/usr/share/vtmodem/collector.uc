'use strict';

import { access } from 'fs';
import { CACHE_DIR, read_json, detect_modem, write_json, monotonic_ms } from './telemetry-cache.uc';
import { JOB_DIR, active_job, finish_job, recover_interrupted_job, recover_orphaned_claim, maintain_jobs, run_sms_job } from './sms-jobs.uc';
import { parse_scan, worker_command, specs, new_cache, same_endpoints, collect_round } from './collector-core.uc';
import { run_esim } from './esim.uc';

// The shell launcher owns the inherited singleton flock. Child commands keep
// that descriptor too: a replacement daemon cannot overlap an orphaned worker.
function run_diagnostic(d, modem) {
	let file = CACHE_DIR + '/diagnostic.json';
	// Claim before sending any command. Never replay after process failure.
	d.running = true;
	if (!write_json(file, d)) return;
	d.ok = false;
	if (d.generation == modem?.generation && modem?.type == 't99w175' &&
	    modem.control_device == '/dev/cdc-wdm0' &&
	    monotonic_ms() - d.start < 15000 && index(['scan','recover'], d.action) >= 0) {
		let res = worker_command(['/usr/libexec/vtmodem-diagnostic', d.action, d.generation], 130000);
		d.ok = res.ok;
		if (res.ok && d.action == 'scan') {
			d.networks = parse_scan(res.output);
			d.ok = d.networks != null;
		}
		if (!d.ok && match(trim(res.output), /^[A-Z_]{2,32}$/)) d.reason = trim(res.output);
	}
	d.running = false;
	d.done = true;
	write_json(file, d);
}

recover_interrupted_job();
let cache = null, attempted = {}, queries = [], next = 0, completion = null, next_gc = 0, heartbeat = 0, usb_check = 0;
function publish(value) { return write_json(CACHE_DIR + '/status.json', value); }
while (true) {
	let now = monotonic_ms();
	// The SMS and eSIM admission limit is 15 s. Retry failed writes each tick.
	if (now >= heartbeat && write_json(CACHE_DIR + '/heartbeat.json', { monotonic_ms: now }))
		heartbeat = now + 3000;
	let d = read_json(CACHE_DIR + '/diagnostic.json');
	// In the idle path, enumerate USB once per second instead of every
	// queue tick. Recheck immediately for any pending hardware operation.
	if (cache && now < next && now < usb_check && !completion &&
	    !access(JOB_DIR + '/active') && !access(CACHE_DIR + '/esim-pending.json') &&
	    (!d || d.done || d.running)) {
		sleep(500); continue;
	}
	let modem = detect_modem();
	usb_check = now + 1000;
	if (!same_endpoints(cache, modem)) {
		cache = new_cache(modem, now, time());
		queries = modem ? specs(modem) : []; attempted = {}; next = 0;
		publish(cache);
	}
	// Publication failure must not discard a known terminal result or rerun
	// its write. Keep retrying that result before accepting any more work.
	if (completion) {
		if (finish_job(completion.job, completion.result)) {
			completion = null; cache.busy = null; publish(cache); next = 0;
		}
		else { sleep(500); continue; }
	}
	if (access(JOB_DIR + '/active')) recover_orphaned_claim();
	if (now >= next_gc) { maintain_jobs(); worker_command([ "/usr/libexec/vtmodem-clock" ], 1500); next_gc = now + 60000; }
	let job = active_job();
	if (!job && d && !d.running && !d.done) {
		cache.busy = d.action; publish(cache);
		run_diagnostic(d, modem);
		cache = null;
		continue;
	}
	if (!job) run_esim(modem, worker_command);
	if (job?.state == 'queued') {
		cache.busy = 'sms'; publish(cache);
		job.state = 'running';
		if (write_json(JOB_DIR + '/' + job.id + '.json', job)) {
			job.state = 'queued';
			let result;
			try { result = run_sms_job(job, modem, worker_command, monotonic_ms, detect_modem); }
			catch (e) { result = { ok: false, outcome_unknown: job.kind != 'list', error: 'SMS worker failed' }; }
			if (!finish_job(job, result)) completion = { job, result };
		}
		cache.busy = completion ? 'sms' : null; publish(cache); next = 0;
	}
	else if (now >= next) {
		if (modem) collect_round(cache, modem, queries, attempted, worker_command,
			monotonic_ms, time, () => access(JOB_DIR + '/active'), publish);
		else { cache.monotonic_ms = now; cache.updated_at = time(); publish(cache); }
		next = now + 5000;
	}
	sleep(500);
}
