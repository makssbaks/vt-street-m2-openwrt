'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const src = fs.readFileSync(path.join(__dirname, '../../package/vtmodem/files/www/luci-static/resources/view/vtmodem/performance.js'), 'utf8');
let sync, poller, reads = 0, current, listener;
const rpc = { declare: def => {
	assert.equal(def.method, 'performance_status');
	return () => { reads++; return Promise.resolve(current); };
} };
const poll = {
	add(fn, seconds) { assert.equal(seconds, 2); poller = fn; },
	remove(fn) { assert.equal(fn, poller); poller = null; }
};
const doc = {
	hidden: false,
	addEventListener(name, fn) { assert.equal(name, 'visibilitychange'); listener = fn; },
	removeEventListener(name, fn) { assert.equal(fn, listener); listener = null; }
};
function E(tag, attrs, children) {
	return { tag, attrs, children, isConnected: false, replaceChildren(...nodes) { this.children = nodes; } };
}
class Observer {
	constructor(cb) { sync = cb; }
	observe() {}
	disconnect() { sync = null; }
}
const { measure, cpuLoad, bitrate, view } = new Function('vtNav', 'view', 'poll', 'rpc', 'document', 'MutationObserver', 'E', '_',
	src.replace('return view.extend({', 'const widget = view.extend({') + '\nreturn { measure, cpuLoad, bitrate, view: widget };')(
	{ header: id => E('h2', {}, [id]) }, { extend: x => x }, poll, rpc, doc, Observer, E, x => x);
const first = {
	boot_id: 'a', monotonic_ms: 10000,
	cpus: { cpu: [100,0,20,500,40,5,50,0], cpu0: [50,0,15,250,10,1,25,0] },
	live: { ifindex: 4, rx_bytes: '18446744073600000000', tx_bytes: '9007199254740993' }
};
const next = { ...first, monotonic_ms: 12000,
	cpus: { cpu: [140,0,30,530,50,5,60,0], cpu0: [80,0,25,250,10,1,35,0] },
	live: { ifindex: 4, rx_bytes: '18446744073625000000', tx_bytes: '9007199254990993' },
	offload: { software: 'on', hardware: 'off' }
};
assert.deepEqual(measure(first, next), {
	cpus: { cpu: { busy: 60, soft: 10 }, cpu0: { busy: 100, soft: 20 } }, rx: 100, tx: 1
});
for (const change of [{boot_id:'b'}, {monotonic_ms:10000}, {monotonic_ms:30000}])
	assert.equal(measure(first, { ...next, ...change }), null);
assert.equal(measure(first, { ...next, live: null }).cpus.cpu.busy, 60);
assert.equal(measure(first, { ...next, live: { ...next.live, ifindex: 5 } }).rx, null);
assert.equal(cpuLoad(first.cpus.cpu, first.cpus.cpu), null);
assert.equal(cpuLoad(next.cpus.cpu, first.cpus.cpu), null);
for (const bad of [null, '1e5', '-2', '18446744073709551616', '9'])
	assert.equal(bitrate('10', bad, 2000), null);
assert.equal(bitrate('10', '10', 2000), 0);

(async () => {
	const root = view.render();
	assert.equal(reads, 0);
	root.isConnected = true;
	sync();
	current = first;
	await poller();
	current = next;
	await poller();
	const content = () => JSON.stringify(root);
	for (const text of ['100,0 Мбит/с', '1,0 Мбит/с', '60,0 %', '20,0 %', 'CPU0', 'включено', 'выключено'])
		assert.ok(content().includes(text), text);
	const stale = poller, inFlight = poller();
	doc.hidden = true;
	listener();
	assert.equal(poller, null);
	await inFlight;
	await stale();
	assert.equal(reads, 3);
	doc.hidden = false;
	listener();
	current = { ...first, live: { ifindex: 5, rx_bytes: '0', tx_bytes: '0' } };
	await poller();
	assert.match(content(), /Ожидание второго замера/);
	// A new interface clears the old peaks. Small nonzero rates must be
	// visible in both the current sample and its corresponding peak.
	current = { ...next, live: { ifindex: 5, rx_bytes: '1250', tx_bytes: '1' } };
	await poller();
	for (const rate of ['5,0 кбит/с', '4,0 бит/с'])
		assert.equal(content().split(rate).length - 1, 2, rate);
	current = { ...current, monotonic_ms: 14000 };
	await poller();
	assert.equal(content().split('0,0 Мбит/с').length - 1, 2);
	for (const rate of ['5,0 кбит/с', '4,0 бит/с'])
		assert.ok(content().includes(rate), rate);
	root.isConnected = false;
	sync();
	assert.equal(poller, null);
	assert.equal(listener, null);
	assert.equal(sync, null);
	console.log('VT_MODEM_PERFORMANCE_JS_OK');
})().catch(err => { console.error(err); process.exitCode = 1; });
