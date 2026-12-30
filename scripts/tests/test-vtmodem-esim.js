'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const src = fs.readFileSync(path.join(__dirname,
	'../../package/vtmodem/files/www/luci-static/resources/view/vtmodem/esim.js'), 'utf8');
function element(tag, attrs, children = []) {
	return { tag, attrs, children, textContent: '',
		get firstChild() { return this.children[0]; },
		appendChild(c) { this.children.push(c); },
		removeChild(c) { this.children.splice(this.children.indexOf(c), 1); }
	};
}
function text(node) {
	return typeof node === 'string' ? node : node.textContent + node.children.map(text).join(' ');
}
const idle = { state: 'idle', generation: '1-1:4' };
const waiting = { state: 'pending', generation: idle.generation };
const done = { state: 'done', generation: idle.generation, checked_at: 1700000000,
	slots: [{ number: 1, active: true, card: 'present', euicc: false },
		{ number: 2, active: false, card: 'present', euicc: true, eid_suffix: '0234' }] };

async function harness(replies, writable = true) {
	const calls = [];
	const rpc = { declare: definition => async (...args) => {
		calls.push([definition.method, ...args]);
		assert.equal(definition.object, 'vtmodem');
		return replies.shift();
	} };
	const page = new Function('vtNav', 'view', 'rpc', 'E', '_', 'window', 'L', src)(
		{ header: id => element('h2', {}, [id]) }, { extend: x => x }, rpc, element, x => x,
		{ setTimeout: fn => fn() }, { hasViewPermission: () => writable });
	const root = page.render(await page.load());
	return { calls, root, button: root.children[0].children[2] };
}

(async function() {
	const h = await harness([idle, waiting, waiting, done]);
	assert.deepEqual(h.calls, [['esim_status']], 'Opening the page only reads the cache');
	assert.match(text(h.root), /Проверить слоты/);
	const started = h.button.attrs.click();
	assert.equal(h.button.disabled, true);
	h.button.attrs.click();
	await started;
	assert.deepEqual(h.calls, [['esim_status'], ['esim_start', '1-1:4'], ['esim_status'], ['esim_status']]);
	assert.match(text(h.root), /Модем обнаружил чип eSIM/);
	assert.match(text(h.root), /•••• 0234/);
	assert.equal(h.button.disabled, false);
	const reader = await harness([idle, done], false);
	assert.match(text(reader.root), /Обновить состояние/);
	await reader.button.attrs.click();
	assert.deepEqual(reader.calls, [['esim_status'], ['esim_status']]);
	assert.match(text(reader.root), /Модем обнаружил чип eSIM/);
	const malformed = await harness([{...done, slots: [null]}]);
	assert.doesNotMatch(text(malformed.root), /Модем обнаружил чип eSIM/);

	const sim = await harness([{ ...done, slots: done.slots.slice(0, 1) }]);
	assert.match(text(sim.root), /В доступных слотах eSIM не обнаружена/);
	assert.doesNotMatch(text(sim.root), /••••/);
	const unknown = await harness([{ ...done, slots: [{ ...done.slots[0], euicc: null }] }]);
	assert.match(text(unknown.root), /Модем не сообщил тип карты/);
	const wrong = await harness([idle, waiting, { ...done, generation: '1-1:7' }]);
	await wrong.button.attrs.click();
	assert.match(text(wrong.root), /Модем сменился/);
	assert.doesNotMatch(text(wrong.root), /0234/);
	const missing = await harness([{ state: 'unsupported' }, idle]);
	await missing.button.attrs.click();
	assert.deepEqual(missing.calls, [['esim_status'], ['esim_status']], 'A new device needs an explicit probe');
	const stuck = await harness([idle, ...Array(32).fill(waiting)]);
	await stuck.button.attrs.click();
	assert.ok(stuck.calls.length <= 26);
	assert.match(text(stuck.root), /Время ожидания истекло/);
	assert.equal(stuck.button.disabled, false);
	console.log('VT_MODEM_ESIM_VIEW_OK');
})().catch(err => { console.error(err); process.exitCode = 1; });
