'use strict';
'require view';
'require rpc';

var readStatus = rpc.declare({
	object: 'vtmodem', method: 'esim_status', expect: {}, reject: true
});
var startProbe = rpc.declare({
	object: 'vtmodem', method: 'esim_start', params: [ 'generation' ], expect: {}, reject: true
});

function slotCard(slot) {
	function item(label, value) {
		return E('div', { 'style': 'display:flex;justify-content:space-between;gap:12px;padding:5px 0' }, [
			E('span', { 'style': 'opacity:.75' }, [ label ]), E('strong', {}, [ value ])
		]);
	}
	var title = _('Слот') + ' ' + slot.number;
	var card = slot.card === 'present' ? _('Установлена') : slot.card === 'absent' ? _('Нет карты') : _('Неизвестно');
	var eid = typeof slot.eid_suffix === 'string' && /^[0-9]{4}$/.test(slot.eid_suffix) ?
		'•••• ' + slot.eid_suffix : _('Недоступен');
	return E('div', { 'style': 'border:1px solid rgba(127,127,127,.35);border-radius:8px;padding:14px' }, [
		E('h4', {}, [ title ]),
		item(_('Состояние'), slot.active ? _('Активен') : _('Неактивен')),
		item(_('SIM-карта'), card),
		item(_('Чип eUICC'), slot.euicc === true ? _('Обнаружен') :
			slot.euicc === false ? _('Нет') : _('Нет данных')),
		slot.euicc === true ? item('EID', eid) : ''
	]);
}

function resultPane(data) {
	var messages = {
		unsupported: _('Для проверки нужен T99W175 с доступным каналом QMI.'),
		idle: _('Проверка ещё не выполнялась для этого модема или прошлый результат устарел.'),
		pending: _('Идёт проверка слотов…'),
		changed: _('Модем сменился. Обновите состояние перед проверкой.'),
		busy: _('Модем занят или последняя проверка была менее 10 секунд назад. Повторите позже.'),
		timeout: _('Время ожидания истекло. Проверьте результат позже.'),
		failed: _('Не удалось прочитать слоты через QMI. Наличие eSIM неизвестно.'),
		unknown: _('Модем вернул неполные данные о слотах. Наличие eSIM неизвестно.')
	};
	if (data.state !== 'done' || !Array.isArray(data.slots) || !data.slots.length ||
		!data.slots.every(function(slot) { return slot && Number.isInteger(slot.number); }))
		return E('p', {}, [ messages[data.state] || _('Нет связи со службой VT Modem.') ]);
	var found = data.slots.some(function(s) { return s.euicc === true; });
	var unknown = data.slots.some(function(s) { return s.euicc == null && s.card !== 'absent'; });
	return E('div', {}, [
		E('h3', {}, [ found ? _('Модем обнаружил чип eSIM') :
			unknown ? _('Модем не сообщил тип карты') : _('В доступных слотах eSIM не обнаружена') ]),
		E('div', { 'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,240px),1fr));gap:12px;margin:12px 0' },
			data.slots.map(slotCard)),
		E('p', { 'style': 'opacity:.75' }, [ 'QMI UIM' + (Number.isFinite(data.checked_at)
			? ' · ' + new Date(data.checked_at * 1000).toLocaleString() : '') ])
	]);
}

return view.extend({
	load: function() {
		return readStatus().catch(function() { return { state: 'unavailable' }; });
	},

	render: function(initial) {
		var writable = L.hasViewPermission() === true;
		var output = E('div', { 'role': 'status', 'aria-live': 'polite' });
		var data = initial || {}, button = E('button', {
			'class': 'btn cbi-button-action', 'type': 'button', 'click': check
		});
		function show(next) {
			data = next || {};
			button.textContent = !writable || !data.generation || data.state === 'pending' ?
				_('Обновить состояние') : _('Проверить слоты');
			while (output.firstChild) output.removeChild(output.firstChild);
			output.appendChild(resultPane(data));
		}
		function check() {
			if (button.disabled) return;
			button.disabled = true;
			var generation = data.generation, probe = writable && generation && data.state !== 'pending';
			var attempts = 0;
			function receive(reply) {
				if (generation && reply && reply.generation && generation !== reply.generation)
					return show({ state: 'changed' });
				show(reply);
				if (data.state !== 'pending') return;
				if (++attempts >= 25) return show({ state: 'timeout' });
				return new Promise(function(resolve) { window.setTimeout(resolve, 800); }).then(function() {
					if (output.isConnected !== false) return readStatus().then(receive);
				});
			}
			return (probe ? startProbe(generation) : readStatus()).then(receive)
				.catch(function() { show({ state: 'unavailable' }); })
				.then(function() { button.disabled = false; });
		}
		show(data);
		return E('div', {}, [
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('Слоты SIM и eSIM') ]),
				E('p', {}, [ _('Проверка считывает состояние слотов T99W175. Активная SIM и подключение остаются без изменений.') ]),
				button, output
			]),
			E('p', { 'class': 'cbi-map-descr' }, [
				_('Если модем передал EID, показаны последние четыре цифры. Управление профилями и переключение слотов пока недоступны.')
			])
		]);
	},
	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
