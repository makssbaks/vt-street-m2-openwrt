'use strict';
'require view';
'require rpc';

var read = rpc.declare({ object: 'vtmodem', method: 'telegram_status', expect: {}, reject: true });
var save = rpc.declare({ object: 'vtmodem', method: 'telegram_save',
	params: ['enabled','token','chat','proxy','revision','confirm'], expect: {}, reject: true });
var test = rpc.declare({ object: 'vtmodem', method: 'telegram_test',
	params: ['revision','confirm'], expect: {}, reject: true });

function explanation(code) {
	var labels = {
		ready: _('Ожидание новых SMS'), starting: _('Служба запускается. Ожидаем первое чтение SIM.'),
		stale: _('Служба давно не обновляла данные. Проверьте её состояние.'),
		sent: _('Telegram принял сообщение.'), pending: _('В очереди'), parts: _('Ожидание частей SMS'),
		refused: _('Telegram отклонил запрос. Проверьте токен, ID чата и доступ бота.'),
		offline: _('Нет соединения с Telegram. Проверьте интернет, прокси и время на роутере.'),
		uncertain: _('Ответ не получен. Проверьте чат. Автоматического повтора не будет.'),
		limit: _('Telegram временно ограничил отправку.'), read: _('Не удалось прочитать SMS или ICCID.'),
		overflow: _('Список SMS слишком большой. Пересылка приостановлена. После освобождения места первое полное чтение пропустит старые SMS.'),
		absent: _('Ожидание T99W175'), sim: _('Проверьте выбранную SIM и дождитесь её определения на странице «Сеть».'),
		invalid: _('Проверьте токен, числовой ID чата и адрес прокси.'),
		reenter: _('Для смены SIM, чата или прокси введите токен заново.'),
		busy: _('Служба занята. Повторите позже.'), save: _('Не удалось сохранить настройки.'),
		service: _('Настройки записаны. Обновите страницу и проверьте состояние службы.')
	};
	return labels[code] || _('Обновите страницу и проверьте состояние службы.');
}

return view.extend({
	load: function() { return read().catch(function() { return null; }); },
	render: function(initial) {
		var root = E('div');
		if (!initial || !initial.ok || !L.hasViewPermission()) {
			root.appendChild(E('p', {}, [ _('Для настройки бота нужны права записи и доступ к службе VT Modem.') ]));
			return root;
		}
		var status = initial, busy = false;
		var enabled = E('input', { type: 'checkbox' });
		function field(type, hint) {
			return E('input', { type: type, 'class': 'cbi-input-text', autocomplete: type === 'password' ? 'new-password' : 'off',
				autocapitalize: 'off', spellcheck: 'false', placeholder: hint, style: 'width:100%;max-width:100%;min-width:0' });
		}
		var token = field('password', _('Токен от @BotFather'));
		var chat = field('text', _('Числовой ID, например −100…'));
		var proxy = field('text', 'socks5h://192.168.11.1:1080');
		var report = E('div', { role: 'status', 'aria-live': 'polite' }), note = E('p', { role: 'alert' });
		function label(title, input) {
			return E('label', { style: 'display:grid;min-width:0;gap:.35rem;margin:1rem 0;font-weight:600' }, [title, input]);
		}
		function button(title, fn, primary) {
			return E('button', { type: 'button', 'class': primary ? 'btn cbi-button-action' : 'btn', click: fn }, [title]);
		}
		function sync() {
			[enabled, update, reload].forEach(function(n) { n.disabled = busy; });
			[chat, token, proxy].forEach(function(n) { n.disabled = busy || !enabled.checked; });
			check.disabled = busy || !status.enabled || !enabled.checked || !!token.value ||
				chat.value !== status.chat || proxy.value !== status.proxy || status.test === 'pending';
		}
		function show(s, reset) {
			if (!s || !s.ok) throw new Error(explanation(s && s.error));
			if (!reset && s.revision !== status.revision) throw new Error(_('Настройки изменились. Откройте страницу заново.'));
			status = s;
			if (reset) {
				token.value = '';
				token.placeholder = s.enabled ? _('Токен сохранён') : _('Токен от @BotFather');
				enabled.checked = s.enabled;
				chat.value = s.chat || ''; proxy.value = s.proxy || '';
			}
			var rows = [E('strong', {}, [s.enabled ? explanation(s.state) : _('Пересылка выключена')])];
			if (s.enabled) {
				rows.push(E('p', {}, ['SIM •••• ' + s.sim_suffix + '  ·  ' + _('Отправлено за сеанс') + ' ' + s.sent]));
				if (s.last_sent) rows.push(E('p', {}, [_('Последняя отправка') + ' · ' + new Date(s.last_sent * 1000).toLocaleString()]));
				if (s.test) rows.push(E('p', {}, [_('Проверка') + ' · ' + explanation(s.test)]));
				if (s.uncertain) rows.push(E('p', {}, [new Date(s.uncertain * 1000).toLocaleString() + ' · ' + explanation('uncertain')]));
			}
			report.replaceChildren.apply(report, rows);
			sync();
		}
		function action(fn) {
			if (busy) return;
			busy = true; note.textContent = ''; sync();
			return Promise.resolve().then(fn).catch(function(e) {
				note.textContent = e.message || _('Связь с роутером потеряна. Проверьте состояние.');
			}).finally(function() { busy = false; sync(); });
		}
		var reload = button(_('Обновить статус'), function() { return action(function() {
			return read().then(function(s) { show(s, false); });
		}); });
		var update = button(_('Сохранить'), function() {
			if (busy) return;
			var on = enabled.checked;
			if (on && (!/^-?[1-9][0-9]{0,18}$/.test(chat.value.trim()) || (!status.enabled && !token.value.trim()))) {
				note.textContent = explanation('invalid'); return;
			}
			if (!window.confirm(on ? _('Пересылать все новые входящие SMS, включая коды подтверждения, в чат ') +
				chat.value.trim() + '?' : _('Выключить пересылку и удалить токен из настроек VT Modem?'))) return;
			return action(function() {
				var secret = token.value.trim();
				token.value = '';
				return save(on, on ? secret : '', on ? chat.value.trim() : '', on ? proxy.value.trim() : '',
					status.revision, true).then(function(s) { show(s, true); note.textContent = _('Настройки сохранены.'); });
			});
		}, true);
		var check = button(_('Отправить тест'), function() {
			if (check.disabled || !window.confirm(_('Отправить тестовое сообщение без содержимого SMS в сохранённый чат?'))) return;
			return action(function() {
				return test(status.revision, true).then(function(r) {
					if (!r.ok) throw new Error(explanation(r.error));
					note.textContent = _('Тест поставлен в очередь. Через несколько секунд обновите статус.');
					return read().then(function(s) { show(s, false); });
				});
			});
		});
		enabled.addEventListener('change', sync);
		[chat, proxy, token].forEach(function(n) { n.addEventListener('input', sync); });
		root.appendChild(E('div', { 'class':'cbi-section', style:'max-width:48rem;overflow-wrap:anywhere' }, [
			E('h3', {}, [_('Пересылка SMS в Telegram')]),
			E('p', {}, [_('Создайте бота через @BotFather и напишите ему /start в нужном чате. Используйте защищённое подключение HTTPS к роутеру. Токен хранится на роутере и попадает в резервную копию настроек.')]),
			E('label', { style:'display:flex;align-items:center;gap:.6rem;font-weight:600' }, [enabled, _('Пересылать новые SMS с текущей SIM')]),
			label(_('Токен бота'), token), label(_('ID чата'), chat), label(_('Прокси для Telegram · необязательно'), proxy),
			E('p', { 'class':'cbi-map-descr' }, [_('Допустимы socks5h:// или http://, адрес IPv4 и порт без логина и пароля. Пустое поле оставляет прямое подключение.')]),
			E('p', {}, [_('После включения и перезапуска первое чтение служит точкой отсчёта. Старые SMS пропускаются. Новые проверяются каждые 30 секунд и остаются на SIM или в модеме. При смене SIM настройте пересылку заново.')]),
			E('div', { style:'display:flex;flex-wrap:wrap;gap:.6rem' }, [update, check, reload]), note, report
		]));
		show(initial, true);
		return root;
	},
	handleSave: null, handleSaveApply: null, handleReset: null
});
