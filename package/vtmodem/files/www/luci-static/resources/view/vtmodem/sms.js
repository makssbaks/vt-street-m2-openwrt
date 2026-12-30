'use strict';
'require view';
'require rpc';
'require ui';

var callSmsListStart = rpc.declare({
	object: 'vtmodem', method: 'sms_list_start', params: [ 'request_id' ], expect: {}, reject: true
});
var callSmsSendStart = rpc.declare({
	object: 'vtmodem', method: 'sms_send_start', params: [ 'phone', 'text', 'request_id' ], expect: {}, reject: true
});
var callSmsDeleteStart = rpc.declare({
	object: 'vtmodem', method: 'sms_delete_start', params: [ 'messages', 'request_id' ], expect: {}, reject: true
});
var callSmsJobStatus = rpc.declare({
	object: 'vtmodem', method: 'sms_job_status', params: [ 'job_id' ], expect: {}, reject: true
});
var callOutbox = rpc.declare({
	object: 'vtmodem', method: 'sms_outbox', expect: {}, reject: true
});
var callArchive = rpc.declare({
	object: 'vtmodem', method: 'sms_archive', expect: {}, reject: true
});
var callForget = rpc.declare({
	object: 'vtmodem', method: 'sms_forget', params: [ 'job_id' ], expect: {}, reject: true
});
var pendingJobKey = 'vtmodem.sms.pending.v1';

function text(v) {
	return (v === null || v === undefined || v === '') ? '-' : String(v);
}

function mergeMessages(messages) {
	var groups = Object.create(null), out = [];
	var windowMs = 10 * 60 * 1000;

	function integer(v, min, max) {
		return v !== null && v !== undefined && v !== '' &&
			Number.isInteger(Number(v)) && Number(v) >= min && Number(v) <= max;
	}

	function separate(m, complete, reason) {
		out.push({
			sender: m.sender || '', time: m.time || '', text: m.text || '',
			ids: [ Number(m.id) ], complete: complete, parts_count: 1,
			parts: [ { id: Number(m.id), fingerprint: m.fingerprint } ],
			total: Number(m.concat_total || 0), merge_warning: reason || ''
		});
	}

	(Array.isArray(messages) ? messages : []).forEach(function(m) {
		if (!m || typeof(m) !== 'object')
			return;
		var total = Number(m.concat_total || 0);
		var seq = Number(m.concat_seq || 0);
		if (total === 0 && seq === 0 || total === 1 && seq === 1) {
			separate(m, true);
			return;
		}
		if (!integer(m.concat_total, 2, 255) || !integer(m.concat_seq, 1, total) ||
			!integer(m.concat_ref, 0, 65535) ||
			(m.dcs != null && !integer(m.dcs, 0, 255))) {
			separate(m, false, _('Некорректные данные составной SMS; часть показана отдельно.'));
			return;
		}
		var timestamp = Date.parse(m.time || '');
		if (!Number.isFinite(timestamp)) {
			separate(m, false, _('Неизвестно время составной SMS; часть показана отдельно.'));
			return;
		}
		var key = JSON.stringify([ m.source || 0, m.sender || '', Number(m.concat_ref), total,
			m.dcs == null ? null : Number(m.dcs) ]);
		if (!groups[key])
			groups[key] = [];
		groups[key].push({ message: m, seq: seq, timestamp: timestamp });
	});

	function finish(parts) {
		if (!parts.length)
			return;
		var total = Number(parts[0].message.concat_total);
		var seen = Object.create(null), ambiguous = false;
		parts.forEach(function(p) {
			if (seen[p.seq])
				ambiguous = true;
			seen[p.seq] = true;
		});
		// Do not guess which message owns a repeated sequence/reference, even
		// when duplicate text looks identical. Each uncertain part keeps its ID.
		// Chained arrivals spanning the window are also kept separate rather
		// than split at an arbitrary point which could mix two real messages.
		if (ambiguous || parts[parts.length - 1].timestamp - parts[0].timestamp > windowMs) {
			parts.forEach(function(p) {
				separate(p.message, false, _('Принадлежность частей неоднозначна; они показаны отдельно.'));
			});
			return;
		}
		var first = parts[0].message;
		parts.sort(function(a, b) { return a.seq - b.seq; });
		var complete = true;
		for (var i = 1; i <= total; i++)
			if (!seen[i])
				complete = false;
		out.push({
			sender: first.sender || '', time: first.time || '',
			text: parts.map(function(p) { return p.message.text || ''; }).join(''),
			ids: parts.map(function(p) { return Number(p.message.id); }),
			parts: parts.map(function(p) {
				return { id: Number(p.message.id), fingerprint: p.message.fingerprint };
			}),
			complete: complete, parts_count: parts.length, total: total
		});
	}

	Object.keys(groups).forEach(function(k) {
		var sorted = groups[k].sort(function(a, b) {
			return a.timestamp - b.timestamp || Number(a.message.id) - Number(b.message.id);
		});
		var parts = [];
		sorted.forEach(function(p) {
			if (parts.length && p.timestamp - parts[parts.length - 1].timestamp > windowMs) {
				finish(parts);
				parts = [];
			}
			parts.push(p);
		});
		finish(parts);
	});

	out.sort(function(a, b) {
		var ta = Date.parse(a.time || '') || 0;
		var tb = Date.parse(b.time || '') || 0;
		if (ta !== tb)
			return tb - ta;
		return Math.max.apply(null, b.ids) - Math.max.apply(null, a.ids);
	});

	return out;
}

var gsmBasic = "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà";
var gsmExt = "\f^{}\\[~]|€";

function smsEstimate(value) {
	if (!value.length) return { encoding: 'GSM-7', segments: 0, units: 0 };
	var gsm = true, septets = 0, widths = [];
	for (var ch of value) {
		if (gsmBasic.indexOf(ch) >= 0) {
			septets += 1;
			widths.push(1);
		}
		else if (gsmExt.indexOf(ch) >= 0) {
			septets += 2;
			widths.push(2);
		}
		else {
			gsm = false;
			break;
		}
	}

	if (gsm) {
		var gs = septets <= 160 ? 1 : countSegments(widths, 153);
		return { encoding: 'GSM-7', segments: gs, units: septets };
	}

	var units = value.length;
	// The encoder keeps both an escape pair and a UTF-16 surrogate pair in
	// one segment. Dividing only the total units can undercount segments.
	widths = Array.from(value, function(ch) { return ch.length; });
	var us = units <= 70 ? 1 : countSegments(widths, 67);
	return { encoding: 'UCS-2', segments: us, units: units };
}

function countSegments(widths, limit) {
	var segments = 1, used = 0;
	widths.forEach(function(width) {
		if (used + width > limit) {
			segments++;
			used = 0;
		}
		used += width;
	});
	return segments;
}

function notice(kind, message) {
	return E('div', {
		'class': kind === 'error' ? 'alert-message error' : 'alert-message success',
		'style': 'margin:10px 0'
	}, [ message ]);
}

function requestId() {
	var bytes = new Uint8Array(16);
	if (window.crypto && window.crypto.getRandomValues)
		window.crypto.getRandomValues(bytes);
	else {
		// This ID only provides retry identity; it is not an access token.
		for (var i = 0; i < bytes.length; i++)
			bytes[i] = Math.floor(Math.random() * 256);
	}
	return Array.from(bytes, function(b) { return b.toString(16).padStart(2, '0'); }).join('');
}

function storedJob() {
	try {
		var j = JSON.parse(window.sessionStorage.getItem(pendingJobKey));
		return j && /^(send|delete)$/.test(j.kind) && /^[0-9a-f]{32}$/.test(j.id) ? j : null;
	}
	catch (e) { return null; }
}

function saveJob(j, expectedId) {
	try {
		if (j)
			window.sessionStorage.setItem(pendingJobKey, JSON.stringify({ id: j.id, kind: j.kind }));
		else {
			// A view left open during navigation may finish after a newer view
			// has started another job. Never erase that newer resume record.
			var current = storedJob();
			if (!expectedId || current && current.id === expectedId)
				window.sessionStorage.removeItem(pendingJobKey);
		}
	}
	catch (e) { /* Storage may be disabled; the current view still tracks the job. */ }
}

function validParts(parts) {
	var seen = new Set();
	return Array.isArray(parts) && parts.length > 0 && parts.length <= 64 && parts.every(function(p) {
		return p && Number.isInteger(p.id) && p.id >= 0 && p.id <= 65535 &&
			!seen.has(p.id) && seen.add(p.id) &&
			typeof p.fingerprint === 'string' && p.fingerprint.length >= 4 &&
			p.fingerprint.length <= 1024 && p.fingerprint.length % 2 === 0 &&
			/^[0-9A-F]+$/.test(p.fingerprint);
	});
}

function readableTime(value) {
	if (!value) return _('Время неизвестно');
	var date = new Date(value);
	if (!Number.isFinite(date.getTime())) return text(value);
	function pad(n) { return String(n).padStart(2, '0'); }
	return pad(date.getDate()) + '.' + pad(date.getMonth() + 1) + '.' + date.getFullYear() +
		' · ' + pad(date.getHours()) + ':' + pad(date.getMinutes());
}

function messageCard(address, timestamp, message, detail, actions, checkbox) {
	var header = [ E('strong', { 'dir': 'auto' }, [ text(address) ]),
		E('span', { 'class': 'vt-sms-time' }, [ readableTime(timestamp) ]) ];
	if (checkbox) header.unshift(checkbox);
	var children = [
		E('div', { 'class': 'vt-sms-row' }, header),
		E('div', { 'class': 'vt-sms-text', 'dir': 'auto' }, [ message ])
	];
	if (detail) children.push(E('div', { 'class': 'vt-sms-detail' }, [ detail ]));
	if (message) {
		var copy = E('button', { 'type': 'button', 'class': 'btn', 'click': function() {
			// A router accessed over HTTP may have no Clipboard API.
			function manual() {
				var field = E('textarea', { 'readonly': 'readonly', 'rows': 5, 'style': 'width:100%' });
				field.value = message;
				ui.showModal(_('Скопируйте текст SMS'), [ field,
					E('button', { 'class': 'btn', 'type': 'button', 'click': ui.hideModal }, [ _('Закрыть') ]) ]);
				field.focus();
				field.select();
			}
			var clipboard = window.navigator && window.navigator.clipboard;
			if (!clipboard || !clipboard.writeText) return manual();
			return clipboard.writeText(message).then(function() {
				copy.textContent = _('Скопировано');
			}, manual);
		} }, [ _('Копировать') ]);
		actions.unshift(copy);
	}
	children.push(E('div', { 'class': 'vt-sms-row' }, actions));
	return E('article', { 'class': 'vt-sms-card' }, children);
}

function sendOutcome(r) {
	var total = Number(r.parts_total || r.segments || r.parts || 0);
	var confirmed = Number(r.parts_confirmed || (r.ok ? total : 0));
	if (r.ok)
		return String.format(_('Принято модемом: %d из %d частей, %s. Это не отчёт о доставке получателю.'),
			confirmed, total, text(r.encoding));
	var details = total ? String.format(_('Подтверждено частей: %d из %d. '), confirmed, total) : '';
	if (r.outcome_unknown)
		details += _('Результат последней части неизвестен. ');
	if (confirmed > 0 || r.outcome_unknown)
		details += _('Повторная отправка всего сообщения может создать дубликаты. ');
	return details + text(r.error || _('Не удалось отправить SMS.'));
}

return view.extend({
	// Rendering must not wait on a modem operation or the AT lock.
	load: function() { return {}; },

	render: function(data) {
		var self = this;
		var writable = L.hasViewPermission() === true;
		data = data || {};
		var root = E('div', { 'class': 'vt-sms' });
		root.appendChild(E('style', {}, [
			'.vt-sms [hidden]{display:none!important}' +
			'.vt-sms-row{display:flex;align-items:center;gap:.55rem;flex-wrap:wrap}' +
			'.vt-sms .vt-sms-row .btn{margin:0;white-space:normal}' +
			'.vt-sms-row input[type=search]{flex:1 1 13rem;min-width:0;width:100%}' +
			'.vt-sms-card{border:1px solid rgba(128,144,160,.38);border-radius:.65rem;' +
				'margin:.7rem 0;padding:.85rem 1rem;overflow-wrap:anywhere}' +
			'.vt-sms-card:has(input:checked){background:rgba(60,144,219,.1)}' +
			'.vt-sms-card .cbi-button-negative,.vt-sms-time{margin-left:auto!important}' +
			'.vt-sms-time,.vt-sms-detail,.vt-sms-count{font-size:.9em;opacity:.82}' +
			'.vt-sms-detail,.vt-sms-text{margin:.65rem 0;white-space:pre-wrap}' +
			'.vt-sms .vt-sms-nav{margin-bottom:1rem}' +
			'@media(max-width:540px){.vt-sms .vt-sms-row .btn{flex:1 1 auto;padding:.6rem}' +
				'.vt-sms-card{padding:.75rem}.vt-sms-row input[type=search]{flex-basis:100%}}'
		]));
		if (data.supported === false) {
			root.appendChild(notice('error', text(data.error || _('SMS недоступны для этого модема.'))));
			return root;
		}

		var active = null, reading = false, listInvalid = false, deleteButtons = [], inboxGeneration = 0;
		var draftVersion = 0, lastSend = null, section = 'inbox';
		var inbox = null, shownCount = 0, inboxTruncated = false;
		var phone = E('input', {
			'class': 'cbi-input-text', 'id': 'vt-sms-phone', 'type': 'tel', 'placeholder': _('+7… или короткий номер'),
			'style': 'width:100%; max-width:420px'
		});
		var body = E('textarea', {
			'class': 'cbi-input-textarea', 'id': 'vt-sms-body', 'placeholder': _('Текст SMS'), 'rows': 7,
			'style': 'width:100%; min-height:140px; resize:vertical'
		});
		var estimate = E('div', { 'style': 'font-size:.85rem; opacity:.7; margin-top:6px' });
		var resultBox = E('div', { 'role': 'status' }), jobBox = E('div', { 'role': 'status' });
		var inboxContent = E('div');

		function updateEstimate() {
			var e = smsEstimate(body.value || '');
			estimate.textContent = String.format(_('Кодировка: %s · частей: %d · символов: %d'),
				e.encoding, e.segments, Array.from(body.value || '').length);
		}
		body.addEventListener('input', function() { draftVersion++; updateEstimate(); });
		phone.addEventListener('input', function() { draftVersion++; });

		function controls() {
			sendButton.disabled = !writable || !!active || reading;
			refreshButton.disabled = !!active || reading;
			deleteButtons.forEach(function(entry) {
				entry.button.disabled = !!active || reading || listInvalid || !entry.valid;
				entry.checkbox.disabled = entry.button.disabled;
			});
			updateSelection();
		}

		function invalidateInbox() {
			listInvalid = true;
			inboxGeneration++;
			controls();
		}

		function pauseJob(j, reason) {
			if (active !== j)
				return;
			jobBox.replaceChildren(notice('error', reason));
			jobBox.appendChild(E('button', {
				'class': 'btn cbi-button-action',
				'click': ui.createHandlerFn(self, function() { return watchJob(j); })
			}, [ _('Проверить результат') ]));
			jobBox.appendChild(E('button', {
				'class': 'btn', 'style': 'margin-left:10px',
				'click': ui.createHandlerFn(self, function() {
					if (!confirm(_('Результат операции неизвестен. Завершить наблюдение? Это не отменит операцию на модеме. Повторная отправка может создать дубликаты.')))
						return;
					active = null;
					saveJob(null, j.id);
					jobBox.replaceChildren(notice('error', _('Наблюдение завершено. Результат операции остался неизвестен.')));
					if (j.kind === 'send')
						lastSend = { phone: j.phone, text: j.text, uncertain: true };
					controls();
				})
			}, [ _('Завершить наблюдение') ]));
		}

		function finishJob(j, r) {
			if (active !== j)
				return;
			r = r || {};
			active = null;
			saveJob(null, j.id);
			jobBox.replaceChildren();
			if (j.kind === 'send') {
				resultBox.replaceChildren(notice(r.ok ? 'success' : 'error', sendOutcome(r)));
				if (r.history_error)
					resultBox.appendChild(notice('error', _('Не удалось сохранить копию в исходящих.')));
				if (section === 'outbox') outbox.refresh();
				lastSend = { phone: j.phone, text: j.text,
					uncertain: !r.ok && (Number(r.parts_confirmed) > 0 || r.outcome_unknown === true) };
				// The user may compose another message while the first job runs.
				// A resumed job has no draft snapshot and never clears this form.
				if (r.ok && j.draftVersion === draftVersion && j.phone === phone.value.trim() && j.text === body.value) {
					body.value = '';
					updateEstimate();
				}
			}
			else {
				var message = r.ok ? _('Удаление завершено. Обновите список сообщений.') :
					String.format(_('Удаление остановлено. Подтверждено удалений: %d из %d. %s Обновите список перед следующей попыткой.'),
						Number(r.deleted || 0), Number(r.total || j.total || 0), text(r.error || ''));
				if (r.outcome_unknown)
					message += ' ' + _('Результат последнего удаления неизвестен.');
				resultBox.replaceChildren(notice(r.ok ? 'success' : 'error', message));
				if (r.ok) {
					inbox = null;
					inboxContent.replaceChildren();
					deleteButtons = [];
					inboxCount.textContent = '';
				}
			}
			controls();
		}

		function timedRpc(request) {
			// A transport deadline does not cancel the modem job. A timed-out
			// mutation is recovered by its ID, never by repeating the start.
			return new Promise(function(resolve, reject) {
				var timer = setTimeout(function() { reject(new Error(_('Истекло время ожидания ответа роутера.'))); }, 10000);
				Promise.resolve().then(request).then(function(r) { clearTimeout(timer); resolve(r); },
					function(e) { clearTimeout(timer); reject(e); });
			});
		}

		function timedStatus(id) {
			return timedRpc(function() { return callSmsJobStatus(id); });
		}

		function watchJob(j, initial) {
			if (active !== j || j.watching)
				return Promise.resolve();
			j.watching = true;
			var polls = 0, deadline = Date.now() + 180000;
			jobBox.replaceChildren(notice('success', _('Операция выполняется на модеме. Можно продолжать редактировать черновик.')));
			function step(r) {
				if (active !== j)
					return;
				if (r && r.ok === true && r.state === 'done' && r.result && typeof r.result === 'object') {
					finishJob(j, r.result);
					return;
				}
				if (r && r.ok === true && (r.state === 'running' || r.state === 'queued')) {
					if (++polls >= 90 || Date.now() >= deadline) {
						pauseJob(j, _('Операция ещё выполняется. Автоматическая проверка приостановлена; проверьте результат позже. Повторная отправка не запускалась.'));
						return;
					}
					return new Promise(function(resolve) { setTimeout(resolve, 2000); })
						.then(function() { return active === j ? timedStatus(j.id).then(step) : null; });
				}
				if (j.resumed === true && r && r.ok === false && r.error_code === 'not_found') {
					active = null;
					saveJob(null, j.id);
					if (j.kind === 'send')
						lastSend = { phone: null, text: null, uncertain: true };
					jobBox.replaceChildren(notice('error', _('Результат предыдущей операции больше не хранится после перезапуска или очистки роутера. Операция не повторялась автоматически.')));
					controls();
					if (j.kind === 'delete')
						return refreshInbox();
					return;
				}
				pauseJob(j, _('Результат операции пока неизвестен. ') + text(r && r.error || _('Задание не найдено. Повторная отправка не запускалась.')));
			}
			return (initial ? Promise.resolve(initial).then(step) : timedStatus(j.id).then(step))
				.catch(function(e) { pauseJob(j, _('Результат операции пока неизвестен. ') + text(e && e.message || e)); })
				.finally(function() { j.watching = false; });
		}

		function startWrite(j, start) {
			if (!writable || active || reading)
				return Promise.resolve();
			active = j;
			saveJob(j);
			controls();
			return timedRpc(start).then(function(r) {
				if (r && r.ok === false && r.retry_safe === true) {
					active = null;
					saveJob(null, j.id);
					jobBox.replaceChildren(notice('error', text(r.error || _('Операция не запущена.'))));
					controls();
					return;
				}
				// A concurrent publication cannot prove this ID was rejected.
				// Resolve any ambiguous start reply with a read of that same ID.
				return watchJob(j, r && r.ok === true ? r : null);
			}).catch(function() {
				// The request might have reached the router before the transport
				// failed. The known request ID allows a read-only outcome check.
				return watchJob(j);
			});
		}

		var sendButton = action(_('Отправить SMS'), function() {
			if (active || reading)
				return;
			var p = (phone.value || '').trim(), t = body.value || '';
			resultBox.replaceChildren();
			if (!p || !t) {
				resultBox.appendChild(notice('error', _('Укажите номер получателя и текст SMS.')));
				return;
			}
			if (!/^\+?[0-9]{1,20}$/.test(p)) {
				resultBox.appendChild(notice('error', _('Укажите номер из цифр. В начале допустим знак «+».')));
				return;
			}
			if (lastSend && lastSend.uncertain &&
				(lastSend.text == null || lastSend.text === t && lastSend.phone === p) &&
				!confirm(_('Часть предыдущей SMS могла быть отправлена. Отправить этот текст снова? Получатель может получить дубликаты.')))
				return;
			var j = { kind: 'send', id: requestId(), phone: p, text: t, draftVersion: draftVersion };
			return startWrite(j, function() { return callSmsSendStart(p, t, j.id); });
		}, 'cbi-button-action');

		// LuCI's generic click wrapper re-enables buttons when the promise
		// settles, even while a write is uncertain. Only controls() may do so.
		function action(label, fn, style) {
			return E('button', { 'type': 'button', 'class': 'btn ' + (style || ''),
				'click': fn }, [ label ]);
		}

		function showSection(key) {
			if (!writable && key !== 'inbox') return;
			section = key;
			Object.keys(panels).forEach(function(k) {
				panels[k].hidden = k !== key;
				tabs[k].className = k === key ? 'btn cbi-button-action' : 'btn';
				if (tabs[k].setAttribute) tabs[k].setAttribute('aria-pressed', String(k === key));
			});
			if (key === 'outbox') return outbox.refresh();
			if (key === 'archive') return archive.refresh();
		}

		function editDraft(to, value, caution) {
			if (body.value && (value !== body.value || to !== phone.value) &&
				!confirm(_('Заменить текущий черновик?'))) return;
			phone.value = to;
			body.value = value;
			draftVersion++;
			updateEstimate();
			if (caution)
				lastSend = { phone: to, text: value, uncertain: true };
			showSection('compose');
			var target = to ? body : phone;
			if (target.focus) target.focus();
		}

		var composePanel = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Новое сообщение') ]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title', 'for': 'vt-sms-phone' }, [ _('Номер получателя') ]),
				E('div', { 'class': 'cbi-value-field' }, [ phone ])
			]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title', 'for': 'vt-sms-body' }, [ _('Сообщение') ]),
				E('div', { 'class': 'cbi-value-field' }, [ body, estimate ])
			]),
			E('p', { 'class': 'cbi-map-descr' }, [
				_('Длинный текст делится на несколько SMS. Оператор может брать плату за каждую часть.')
			]),
			E('div', { 'class': 'vt-sms-row', 'style': 'justify-content:flex-end' }, [
				action(_('Очистить'), function() { editDraft('', ''); }), sendButton
			])
		]);

		function searchBox(label, change) {
			var field = E('input', { 'class': 'cbi-input-text', 'type': 'search',
				'placeholder': label, 'aria-label': label, 'autocomplete': 'off' });
			field.addEventListener('input', change);
			return field;
		}

		function matching(messages, search) {
			var query = search.value.trim().toLowerCase();
			return messages.filter(function(m) {
				return !query || [m.sender || m.phone, m.text].join(' ').toLowerCase().includes(query);
			});
		}

		function selection() {
			return deleteButtons.filter(function(item) { return item.valid && item.checkbox.checked; });
		}

		function updateSelection() {
			var selected = selection();
			var available = deleteButtons.filter(function(item) { return item.valid; }).length;
			var parts = selected.reduce(function(n, item) { return n + item.parts.length; }, 0);
			var blocked = !writable || !!active || reading || listInvalid;
			selectAll.disabled = blocked || !available;
			selectAll.checked = !!available && selected.length === available;
			selectAll.indeterminate = !!selected.length && !selectAll.checked;
			deleteSelected.disabled = blocked || !selected.length || parts > 64;
			inboxCount.textContent = parts > 64 ? _('Можно удалить до 64 частей за один раз.') :
				selected.length ? String.format(_('Выбрано SMS: %d · частей: %d'), selected.length, parts) :
				inbox ? String.format(_('Показано %d из %d'), shownCount, inbox.length) : '';
		}

		function removeParts(parts, generation, count) {
			if (!writable || active || reading || listInvalid || generation !== inboxGeneration || !validParts(parts)) return;
			if (!confirm(String.format(_('Удалить SMS с модема? Сообщений: %d, частей: %d.'), count, parts.length))) return;
			invalidateInbox();
			var j = { kind: 'delete', id: requestId(), total: parts.length };
			return startWrite(j, function() { return callSmsDeleteStart(parts, j.id); });
		}

		var selectAll = E('input', { 'type': 'checkbox' });
		selectAll.addEventListener('change', function() {
			deleteButtons.forEach(function(item) {
				item.checkbox.checked = item.valid && selectAll.checked;
			});
			updateSelection();
		});
		var deleteSelected = action(_('Удалить выбранные'), function() {
			var selected = selection(), parts = [];
			selected.forEach(function(item) { parts = parts.concat(item.parts); });
			return removeParts(parts, inboxGeneration, selected.length);
		}, 'cbi-button-negative');
		var inboxCount = E('span', { 'class': 'vt-sms-count', 'role': 'status' });
		var inboxSearch = searchBox(_('Поиск по отправителю и тексту'), filterInbox);

		function drawInbox(r) {
			inbox = null;
			deleteButtons = [];
			if (!r || r.ok !== true || !Array.isArray(r.messages)) {
				listInvalid = true;
				inboxContent.replaceChildren(notice('error', text(r && r.error || _('Не удалось прочитать SMS.'))));
				return;
			}
			listInvalid = false;
			inboxTruncated = r.truncated === true;
			inbox = mergeMessages(r.messages);
			filterInbox();
		}

		function filterInbox() {
			if (!inbox) return;
			var generation = ++inboxGeneration;
			deleteButtons = [];
			inboxContent.replaceChildren();
			if (inboxTruncated)
				inboxContent.appendChild(E('p', { 'class': 'alert-message warning' }, [
					_('Показана только часть SMS. Поиск и выбор действуют в пределах загруженного списка. Пересылка в Telegram приостановлена до полного чтения.')
				]));
			var matches = matching(inbox, inboxSearch);
			shownCount = matches.length;
			matches.forEach(function(m) {
				if (!writable) {
					inboxContent.appendChild(receivedCard(m));
					return;
				}
				var valid = validParts(m.parts);
				var checkbox = E('input', { 'type': 'checkbox',
					'aria-label': String.format(_('Выбрать SMS от %s'), text(m.sender)) });
				checkbox.addEventListener('change', updateSelection);
				var del = action(_('Удалить'), function() {
					return removeParts(m.parts, generation, 1);
				}, 'cbi-button-negative');
				if (!valid) del.title = _('Для безопасного удаления обновите список после обновления SMS-службы.');
				deleteButtons.push({ button: del, checkbox: checkbox, parts: m.parts, valid: valid });
				inboxContent.appendChild(receivedCard(m, checkbox, del));
			});
			if (!matches.length)
				inboxContent.appendChild(E('p', {}, [ inbox.length ? _('Совпадений нет.') : _('Сообщений нет.') ]));
			controls();
		}

		function receivedCard(m, checkbox, del) {
			var actions = [];
			if (writable && /^\+?[0-9]{1,20}$/.test(m.sender))
				actions.push(action(_('Ответить'), function() { editDraft(m.sender, ''); }));
			if (writable && m.text && m.complete)
				actions.push(action(_('Переслать'), function() { editDraft('', m.text); }));
			if (del) actions.push(del);
			var detail = m.merge_warning || (m.total > 1 ?
				String.format(_('Получено частей: %d/%d'), m.parts_count, m.total) : '');
			return messageCard(m.sender, m.time, m.text, detail, actions, checkbox);
		}

		function sentCard(m) {
			var result = m.result || {};
			var uncertain = !result.ok && (result.outcome_unknown || Number(result.parts_confirmed) > 0);
			var actions = [
				action(_('В черновик'), function() { editDraft(m.phone, m.text, uncertain); }),
				action(_('Переслать'), function() { editDraft('', m.text); }),
				action(_('Убрать из истории'), ui.createHandlerFn(self, function() {
					if (!confirm(_('Удалить только эту запись из истории исходящих SMS?'))) return;
					return timedRpc(function() { return callForget(m.id); }).then(function(r) {
						if (!r || !r.ok) throw new Error(r && r.error || _('Не удалось удалить запись.'));
						return outbox.refresh();
					}).catch(function(e) { resultBox.replaceChildren(notice('error', text(e.message))); });
				}), 'cbi-button-negative')
			];
			return messageCard(m.phone, Number(m.created_at) * 1000, m.text, sendOutcome(result), actions);
		}

		// Read-only views never open the modem. Archive IDs cannot reach the
		// delete endpoint, even if an old SIM reused a current storage index.
		function historyPanel(legacy) {
			var generation = 0, messages = null, truncated = false, content = E('div');
			var search = searchBox(legacy ? _('Поиск по архиву') : _('Поиск по получателю и тексту'), filter);
			function filter() {
				if (!messages) return;
				content.replaceChildren();
				if (truncated)
					content.appendChild(E('p', {}, [ _('Из-за размера истории показана только часть сообщений.') ]));
				var matches = matching(messages, search);
				matches.forEach(function(m) {
					content.appendChild(legacy ? receivedCard(m) : sentCard(m));
				});
				if (!matches.length)
					content.appendChild(E('p', {}, [ messages.length ? _('Совпадений нет.') : legacy ?
						_('В резервной копии нет архива SMS 5G Modem') : _('В истории пока нет исходящих SMS.') ]));
			}
			function refresh() {
				var token = ++generation;
				messages = null;
				content.replaceChildren(E('p', {}, [ _('Чтение истории…') ]));
				return timedRpc(function() { return legacy ? callArchive() : callOutbox(); }).then(function(r) {
					if (token !== generation) return;
					if (!r || !r.ok || !Array.isArray(r.messages))
						throw new Error(r && r.error || _('История SMS недоступна.'));
					messages = legacy ? mergeMessages(r.messages) : r.messages;
					truncated = r.truncated;
					filter();
				}).catch(function(e) {
					if (token === generation) content.replaceChildren(notice('error', text(e.message)));
				});
			}
			var panel = E('div', { 'class': 'cbi-section' }, [
				E('div', { 'class': 'vt-sms-row' }, [
					search, action(legacy ? _('Обновить архив') : _('Обновить историю'), refresh)
				]),
				E('p', { 'class': 'cbi-map-descr' }, [ legacy ?
					_('Архив SMS 5G Modem из резервной копии доступен только для чтения.') :
					_('Здесь показаны попытки отправки через VT Modem. Копии хранятся в оперативной памяти роутера до 24 часов и удаляются при перезагрузке.')
				]), content
			]);
			return { panel: panel, refresh: refresh };
		}

		function refreshInbox() {
			if (active || reading)
				return Promise.resolve();
			reading = true;
			inbox = null;
			invalidateInbox();
			inboxContent.replaceChildren(E('p', {}, [ _('Чтение сообщений…') ]));
			var id = requestId(), polls = 0, deadline = Date.now() + 60000;
			function step(r) {
				if (r && r.ok === true && r.state === 'done') {
					drawInbox(r.result);
					return;
				}
				if (r && r.ok === true && (r.state === 'queued' || r.state === 'running') && ++polls < 30 && Date.now() < deadline)
					return new Promise(function(resolve) { setTimeout(resolve, 2000); })
						.then(function() { return timedStatus(id).then(step); });
				throw new Error(text(r && r.error || _('Чтение ещё не завершилось. Обновите список позже.')));
			}
			return timedRpc(function() { return callSmsListStart(id); }).then(step).catch(function(e) {
				drawInbox({ ok: false, error: text(e && e.message || e) });
			}).finally(function() { reading = false; controls(); });
		}

		var refreshButton = action(_('Обновить список'), refreshInbox, 'cbi-button-action');
		var outbox = historyPanel(false), archive = historyPanel(true);
		var panels = {
			compose: composePanel,
			inbox: E('div', { 'class': 'cbi-section' }, [
				E('div', { 'class': 'vt-sms-row' }, [
					inboxSearch, refreshButton, writable ? deleteSelected : ''
				]),
				E('div', { 'class': 'vt-sms-row', 'style': 'margin:.8rem 0' }, [
					writable ? E('label', {}, [ selectAll, ' ', _('Выбрать все показанные') ]) : '', inboxCount
				]),
				inboxContent
			]),
			outbox: outbox.panel,
			archive: archive.panel
		};
		var tabs = {
			inbox: action(_('Входящие'), function() { return showSection('inbox'); }),
			outbox: action(_('Исходящие'), function() { return showSection('outbox'); }),
			archive: action(_('Архив'), function() { return showSection('archive'); }),
			compose: action(_('Написать SMS'), function() { return showSection('compose'); })
		};
		if (writable)
			root.appendChild(E('div', { 'class': 'vt-sms-row vt-sms-nav', 'role': 'group',
				'aria-label': _('Разделы SMS') }, [ tabs.inbox, tabs.outbox, tabs.archive, tabs.compose ]));
		else
			root.appendChild(E('h3', {}, [ _('Входящие · только чтение') ]));
		root.appendChild(resultBox);
		root.appendChild(jobBox);
		if (writable) root.appendChild(panels.compose);
		root.appendChild(panels.inbox);
		if (writable) {
			root.appendChild(panels.outbox);
			root.appendChild(panels.archive);
		}
		showSection('inbox');
		updateEstimate();
		var resumed = writable && storedJob();
		if (Array.isArray(data.messages) || data.ok === false)
			drawInbox(data);
		if (resumed) {
			resumed.resumed = true;
			active = resumed;
			invalidateInbox();
			if (!inbox) inboxContent.replaceChildren(E('p', {}, [
				_('Обновите список входящих после завершения операции.')
			]));
			watchJob(resumed);
		}
		else if (!Array.isArray(data.messages) && data.ok !== false)
			refreshInbox();
		controls();
		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
