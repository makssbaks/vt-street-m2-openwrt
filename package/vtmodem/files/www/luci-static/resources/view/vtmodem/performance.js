'use strict';
'require view';
'require poll';
'require rpc';

var readPerformance = rpc.declare({
	object: 'vtmodem', method: 'performance_status', expect: {}, reject: true
});

function cpuLoad(a, b) {
	if (!Array.isArray(a) || !Array.isArray(b) || a.length !== 8 || b.length !== 8) return null;
	var total = 0, delta = [];
	for (var i = 0; i < 8; i++) {
		if (!Number.isSafeInteger(a[i]) || !Number.isSafeInteger(b[i]) || a[i] < 0 || b[i] < a[i]) return null;
		delta[i] = b[i] - a[i];
		total += delta[i];
	}
	// Idle and I/O wait are not busy time. softirq is part of busy time.
	return total > 0 ? { busy: 100 * (total - delta[3] - delta[4]) / total, soft: 100 * delta[6] / total } : null;
}

function bitrate(a, b, ms) {
	if (![a, b].every(function(n) {
		return typeof n === 'string' && /^(0|[1-9][0-9]{0,19})$/.test(n) &&
			(n.length < 20 || n <= '18446744073709551615');
	})) return null;
	// Keep uint64 accuracy until after subtraction. On old browsers do not
	// approximate a rate from counters beyond Number's safe range.
	var big = typeof BigInt === 'function';
	if (!big && (!Number.isSafeInteger(+a) || !Number.isSafeInteger(+b))) return null;
	var bytes = big ? Number(BigInt(b) - BigInt(a)) : b - a;
	return bytes >= 0 && Number.isSafeInteger(bytes) ? bytes * 8 / ms / 1000 : null;
}

function measure(a, b) {
	if (!a || !b || !a.boot_id || a.boot_id !== b.boot_id ||
		!Number.isSafeInteger(a.monotonic_ms) || !Number.isSafeInteger(b.monotonic_ms)) return null;
	var ms = b.monotonic_ms - a.monotonic_ms;
	if (ms < 500 || ms > 10000) return null;
	var cpus = {}, rx = null, tx = null;
	Object.keys(b.cpus || {}).forEach(function(id) {
		if (/^cpu[0-9]{0,3}$/.test(id)) cpus[id] = cpuLoad((a.cpus || {})[id], b.cpus[id]);
	});
	if (a.live && b.live && a.live.ifindex > 0 && a.live.ifindex === b.live.ifindex) {
		rx = bitrate(a.live.rx_bytes, b.live.rx_bytes, ms);
		tx = bitrate(a.live.tx_bytes, b.live.tx_bytes, ms);
	}
	return { cpus: cpus, rx: rx, tx: tx };
}

function value(n, unit) {
	return Number.isFinite(n) ? n.toFixed(1).replace('.', ',') + ' ' + unit : '—';
}

function formatRate(mbps) {
	if (!Number.isFinite(mbps) || mbps < 0) return '—';
	if (mbps === 0 || mbps >= 1) return value(mbps, _('Мбит/с'));
	if (mbps >= 0.001) return value(mbps * 1000, _('кбит/с'));
	return value(mbps * 1000000, _('бит/с'));
}

function offloadName(option) {
	if (option === 'default') return _('по умолчанию выключено');
	return option === 'on' ? _('включено') : option === 'off' ? _('выключено') : _('нет данных');
}

function panel(sample, data, peaks) {
	var settings = sample.offload || {};
	var cards = ['rx', 'tx'].map(function(key) {
		var peak = peaks[key];
		return E('div', { 'style': 'flex:1 1 13rem;padding:1rem;border:1px solid #8885;border-radius:10px' }, [
			E('div', {}, [key === 'rx' ? _('Приём · RX') : _('Передача · TX')]),
			E('strong', { 'style': 'font-size:1.55rem' }, [formatRate(data && data[key])]),
			E('div', {}, [ _('Пик'), ' ', formatRate(peak && peak.rate), ' · CPU ', value(peak && peak.busy, '%') ])
		]);
	});
	var rows = Object.keys(data && data.cpus || {}).map(function(id) {
		var load = data.cpus[id];
		return E('div', { 'style': 'display:grid;grid-template-columns:4fr 6fr 4fr;align-items:center;gap:.45rem;margin:.75rem 0' }, [
			E('strong', {}, [id === 'cpu' ? _('Весь CPU') : id.toUpperCase()]),
			E('div', {}, [value(load && load.busy, '%'), load ? E('div', {
				'style': 'height:6px;border-radius:3px;background:#8883;overflow:hidden'
			}, [ E('div', { 'style': 'height:100%;background:#10988a;width:' + load.busy + '%' }) ]) : '']),
			E('div', {}, ['softirq ', value(load && load.soft, '%')])
		]);
	});
	return E('div', {}, [
		E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:.8rem;margin:1rem 0' }, cards),
		!sample.live ? E('p', {}, [_('Счётчики wwan0 недоступны.')]) : '',
		!data ? E('p', {}, [_('Ожидание второго замера…')]) : '',
		E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [_('Загрузка процессора')]),
			rows.length ? E('div', {}, rows) : '',
			E('p', {}, [_('Каждая строка CPU с номером показывает отдельный логический процессор. В общую нагрузку входит softirq — время обработки программных прерываний.')])
		]),
		E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [_('Ускорение потоков · настройки UCI')]),
			E('p', {}, [_('Программное'), ' — ', offloadName(settings.software)]),
			E('p', {}, [_('Аппаратное'), ' — ', offloadName(settings.hardware)]),
			E('p', {}, [_('Эти настройки не подтверждают, что ускорение работает для трафика USB-модема.')])
		])
	]);
}

return view.extend({
	render: function() {
		var last = null, source = null, peaks = {}, generation = 0, active = false, mounted = false, pending = false;
		var body = E('div', {}, [_('Получение показаний…')]);
		var root = E('div', { 'style': 'overflow-wrap:anywhere' }, [
			E('p', {}, [_('Оставьте страницу открытой и запустите тест скорости на другом устройстве в сети. Каждые 2 секунды сравниваются загрузка CPU и весь трафик wwan0. Возле каждого пика указан CPU за тот же интервал.')]),
			E('button', { 'class': 'btn', 'type': 'button', 'click': function() {
				peaks = {};
				if (last) body.replaceChildren(panel(last, null, peaks));
				last = null;
			} }, [_('Сбросить пики')]), body
		]);

		function refresh() {
			if (!active || pending || document.hidden || !root.isConnected) return;
			pending = true;
			var token = generation;
			return readPerformance().then(function(s) {
				if (token !== generation) return;
				if (!s || !s.cpus || !s.cpus.cpu || !s.boot_id || !Number.isSafeInteger(s.monotonic_ms))
					throw new Error();
				var id = s.boot_id + '/' + (s.live || {}).ifindex;
				if (source !== id) peaks = {};
				source = id;
				var data = measure(last, s);
				if (data && data.cpus.cpu) ['rx', 'tx'].forEach(function(key) {
					if (data[key] > 0 && (!peaks[key] || data[key] > peaks[key].rate))
						peaks[key] = { rate: data[key], busy: data.cpus.cpu.busy };
				});
				last = s;
				body.replaceChildren(panel(s, data, peaks));
			}).catch(function() {
				if (token !== generation) return;
				last = null;
				body.textContent = _('Нет свежих данных. Повторный запрос через 2 секунды.');
			}).finally(function() { pending = false; });
		}

		function sync() {
			var visible = root.isConnected && !document.hidden;
			if (active !== visible) {
				active = visible;
				generation++;
				last = null;
				if (active) poll.add(refresh, 2);
				else poll.remove(refresh);
			}
			if (root.isConnected) mounted = true;
			else if (mounted) {
				observer.disconnect();
				document.removeEventListener('visibilitychange', sync);
			}
		}
		var observer = new MutationObserver(sync);
		observer.observe(document.documentElement, { childList: true, subtree: true });
		document.addEventListener('visibilitychange', sync);
		sync();
		return root;
	},
	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
