'use strict';
'require view';
'require rpc';
'require ui';
'require vtmodem.connection as connection';

var callStatus = rpc.declare({
	object: 'vtmodem',
	method: 'status',
	expect: {},
	reject: true
});

var callTraffic = rpc.declare({
	object: 'vtmodem', method: 'traffic_status', expect: {}, reject: true
});

var callConfirmTime = rpc.declare({
	object: 'vtmodem', method: 'traffic_confirm_time', params: [ 'timestamp' ], expect: {}, reject: true
});

function text(v) {
	if (v === null || v === undefined || v === '')
		return '-';
	if (Array.isArray(v))
		return v.length ? v.join('\n') : '-';
	return String(v);
}

function csv(v) {
	if (v === null || v === undefined || v === '')
		return [];
	return String(v).split(',').map(function(x) { return x.trim(); });
}

function unquote(v) {
	v = text(v);
	if (v.length >= 2 && v.charAt(0) === '"' && v.charAt(v.length - 1) === '"')
		return v.substring(1, v.length - 1);
	return v;
}

function operatorName(v) {
	var p = csv(v);
	if (!p.length)
		return '-';
	if (p[0] === '2')
		return _('Регистрация отключена');
	if (p.length >= 3 && p[2])
		return collapseOperator(unquote(p[2]));
	return p[0] === '0' ? _('Автоматически') : text(v);
}

function collapseOperator(value) {
	// T99W175 can concatenate the T2 network and SIM service names.
	if (/^t2 t2 Black$/i.test(value)) return value.substring(3);
	// Collapse only two exactly equal whole phrases separated by one space.
	var middle = (value.length - 1) / 2;
	return middle > 0 && middle % 1 === 0 && value.charAt(middle) === ' '
		&& value.substring(0, middle) === value.substring(middle + 1)
		? value.substring(0, middle) : value;
}

function simState(value) {
	var states = { 'READY': _('Готова'), 'SIM PIN': _('Требуется PIN'),
		'SIM PUK': _('Требуется PUK'), 'NOT INSERTED': _('Не установлена') };
	return states[value] || text(value);
}

function attachedState(value) {
	return value === 1 || value === '1' ? _('Зарегистрирован')
		: value === 0 || value === '0' ? _('Не зарегистрирован') : text(value);
}

function registrationName(v) {
	var p = csv(v), stat = p.length > 1 ? p[1] : '';
	var map = {
		'0': _('Не зарегистрирован'),
		'1': _('В домашней сети'),
		'2': _('Поиск сети'),
		'3': _('Регистрация отклонена'),
		'4': _('Неизвестно'),
		'5': _('В роуминге'),
		'6': _('Только SMS, домашняя сеть'),
		'7': _('Только SMS, роуминг'),
		'8': _('Только экстренные вызовы'),
		'9': _('CSFB не предпочтителен, домашняя сеть'),
		'10': _('CSFB не предпочтителен, роуминг')
	};
	return map[stat] || '-';
}

function rssi(v) {
	var p = csv(v), n = p.length ? parseInt(p[0], 10) : NaN;
	if (isNaN(n) || n === 99 || n < 0 || n > 31)
		return '-';
	return String(-113 + (2 * n)) + ' dBm';
}

function rsrq(v) {
	var p = csv(v), n = p.length > 4 ? parseInt(p[4], 10) : NaN;
	if (isNaN(n) || n === 255 || n < 0 || n > 34)
		return '-';
	return String(-19.5 + (0.5 * n)) + ' dB';
}

function rsrp(v) {
	var p = csv(v), n = p.length > 5 ? parseInt(p[5], 10) : NaN;
	if (isNaN(n) || n === 255 || n < 0 || n > 97)
		return '-';
	return String(-140 + n) + ' dBm';
}

function measurement(v, unit, fallback) {
	if (typeof v === 'number' && isFinite(v))
		return String(Number(v.toFixed(1))) + (unit ? ' ' + unit : '');
	return fallback === undefined ? '-' : fallback;
}

function bandName(v) {
	var band = measurement(v);
	return band === '-' ? '-' : 'B' + band;
}

function primaryCell(at) {
	return (Array.isArray(at.cells) && at.cells.find(function(c) { return c && c.role === 'primary'; })) || null;
}

// AT, serving system and location come from independent requests. A valid
// age alone does not establish that they describe the same serving cell.
function disagree(net, loc, at) {
	function different(a, b) { return a != null && b != null && a !== b; }
	function otherNetwork(a, b) {
		return different(a.MCC, b.MCC) || (a.MNC != null && b.MNC != null && Number(a.MNC) !== Number(b.MNC));
	}
	var main = primaryCell(at) || {};
	return different(net.rat, loc.rat) || otherNetwork(net, loc) || otherNetwork(net, at) || otherNetwork(loc, at) ||
		different(net.id, loc.id) || different(net.id, at.cell_id) || different(loc.id, at.cell_id) ||
		different(net.area, loc.area) || different(net.area, at.tac) || different(loc.area, at.tac) ||
		different(loc.code, main.pci) || different(loc.channel, main.earfcn);
}

// AT^DEBUG? measurements and AT^CA_INFO? carrier lists are independent of
// activation. Only one QMI CPHY sample can supply both PCC and active SCCs.
function carrierReadings(s) {
	var rf = record(s.qmi_radio), net = record(s.serving), loc = record(s.location);
	var debug = record(s.t99_radio), src = sourceInfo(s, 'qmi_radio');
	var primary = primaryCell(debug);
	var info = { radio: primary || rf, summary: _('Нет данных'), states: '-', at: '-' };
	function stamp(source) {
		return Number.isFinite(source.updated_at) ? ' · ' + new Date(source.updated_at * 1000).toLocaleTimeString() : '';
	}
	if (disagree(net, loc, debug))
		return { radio: {}, summary: _('Сота изменилась, ожидаем замер'), states: '-', at: '-', conflict: true };
	// The collector may already have discarded the old SCC list. Its
	// accompanying PCC must not supply the band of the new cell either.
	if (!primary && ((loc.channel != null && rf.earfcn != null && loc.channel !== rf.earfcn) ||
		(loc.code != null && rf.pci != null && loc.code !== rf.pci))) {
		info.radio = {};
		info.summary = _('Сота изменилась, ожидаем замер');
		return info;
	}
	if (net.rat === 'none' || net['Registration state'] && net['Registration state'] !== 'registered')
		return info;
	var at = sourceInfo(s, 't99_ca');
	if (Array.isArray(s.t99_ca) && s.t99_ca.length && !(at.age_seconds > 40) &&
		s.t99_ca.every(function(c) { return c && typeof c.role === 'string'; })) {
		info.at = s.t99_ca.map(function(c) {
			return text(c.role).toUpperCase() + ' ' + bandName(c.band) + ' / ' + measurement(c.bandwidth_mhz, 'MHz');
		}).join(' · ') + stamp(at);
		info.summary = _('Активация не подтверждена');
	}
	if (net.rat !== 'lte' || net['Registration state'] !== 'registered' ||
		!Number.isFinite(src.age_seconds) || src.age_seconds < 0 || src.age_seconds > 40 ||
		!Array.isArray(rf.secondary) || !Number.isFinite(rf.band) ||
		!rf.secondary.every(function(c) { return c && ['activated','deactivated','deconfigured'].includes(c.state) &&
			(c.state === 'deconfigured' || Number.isFinite(c.band)); })) return info;
	// A new serving cell can arrive between two 30-second CPHY samples.
	if ((primary && (primary.band !== rf.band || primary.earfcn !== rf.earfcn || primary.pci !== rf.pci)) ||
		(loc.rat && (loc.rat !== 'lte' || loc.channel !== rf.earfcn || (loc.code != null && loc.code !== rf.pci)))) {
		if (!primary) info.radio = {};
		info.summary = _('Сота изменилась, ожидаем замер');
		return info;
	}
	var states = { activated: _('активна'), deactivated: _('настроена, неактивна'),
		deconfigured: _('исключена из конфигурации') };
	var active = rf.secondary.filter(function(c) { return c.state === 'activated'; });
	info.states = rf.secondary.length ? rf.secondary.map(function(c) {
		return bandName(c.band) + ' — ' + (states[c.state] || _('состояние неизвестно'));
	}).join(' · ') : _('Нет дополнительных несущих');
	info.summary = (active.length ? _('Активна при замере') + ' · ' +
		[rf].concat(active).map(function(c) { return bandName(c.band); }).join(' + ') :
		_('Неактивна при замере')) + ' · QMI' + stamp(src);
	return info;
}

function antennaSignal(values) {
	if (!Array.isArray(values) || !values.length)
		return '-';
	return values.map(function(value, index) {
		return 'RX' + (index + 1) + ': ' + measurement(value, 'dBm');
	}).join('; ');
}

function carrierTable(cells) {
	if (!Array.isArray(cells) || !cells.length || !cells.every(function(c) { return c && typeof c.role === 'string'; }))
		return E('p', {}, [ _('Измерения несущих недоступны') ]);

	var labels = [ _('Несущая'), _('Диапазон'), _('Ширина канала'), _('EARFCN'), _('PCI'),
		_('RSRP'), _('RSRQ'), _('RSSI'), _('SNR') ];
	var secondary = 0;
	var rows = cells.map(function(cell) {
		var role = cell.role === 'primary' ? _('Основная')
			: cell.role === 'secondary' ? _('Дополнительная') + ' ' + (++secondary) : '-';
		var values = [ role, bandName(cell.band), measurement(cell.bandwidth_mhz, 'MHz'),
			measurement(cell.earfcn), measurement(cell.pci), measurement(cell.rsrp_dbm, 'dBm'),
			measurement(cell.rsrq_db, 'dB'), measurement(cell.rssi_dbm, 'dBm'),
			measurement(cell.snr_db, 'dB') ];
		return E('tr', { 'class': 'tr' }, values.map(function(value, index) {
			return E('td', { 'class': 'td', 'data-title': labels[index] }, [ value ]);
		}));
	});

	return E('div', { 'style': 'overflow-x:auto' }, [
		E('table', { 'class': 'table', 'style': 'white-space:nowrap' }, [
			E('tr', { 'class': 'tr table-titles' }, labels.map(function(label) {
				return E('th', { 'class': 'th', 'scope': 'col' }, [ label ]);
			}))
		].concat(rows))
	]);
}

function temperature(v) {
	var n = parseInt(v, 10);
	return isNaN(n) ? '-' : String(n) + ' °C';
}

function dataState(s) {
	if (String(s.attached || '') === '1') {
		if (String(s.data_channel || '').indexOf('1,') === 0)
			return _('Канал данных готов');
		return _('Регистрация в пакетной сети');
	}
	return _('Отключено');
}

function record(v) {
	return v && typeof v === 'object' && !Array.isArray(v) ? v : {};
}

function noService(net) {
	return net.rat === 'none' || ['none', 'no-service', 'power-save'].includes(net.Status);
}

// The netifd interface may remain up after the modem has lost registration.
// Use only the NAS and interface samples from this same fresh cache snapshot.
function packetConflict(s) {
	var t = record(s.telemetry), net = record(s.serving);
	function fresh(key, limit) {
		var m = sourceInfo(s, key);
		return m.stale === false && !m.error && Number.isFinite(m.age_seconds) &&
			m.age_seconds >= 0 && m.age_seconds <= limit;
	}
	if (s.type !== 't99w175' || !s.present || t.stale !== false || t.busy || t.error ||
		record(s.t99_session).up !== true || !fresh('serving', 20) || !fresh('t99_session', 15)) return '';
	if (net['Registration state'] === 'registration-denied') return _('Регистрация отклонена');
	if (net.Forbidden === 'yes') return _('Сеть недоступна для регистрации');
	if (noService(net) ||
		['not-registered','not-registered-searching'].includes(net['Registration state']))
		return _('Нет регистрации в сети');
	if (net.PS === 'detached') return _('Нет подключения к пакетной сети');
	return '';
}

function sessionState(session) {
	if (session.up === true)
		return _('Интерфейс активен');
	if (session.available === false)
		return _('Недоступно');
	if (session.pending === true)
		return _('Подключение');
	if (session.up === false)
		return _('Отключено');
	return _('Неизвестно');
}

function sessionInterface(session) {
	return typeof session.interface === 'string' && /^[A-Za-z0-9_.:-]{1,15}$/.test(session.interface)
		? session.interface : '';
}

function sessionChannel(session) {
	var state = sessionState(session), iface = sessionInterface(session);
	return session.up === true ? state + ' (QMI' + (iface ? ' / ' + iface : '') + ')' : state;
}

function sessionAddresses(session) {
	if (!Array.isArray(session.ipv4))
		return [];
	return session.ipv4.filter(function(value) {
		value = record(value);
		return typeof value.address === 'string' && /^(?:\d{1,3}\.){3}\d{1,3}$/.test(value.address)
			&& value.address.split('.').every(function(octet) { return Number(octet) <= 255; })
			&& typeof value.mask === 'number' && value.mask % 1 === 0 && value.mask >= 0 && value.mask <= 32;
	}).map(function(value) { return value.address + '/' + value.mask; });
}

function sessionDNS(session) {
	return Array.isArray(session.dns) ? session.dns.filter(function(value) {
		return typeof value === 'string' && value.trim() !== '';
	}) : [];
}

function linkAddress(link) {
	if (link.raw_ip === true)
		return _('Не применяется (Raw IP)');
	return typeof link.mac === 'string' && /^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$/i.test(link.mac)
		? link.mac : '-';
}

function row(label, value, mono) {
	var rendered;

	if (Array.isArray(value)) {
		rendered = value.length ? value.map(function(v) {
			return E('div', { 'class': mono ? 'text-monospace' : '' }, [ text(v) ]);
		}) : [ '-' ];
	}
	else {
		rendered = [ E('span', { 'class': mono ? 'text-monospace' : '' }, [ text(value) ]) ];
	}

	return E('tr', {}, [
		E('td', { 'style': 'width:32%; font-weight:600' }, [ label ]),
		E('td', {}, rendered)
	]);
}

function level(label, value) {
	var bounds = { RSSI:[-113,-55], RSRP:[-130,-75], RSRQ:[-20,-4],
		SNR:[-10,30], RSCP:[-120,-65], 'Ec/Io':[-24,-2] }[label];
	var v = parseFloat(value);
	if (!bounds || !Number.isFinite(v)) return null;
	return Math.max(0, Math.min(100, Math.round(100 * (v - bounds[0]) / (bounds[1] - bounds[0]))));
}

function card(label, value, note) {
	var percent = level(label, value);
	var color = percent < 25 ? '#da6454' : percent < 50 ? '#db9426' : '#139d88';
	return E('div', { 'class':'vt-metric' }, [
		E('div', { 'class':'vt-caption' }, [ label ]),
		E('strong', {}, [ text(value) ]),
		note ? E('div', { 'class':'vt-hint' }, [ text(note) ]) : '',
		percent == null ? '' : E('div', { 'class':'vt-scale', 'aria-hidden':'true' }, [
			E('div', { style:'background:' + color + ';width:' + percent + '%' })
		])
	]);
}

function grid(children) {
	return E('div', { 'class': 'vt-metrics' }, children);
}

// Match the serving PLMN, never the IMSI. In roaming these can differ.
// A neighbor PCI or a secondary carrier is not a serving cell identity.
function servingCell(s) {
	if (!s || !s.present || s.type !== 't99w175' || record(s.telemetry).stale !== false) return null;
	function recent(key, limit) {
		var src = sourceInfo(s, key);
		return !src.stale && !src.error && Number.isFinite(src.age_seconds) &&
			src.age_seconds >= 0 && src.age_seconds <= limit;
	}
	var net = recent('serving', 20) ? record(s.serving) : {};
	var loc = recent('location', 15) ? record(s.location) : {};
	var at = recent('t99_radio', 15) ? record(s.t99_radio) : {};
	var state = net['Registration state'];
	// A fresh negative NAS result wins. When NAS is unavailable, CEREG
	// confirms LTE registration only, never a 3G cell or the home PLMN.
	if (noService(net) || net.Forbidden === 'yes' || (state && state !== 'registered')) return null;
	if (!state && !(recent('registration', 35) && /^[15]$/.test(csv(s.registration)[1]))) return null;
	var rat = net.rat || loc.rat || (at.cell_id != null ? 'lte' : '');
	var lte = rat === 'lte';
	if (!lte && (rat !== 'umts' || !state)) return null;
	if (!lte) at = {};
	var primary = primaryCell(at) || {};
	function different(a, b) { return a != null && b != null && a !== b; }
	function valid(n, max) { return Number.isInteger(n) && n >= 0 && n <= max; }
	function network(x) {
		return /^\d{3}$/.test(x.MCC) && /^\d{1,3}$/.test(x.MNC) && Number(x.MCC) > 0
			? String(x.MCC) + ('00' + x.MNC).slice(-3) : '';
	}
	var operator = network(net) ? net : network(loc) ? loc : at;
	var plmn = network(operator);
	if (!plmn || [net, loc, at].some(function(x) {
		return (x.MCC != null || x.MNC != null) && network(x) !== plmn;
	})) return null;
	if (different(loc.rat, rat) || disagree(net, loc, at)) return null;

	var qmi = loc.rat === rat && (loc.id != null || (!lte && loc.short_id != null && net.id == null));
	var id = qmi ? (loc.id != null ? loc.id : loc.short_id) : at.cell_id != null ? at.cell_id : net.id;
	var area = loc.area != null ? loc.area : at.tac != null ? at.tac : net.area;
	if (!valid(id, 0x0fffffff) || !id) return null;
	// 4Cells uses the conventional 20-bit macro eNB split, or UMTS CID + LAC.
	var number = lte ? Math.floor(id / 256) : id % 65536;
	if (!lte && different(loc.short_id, number)) return null;
	var canLocate = number > 0 && (lte || (valid(area, 65535) && area > 0 && area !== 65534 && number < 65535));
	var key = qmi ? 'location' : at.cell_id != null ? 't99_radio' : 'serving';
	var source = sourceInfo(s, key);
	return {
		lte: lte, id: id, shortOnly: !lte && qmi && loc.id == null, number: number, area: valid(area, 65535) ? area : null,
		plmn: String(operator.MCC) + String(operator.MNC).padStart(2, '0'),
		channel: qmi ? loc.channel : primary.earfcn, code: qmi ? loc.code : primary.pci,
		band: lte && primary.earfcn != null ? primary.band : null,
		source: key === 't99_radio' ? 'AT' : 'QMI', updated: source.updated_at,
		url: canLocate ? 'https://4cells.ru/?plmn=' + plmn + '&tech=' + (lte ? '3' : '2') +
			'&num=' + number + (lte ? '' : '&lac=' + area) : ''
	};
}

function stationDetails(cell) {
	if (!cell) return E('p', {}, [
		_('Нет согласованных данных о текущей соте. Проверьте регистрацию в сети и повторите через несколько секунд.')
	]);
	var label = cell.lte ? '4G · LTE' : '3G · UMTS';
	var stamp = Number.isFinite(cell.updated) ? new Date(cell.updated * 1000).toLocaleTimeString() : '';
	var cards = [
		card(cell.lte ? _('БС · eNodeB ID') : _('Сота · CID'), cell.number || '—'),
		card(cell.lte ? _('Локальный ID соты') : 'LAC', cell.lte ? cell.id % 256 : cell.area),
		card(cell.lte ? 'PCI' : 'PSC', measurement(cell.code)),
		card(cell.lte ? 'EARFCN' : 'UARFCN', measurement(cell.channel))
	];
	if (cell.lte) cards.push(card('TAC', cell.area));
	if (!cell.shortOnly) cards.push(card('Cell ID', cell.id, '0x' + cell.id.toString(16).toUpperCase()));
	return E('div', { 'class':'vt-station' }, [
		E('strong', {}, [[networkLabel(cell.plmn), label, cell.band ? bandName(cell.band) : ''].filter(Boolean).join(' · ')]),
		E('div', { 'class':'vt-hint' }, [[_('Основная сота'), cell.source, stamp].filter(Boolean).join(' · ')]),
		grid(cards),
		cell.url ? E('p', { 'class':'vt-hint' }, [
			_('При открытии карты 4Cells получит код сети и номер БС или соты. Станции может не быть на карте.')
		]) : E('p', {}, [ _('Для поиска на карте недостаточно данных.') ])
	]);
}

function stationButton(s) {
	var preview = servingCell(s);
	var hint = preview && preview.number ? E('span', { 'class':'vt-station-id' },
		[ (preview.lte ? 'eNB ' : 'CID ') + preview.number ]) : '';
	var label = _('БС на карте');
	function mapLink(cell, title) {
		var rendered = Date.now();
		return E('a', { 'class':'btn cbi-button-action vt-map-button', href:cell.url, target:'_blank',
			rel:'noopener noreferrer', referrerpolicy:'no-referrer',
			title:_('Открыть 4Cells в новой вкладке. Сайт получит код сети и номер БС или соты.'),
			click:function(event) {
				// An old page or dialog must not silently navigate to a previous cell.
				var elapsed = Date.now() - rendered;
				if (elapsed >= 0 && elapsed <= 15000) return;
				event.preventDefault();
				return details();
			}
		}, [ title ]);
	}
	function details() {
		if (button.disabled) return;
		button.disabled = true;
		// Read the router cache again, including when page auto-refresh is off.
		return callStatus().then(requireStatus).then(servingCell).catch(function() { return null; }).then(function(cell) {
			button.disabled = false;
			ui.showModal(_('Базовая станция'), [
				stationDetails(cell),
				E('div', { 'class':'right', style:'display:flex;flex-wrap:wrap;justify-content:flex-end;gap:.6rem' }, [
					E('button', { type:'button', 'class':'btn', click:function() { ui.hideModal(); } }, [ _('Закрыть') ]),
					cell && cell.url ? mapLink(cell, _('Открыть на 4Cells')) : ''
				])
			]);
		});
	}
	var button = E('button', { type:'button', 'class':'btn vt-station-button',
		'aria-haspopup':'dialog', click:details }, [ _('Базовая станция'), hint ]);
	var ready = preview && preview.url;
	var reason = !s.present ? _('Модем не обнаружен.') :
		record(s.telemetry).stale ? _('Ожидаем свежие данные модема.') :
		record(s.serving)['Registration state'] === 'not-registered-searching' || csv(s.registration)[1] === '2'
			? _('Идёт поиск сети.') : _('Ожидаем подтверждение сети и номера текущей соты.');
	return E('div', { 'class':'vt-station-actions' }, [
		button,
		ready ? mapLink(preview, E('span', {}, [label, E('span', { 'class':'vt-map-site' }, ['4Cells'])])) :
			E('button', { type:'button', 'class':'btn vt-map-button', disabled:true }, [label]),
		ready ? '' : E('div', { 'class':'vt-hint' }, [ reason ])
	]);
}

function networkHeader(s, net, ca, umts, session, sig, loc) {
	var strength = umts ? level('RSCP', loc.RSCP != null ? loc.RSCP : sig.rscp_dbm) :
		level('RSRP', measurement(sig.rsrp_dbm, 'dBm', rsrp(s.cesq)));
	var registered = net['Registration state'] === 'registered' && net.Forbidden !== 'yes' && !noService(net);
	var color = strength == null ? '#859199' : strength < 25 ? '#dd6557' : strength < 50 ? '#dc972e' : '#119d88';
	var technology = umts ? '3G · UMTS' : net.rat === 'lte' ? '4G · LTE' : '';
	var band = registered && ca && ca.radio.band ? bandName(ca.radio.band) : '';
	var model = s.model || (s.type === 't99w175' ? 'T99W175' : _('Модем'));
	var plmn = net.MCC && net.MNC ? networkLabel(net.MCC + net.MNC) : '';
	var provider = registered && plmn ? plmn : operatorName(s.operator);
	var address = session.up ? sessionAddresses(session).join(' · ') : '';
	return E('div', { 'class':'vt-overview' }, [
		E('div', { 'class':'vt-bars', 'aria-hidden':'true' }, [0,1,2,3,4].map(function(i) {
			return E('span', {style:'height:' + (8 + 7*i) + 'px;background:' +
				(strength != null && strength > i*20 ? color : '#85919945') });
		})),
		E('div', { 'class':'vt-provider' }, [
			E('div', { 'class':'vt-caption' }, [model]),
			E('strong', {}, [provider]),
			address ? E('div', { 'class':'vt-hint' }, [address]) : ''
		]),
		E('div', { 'class':'vt-carriers' }, [
			technology ? E('strong', {}, [[technology,band].filter(Boolean).join(' · ')]) : '',
			ca && registered ? E('div', {}, [ _('Агрегация') + ' · ' + ca.summary ]) : '',
			ca && ca.states !== '-' ? E('div', { 'class':'vt-hint' }, [ca.states]) : '',
			ca && ca.at !== '-' && ca.states === '-' ? E('div', { 'class':'vt-hint' }, ['AT · ' + ca.at]) : ''
		]),
		s.type === 't99w175' ? stationButton(s) : ''
	]);
}

function dashboardStyles() {
	return E('style', {}, [
		'.vtmodem-status{overflow-wrap:anywhere;font-variant-numeric:tabular-nums}' +
		'.vtmodem-status .cbi-section{scroll-margin:5rem;min-width:0}' +
		'.vt-station-actions{display:flex;align-items:stretch;gap:.5rem;flex-wrap:wrap;flex:1 0 100%}' +
		'.vt-station-actions .btn{display:flex;align-items:center;justify-content:center;white-space:normal;text-align:center;max-width:100%;height:auto;min-height:40px;font-weight:600;box-sizing:border-box}' +
		'.vt-station-actions .vt-station-id{white-space:nowrap;font-weight:400;margin-left:.5rem}' +
		'.vt-station-actions .vt-map-site{font-weight:400;margin-left:.5rem}' +
		'.vt-station-actions .vt-hint{align-self:center}.vt-station-actions .btn:disabled{opacity:.65;cursor:default}' +
		'.vt-station-actions a.vt-map-button{color:#fff;background:#08796d;border:1px solid #08796d;text-shadow:none;text-decoration:none}' +
		'.vt-station-actions a.vt-map-button:hover,.vt-station-actions a.vt-map-button:focus{background:#045b52}' +
		'.vt-station{overflow-wrap:anywhere;line-height:1.55}.vt-station .vt-metrics{grid-template-columns:repeat(2,minmax(0,1fr))}' +
		'.vt-station .vt-metric:last-child:nth-child(odd){grid-column:1/-1}' +
		'.vtmodem-status .vt-overview{display:flex;align-items:center;flex-wrap:wrap;gap:.8rem;padding:1rem;border-radius:.65rem;' +
			'background:linear-gradient(110deg,#1099871c,#3988c40e);border:1px solid #148c803d;margin-bottom:.75rem}' +
		'.vt-bars{display:flex;gap:4px;align-items:end;flex:none}.vt-bars span{display:block;width:6px;border-radius:2px}' +
		'.vt-provider strong{display:block;font-size:1.45rem;line-height:1.4}.vt-carriers{margin-left:auto;text-align:right;line-height:1.6}' +
		'.vt-carriers strong{font-size:1.15rem}.vt-caption{font-size:.87rem;opacity:.8}.vt-hint{font-size:.84rem;opacity:.75}' +
		'.vt-metrics{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,145px),1fr));gap:.6rem;margin:.5rem 0 1rem}' +
		'.vt-metric{border:1px solid #8192a342;border-radius:.55rem;padding:.8rem;min-width:0}' +
		'.vt-metric strong{display:block;margin:.35rem 0;font-size:1.1rem;line-height:1.25}' +
		'.vt-scale{height:6px;margin-top:.7rem;background:#899aaa36;overflow:hidden;border-radius:6px}.vt-scale div{height:100%;border-radius:6px}' +
		'.vtmodem-status .vt-tools{display:flex;align-items:center;gap:.65rem;flex-wrap:wrap;margin:.6rem 0}' +
		'.vtmodem-status .vt-tools a{font-weight:600}.vtmodem-status .vt-tools span{font-size:.85rem}' +
		'.vtmodem-status .vt-data td{padding:.6rem;vertical-align:middle}.vtmodem-status .vt-data tr:nth-child(even){background:#8696a410}' +
		'.vtmodem-status .vt-data{display:table;width:100%;table-layout:fixed}.vtmodem-status .vt-data tr{display:table-row}' +
		'.vtmodem-status .vt-data td{display:table-cell;white-space:normal;overflow-wrap:anywhere}' +
		'@media(max-width:600px){.vtmodem-status .vt-overview{gap:.65rem;padding:.8rem}.vt-carriers{width:100%;text-align:left}' +
		'.vt-station-actions .btn{flex:1 1 0;flex-direction:column;padding:.4rem;min-height:44px;line-height:1.3;font-size:.94rem}' +
		'.vt-station-actions .vt-station-id,.vt-station-actions .vt-map-site{display:block;margin:.2rem 0 0}.vt-station-actions .vt-hint{width:100%}' +
		'.vtmodem-status .vt-tools{gap:.45rem;margin:.4rem 0}.vtmodem-status .vt-tools label{font-size:.9rem}' +
		'.vt-metrics{grid-template-columns:repeat(2,minmax(0,1fr))}.vt-metric{padding:.55rem}.vt-metric strong{font-size:.96rem}.vt-metric:last-child:nth-child(odd){grid-column:1/-1}' +
		'.vtmodem-status .vt-data td{padding:.45rem .25rem;font-size:.88rem}.vtmodem-status .vt-tools label{flex:1 1 auto}}'
	]);
}

function networkLabel(plmn) {
	var name = ({ '25020': 'T2', '25099': 'Билайн' })[plmn];
	return name ? name + ' · ' + plmn : plmn || '-';
}

function canWrite() {
	return typeof L !== 'undefined' && L.hasViewPermission() === true;
}

function diagnosticPanel(s, refresh) {
	var d = record(s.diagnostic), note = E('p', { 'role': 'status' });
	function button(action, title, prompt) {
		return E('button', { type: 'button', 'class': 'btn cbi-button-action', click: function() {
			if (!window.confirm(prompt)) return;
			var request = rpc.declare({ object: 'vtmodem', method: 'diagnostic',
				params: ['action', 'generation', 'confirm'], expect: {}, reject: true });
			note.textContent = _('Отправка…');
			return request(action, s.generation, true).then(function(r) {
				note.textContent = r.ok ? _('Запрос принят. Обновите статус через две минуты.') : _('Модем занят или изменился. Обновите статус.');
				if (r.ok && refresh) refresh();
			}).catch(function() { note.textContent = _('Проверьте статус перед повторной попыткой.'); });
		} }, [ title ]);
	}
	var items = [ E('h3', {}, [ _('Диагностика T99W175') ]) ];
	if (canWrite()) items.push(
		E('p', {}, [ _('Доступно при отключённой передаче данных. Опрос и SMS могут задержаться до двух минут.') ]),
		button('scan', _('Найти сети'), _('Запустить поиск операторов без смены режима?')), ' ',
		button('recover', _('Восстановить NAS'), _('При подтверждённом исчерпании клиентов NAS перезапустить только модем? Связь временно прервётся.')), note);
	else items.push(E('p', {}, [ _('Для запуска диагностики нужны права записи.') ]));
	if (d.action) {
		items.push(E('p', {}, [ (d.action === 'scan' ? _('Поиск сетей') : _('Восстановление NAS')) + ' · ' +
			(!d.done ? _('Выполняется…') : d.ok ? _('Завершено') : _('Не выполнено') + ' · ' + text(d.reason)) ]));
		(Array.isArray(d.networks) ? d.networks : []).forEach(function(x) {
			if (!x || typeof x.RAT !== 'string') return;
			items.push(E('p', {}, [ networkLabel(x.MCC + x.MNC) + ' · ' + x.RAT.toUpperCase() + ' · ' + text(x.Status) ]));
		});
	}
	return E('div', { 'class': 'cbi-section' }, items);
}

function currentRadio(s) {
	var live = Object.assign({}, s);
	var limits = { location:15, serving:20, qmi_signal:15, t99_radio:15, t99_ca:40,
		qmi_radio:s.type === 't99w175' ? 40 : 90, t99_session:15 };
	['location','serving','qmi_signal','qmi_radio','t99_radio','t99_ca','csq','cesq','attached','operator',
		'registration','registration_ps','registration_cs','t99_session','t99_temperature',
		'xcesq','cell_measurement','ca_state','temperature','data_channel'].forEach(function(k) {
		var source = sourceInfo(s, k);
		if (record(s.telemetry).stale || record(s.telemetry).busy || record(s.telemetry).error || source.stale || source.error ||
			(source.age_seconds !== undefined && (!Number.isFinite(source.age_seconds) ||
			source.age_seconds < 0 || (limits[k] && source.age_seconds > limits[k])))) live[k] = null;
	});
	return live;
}

function renderStatus(s, refresh) {
	s = s || {};

	if (!s.present) {
		return E([], [
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('Модем не обнаружен') ]),
				E('p', {}, [ _('Поддерживаемый модем сейчас недоступен.') ]),
				stationButton(s)
			])
		]);
	}

	var isT99 = s.type === 't99w175';
	s = currentRadio(s);
	var net = record(s.serving), loc = record(s.location);
	if (net.rat && loc.rat && net.rat !== loc.rat) loc = {};
	var conflict = packetConflict(s);
	if (noService(net) || net.Forbidden === 'yes' || net['Registration state'] === 'registration-denied') {
		loc = {};
		s.qmi_signal = s.qmi_radio = s.t99_radio = s.t99_ca = s.csq = s.cesq = null;
	}
	var umts = (net.rat || loc.rat) === 'umts';
	var detected = net.MCC && net.MNC ? networkLabel(net.MCC + net.MNC) : '';
	var home = typeof s.imsi === 'string' && /^250[0-9]{2}/.test(s.imsi) ? networkLabel(s.imsi.slice(0, 5)) : '-';
	var state = ({ 'registration-denied': _('Регистрация отклонена'), 'not-registered-searching': _('Поиск сети'),
		'not-registered': _('Не зарегистрирован'), registered: net['Roaming status'] === 'on' ? _('В роуминге') : _('Зарегистрирован') })[net['Registration state']];
	if (net.Forbidden === 'yes' && net['Registration state'] !== 'registration-denied')
		state = _('Сеть недоступна для регистрации');
	else if (noService(net) && (!state || net['Registration state'] === 'registered'))
		state = _('Нет регистрации в сети');
	var isDW = s.type === 'dell-dw5821e';
	var isQmi = isT99 || isDW;
	var qmiSession = record(isQmi && s.t99_session);
	var t99Link = record(isT99 && s.t99_link);
	var summary = grid([
		card(_('SIM'), simState(s.sim_state), s.iccid ? _('ICCID определён') : ''),
		card(_('Оператор'), operatorName(s.operator), detected ? _('Обнаружена сеть ') + detected : ''),
		card(_('Сеть'), state || registrationName(umts ? s.registration_ps : s.registration)),
		card(_('Передача данных'), isQmi ? (conflict ? _('Недоступна') : sessionState(qmiSession)) : dataState(s),
			isQmi ? sessionInterface(qmiSession) || '-' : s.data_interface || '-')
	]);

	var signalData = isQmi && s.qmi_signal || {};
	var qmiRadio = isQmi && s.qmi_radio || {};
	var t99Temperature = isT99 && s.t99_temperature || {};
	var t99Radio = isT99 && s.t99_radio || {};
	var ca = isT99 && !umts ? carrierReadings(s) : null;
	if (ca && ca.conflict) t99Radio = {};
	// If NAS temporarily fails, use one fresh DEBUG sample for the whole
	// set of LTE metrics. Never present an SCC as the serving signal.
	var debug = sourceInfo(s, 't99_radio'), primary = primaryCell(t99Radio);
	var useDebug = ca && !Number.isFinite(signalData.rsrp_dbm) &&
		(!net['Registration state'] || net['Registration state'] === 'registered') &&
		Number.isFinite(debug.age_seconds) && debug.age_seconds >= 0 && debug.age_seconds <= 15 &&
		primary && Number.isFinite(primary.rsrp_dbm);
	if (useDebug) signalData = primary;
	var signalCards = [
		card(_('RSSI'), measurement(signalData.rssi_dbm, 'dBm', useDebug ? '-' : rssi(s.csq))),
		card(_('RSRP'), measurement(signalData.rsrp_dbm, 'dBm', rsrp(s.cesq))),
		card(_('RSRQ'), measurement(signalData.rsrq_db, 'dB', useDebug ? '-' : rsrq(s.cesq)))
	];
	if (umts) signalCards = [ signalCards[0], card('RSCP', measurement(loc.RSCP != null ? loc.RSCP : signalData.rscp_dbm, 'dBm')),
		card('Ec/Io', measurement(loc.ECIO, 'dB')) ];
	else if (isQmi)
		signalCards.push(card(_('SNR'), measurement(signalData.snr_db, 'dB')));
	signalCards.push(isT99
		? card(_('Температура'), measurement(t99Temperature.tsens_c, '°C'),
			'TSENS; PA: ' + measurement(t99Temperature.pa_c, '°C') + '; '
			+ _('Корпус') + ': ' + measurement(t99Temperature.skin_c, '°C'))
		: card(_('Температура'), temperature(s.temperature)));
	var signal = grid(signalCards);

	var radioRows = [
		row(isT99 ? _('Регистрация LTE по AT') : _('Регистрация LTE'), registrationName(s.registration)),
		row(_('Ответ CEREG'), s.registration, true)
	];
	if (isT99) {
		radioRows.unshift(row(_('Домашняя сеть SIM'), home), row(_('Обнаруженная сеть'), detected || '-'),
			row(_('Состояние NAS'), [net['Registration state'], net.Status, net.PS,
				net.Forbidden === 'yes' ? 'Forbidden' : ''].filter(Boolean).join(' · ')),
			row(_('3G · пакетная регистрация'), registrationName(s.registration_ps)),
			row(_('Голосовая регистрация'), registrationName(s.registration_cs)));
		if (umts) radioRows.push(row(_('Диапазон 3G'), qmiRadio.wcdma ? 'WCDMA ' + qmiRadio.wcdma : 'UMTS'),
			row('UARFCN', measurement(loc.channel)), row('PSC', measurement(loc.code)),
			row('LAC', measurement(loc.area)), row(_('Идентификатор соты'), measurement(loc.id)));
		else {
			// Use a coherent station snapshot before falling back to raw diagnostics.
			var cell = servingCell(s);
			var rawId = ca.conflict ? null : t99Radio.cell_id != null ? t99Radio.cell_id : loc.id;
			radioRows.push(
				row(_('Диапазон LTE'), bandName(ca.radio.band)),
				row(_('EARFCN'), measurement(ca.radio.earfcn)),
				row(_('Ширина канала'), measurement(ca.radio.bandwidth_mhz, 'MHz')),
				row(_('Агрегация LTE'), ca.summary),
				row(_('Дополнительные несущие · QMI'), ca.states),
				row(_('Список несущих · AT^CA_INFO?'), ca.at),
				row(_('Идентификатор соты'), measurement(cell ? cell.id : rawId)),
				row(_('TAC'), measurement(cell ? cell.area : t99Radio.tac)),
				row(_('Мощность передачи'), measurement(t99Radio.tx_power_dbm, 'dBm')),
				row(_('RSRP по антеннам'), antennaSignal(t99Radio.antenna_rsrp_dbm))
			);
		}
	}
	else if (isDW) {
		radioRows.push(
			row(_('Диапазон LTE'), bandName(qmiRadio.band)),
			row(_('EARFCN'), measurement(qmiRadio.earfcn)),
			row(_('Ширина канала'), measurement(qmiRadio.bandwidth_mhz, 'MHz'))
		);
	}
	else {
		radioRows.push(
			row(_('Дополнительные измерения сигнала'), s.xcesq, true),
			row(_('Измерения соты'), s.cell_measurement, true),
			row(_('Агрегация LTE'), s.ca_state, true)
		);
	}
	radioRows.push(
		row(_('Регистрация в пакетной сети'), attachedState(s.attached)),
		row(_('Канал данных'), isQmi ? sessionChannel(qmiSession) : s.data_channel, true)
	);
	if (isQmi)
		radioRows.push(row(_('Адрес IPv4'), sessionAddresses(qmiSession), true));
	(Array.isArray(loc.neighbors) ? loc.neighbors : []).forEach(function(n) {
		if (!n) return;
		radioRows.push(row(n.rat === 'umts' ? _('Соседняя 3G') : _('Соседняя LTE'),
			n.rat === 'umts' ? 'UARFCN ' + n.channel + ' · PSC ' + n.code + ' · RSCP ' + measurement(n.RSCP, 'dBm') + ' · Ec/Io ' + measurement(n.ECIO, 'dB')
			: 'EARFCN ' + n.channel + ' · PCI ' + n.code + ' · RSRP ' + measurement(n.RSRP, 'dBm') + ' · RSRQ ' + measurement(n.RSRQ, 'dB')));
	});
	var radio = E('table', { 'class': 'table vt-data' }, radioRows);

	var modem = E('table', { 'class': 'table vt-data' }, [
		row(_('Номер сборки'), record(s.build).build_run),
		row(_('Версия VT Modem'), record(s.build).vtmodem_version),
		row(_('Исходники сборки'), record(s.build).source_commit, true),
		row(_('Производитель'), s.manufacturer),
		row(_('Модель'), s.model),
		row(_('Прошивка модема'), s.firmware, true),
		row(_('IMEI'), s.imei, true),
		row(_('CFUN'), s.cfun, true),
		row(_('ICCID'), s.iccid, true),
		row(_('IMSI'), s.imsi, true),
		row(_('USB ID'), s.usb_id, true),
		row(_('Устройство USB'), s.usb_device, true),
		row(_('Порт AT'), s.at_port, true),
		row(_('Интерфейс данных'), s.data_interface, true),
		row(_('MAC интерфейса данных'), isT99 ? linkAddress(t99Link) : s.data_mac, true),
		row(_('Контексты PDP'), s.pdp_contexts, true),
		row(isQmi ? _('Серверы DNS') : _('Профили DNS'), isQmi ? sessionDNS(qmiSession) : s.dns, true)
	]);

	return E([], [
		E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Обзор') ]),
			networkHeader(s, net, ca, umts, qmiSession, signalData, loc), summary,
			conflict ? E('p', { 'class':'alert-message warning', 'role':'status' }, [
				conflict + '. ' + _('Интерфейс modem активен, но передача данных через мобильную сеть недоступна.')
			]) : ''
		]),
		E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Сигнал') ]),
			signal,
			useDebug ? E('div', { 'class':'vt-hint' }, [
				_('Сигнал основной несущей по AT^DEBUG?') + ' · ' + Math.floor(debug.age_seconds) + ' ' + _('с назад')
			]) : ''
		]),
		E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Радиосеть и сота') ]),
			radio,
			isT99 && !umts ? carrierTable(t99Radio.cells) : ''
		]),
		isT99 && s.generation ? diagnosticPanel(s, refresh) : "",
		E('div', { 'id':'vt-device', 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Сведения о модеме') ]),
			modem
		])
	]);
}

function validStatus(value) {
	return value !== null && typeof value === 'object' && !Array.isArray(value)
		&& typeof value.present === 'boolean';
}

function requireStatus(value) {
	if (!validStatus(value))
		throw new Error(_('Модем вернул некорректный ответ.'));
	return value;
}

function errorText(error) {
	return error && typeof error.message === 'string' && error.message
		? error.message : typeof error === 'string' && error
			? error : _('Ошибка запроса статуса.');
}

function createRefreshController(options) {
	var interval = 30000, timer = null, pending = null;
	var started = false, stopped = false, suspended = false, busy = false;
	var initial = options.initial || {};
	var status = validStatus(initial.status) ? initial.status : null;
	var lastSuccess = status ? initial.completedAt : null;
	var error = initial.error ? errorText(initial.error) : null;

	function state() {
		return { status: status, lastSuccess: lastSuccess, error: error,
			busy: busy, interval: interval, stopped: stopped };
	}

	function notify() {
		if (!stopped)
			options.onState(state());
	}

	function clearTimer() {
		if (timer !== null) {
			options.clearTimer(timer);
			timer = null;
		}
	}

	function schedule() {
		clearTimer();
		if (started && !stopped && !suspended && !busy && interval && !options.isHidden())
			timer = options.setTimer(function() {
				timer = null;
				refresh();
			}, interval);
	}

	function refresh() {
		if (stopped || suspended || !started || options.isHidden())
			return Promise.resolve(false);
		if (busy)
			return pending;
		clearTimer();
		busy = true;
		// Keep this promise until transport settlement; no timeout race can
		// unlock another request while this one is still running.
		pending = Promise.resolve().then(options.query).then(function(value) {
			if (stopped)
				return false;
			status = requireStatus(value);
			lastSuccess = options.now();
			error = null;
			return true;
		}).catch(function(failure) {
			if (!stopped)
				error = errorText(failure);
			return false;
		}).then(function(success) {
			busy = false;
			pending = null;
			if (!stopped) {
				notify();
				schedule();
			}
			return success;
		});
		notify();
		return pending;
	}

	return {
		start: function() {
			if (started || stopped)
				return;
			started = true;
			notify();
			schedule();
		},
		refresh: refresh,
		setInterval: function(value) {
			if (stopped || [ 0, 5000, 10000, 30000, 60000 ].indexOf(value) === -1)
				return false;
			interval = value;
			notify();
			schedule();
			return true;
		},
		visibilityChanged: function() {
			if (!started || stopped || suspended)
				return;
			clearTimer();
			if (!options.isHidden() && interval)
				refresh();
		},
		suspend: function() {
			suspended = true;
			clearTimer();
		},
		resume: function() {
			if (stopped || !suspended)
				return;
			suspended = false;
			if (interval)
				refresh();
		},
		stop: function() {
			stopped = true;
			clearTimer();
		},
		state: state
	};
}

function bindRefreshLifecycle(root, controller, doc, page, Observer) {
	var mounted = false, disposed = false;
	var observer = new Observer(checkAttachment);

	function dispose() {
		if (disposed)
			return;
		disposed = true;
		observer.disconnect();
		doc.removeEventListener('visibilitychange', onVisibility);
		page.removeEventListener('pagehide', onPageHide);
		page.removeEventListener('pageshow', onPageShow);
		controller.stop();
	}

	function checkAttachment() {
		if (disposed)
			return;
		if (root.isConnected) {
			if (!mounted) {
				mounted = true;
				controller.start();
			}
		}
		else if (mounted)
			dispose();
	}

	function onVisibility() {
		checkAttachment();
		if (mounted && !disposed)
			controller.visibilityChanged();
	}

	function onPageHide(event) {
		if (event.persisted)
			controller.suspend();
		else
			dispose();
	}

	function onPageShow(event) {
		checkAttachment();
		if (event.persisted && mounted && !disposed)
			controller.resume();
	}

	// LuCI attaches the returned root only after render() has completed.
	observer.observe(doc.documentElement, { childList: true, subtree: true });
	doc.addEventListener('visibilitychange', onVisibility);
	page.addEventListener('pagehide', onPageHide);
	page.addEventListener('pageshow', onPageShow);
	checkAttachment();
	return dispose;
}

// Counter arithmetic uses decimal strings so 64-bit counters are not rounded
// before subtraction. Number conversion is limited to the small interval delta.
function byteString(value) {
	if (typeof value !== 'string' || !/^[0-9]{1,20}$/.test(value))
		return null;
	value = value.replace(/^0+(?=\d)/, '');
	return value.length === 20 && value > '18446744073709551615' ? null : value;
}

function subtractBytes(after, before) {
	after = byteString(after); before = byteString(before);
	if (after === null || before === null || after.length < before.length ||
		(after.length === before.length && after < before))
		return null;
	var out = '', borrow = 0;
	for (var i = after.length - 1, j = before.length - 1; i >= 0; i--, j--) {
		var digit = Number(after[i]) - (j >= 0 ? Number(before[j]) : 0) - borrow;
		borrow = digit < 0 ? 1 : 0;
		out = String(digit + borrow * 10) + out;
	}
	return out.replace(/^0+(?=\d)/, '');
}

function gigabytes(value) {
	var digits = typeof value === 'string' && /^[0-9]{1,24}$/.test(value) ? value.replace(/^0+(?=\d)/, '') : null;
	if (digits === null)
		return '-';
	while (digits.length < 10) digits = '0' + digits;
	return digits.slice(0, -9) + '.' + digits.slice(-9, -6) + ' ' + _('ГБ');
}

function trafficRate(previous, current) {
	previous = record(previous); current = record(current);
	var a = record(previous.live), b = record(current.live);
	var elapsed = b.monotonic_ms - a.monotonic_ms;
	if (!previous.interface || previous.interface !== current.interface || !a.boot_id ||
		a.boot_id !== b.boot_id || a.ifindex !== b.ifindex || !Number.isFinite(elapsed) ||
		elapsed <= 0 || elapsed > 30000)
		return null;
	var rx = subtractBytes(b.rx_bytes, a.rx_bytes), tx = subtractBytes(b.tx_bytes, a.tx_bytes);
	if (rx === null || tx === null || Number(rx) > Number.MAX_SAFE_INTEGER || Number(tx) > Number.MAX_SAFE_INTEGER)
		return null;
	return { rx_mbps: Number(rx) * 8 / elapsed / 1000, tx_mbps: Number(tx) * 8 / elapsed / 1000 };
}

function trafficSpeed(mbps) {
	if (!Number.isFinite(mbps) || mbps < 0) return '-';
	if (mbps === 0 || mbps >= 1) return measurement(mbps, _('Мбит/с'));
	if (mbps >= 0.001) return measurement(mbps * 1000, _('кбит/с'));
	return measurement(mbps * 1000000, _('бит/с'));
}

function renderTraffic(data, rate, confirmTime) {
	data = record(data);
	var labels = [ _('Период'), _('Принято'), _('Передано'), _('Всего') ];
	var period = record(data.period);
	var periods = [ [ _('Сегодня') + (period.day ? ' · ' + period.day : ''), data.today ], [ _('Этот месяц') + (period.month ? ' · ' + period.month : ''), data.month ],
		[ _('За весь период учёта'), data.total ] ];
	var rows = periods.map(function(period) {
		var counters = record(period[1]);
		return E('tr', { 'class': 'tr' }, [ period[0], gigabytes(counters.rx_bytes),
			gigabytes(counters.tx_bytes), gigabytes(counters.total_bytes) ].map(function(value, index) {
			return E('td', { 'class': 'td', 'data-title': labels[index] }, [ value ]);
		}));
	});
	return E('div', {}, [
		grid([ card(_('Скорость приёма'), trafficSpeed(rate && rate.rx_mbps)),
			card(_('Скорость передачи'), trafficSpeed(rate && rate.tx_mbps)),
			card(_('Принято интерфейсом'), gigabytes(record(data.live).rx_bytes), _('С момента создания интерфейса')),
			card(_('Передано интерфейсом'), gigabytes(record(data.live).tx_bytes), _('С момента создания интерфейса')) ]),
		E('table', { 'class': 'table' }, [ E('tr', { 'class': 'tr table-titles' },
			labels.map(function(label) { return E('th', { 'class': 'th', 'scope': 'col' }, [ label ]); })) ].concat(rows)),
		E('p', { 'style': 'opacity:.75' }, [ _('Интерфейс: '), text(data.interface), '. ',
			_('1 ГБ = 1 000 000 000 байт. Даты — по времени роутера. История обновляется после сохранения счётчиков, до 10 минут; текущая скорость — каждые 5 секунд. Учёт оператора может отличаться.') ]),
		data.accounting_since ? E('p', {}, [ _('Начало учёта: '), new Date(data.accounting_since * 1000).toLocaleString() ]) : '',
		data.updated_at ? E('p', {}, [ _('Последнее сохранение статистики: '), new Date(data.updated_at * 1000).toLocaleString() ]) : '',
		data.clock_synced === false ? E('div', { 'class': 'alert-message warning' }, [
			E('p', {}, [ _('История начнёт записываться после синхронизации или подтверждения времени. Трафик до этого момента в историю не попадёт. Текущие счётчики интерфейса доступны выше.') ]),
			E('p', {}, [ _('Время роутера: '), Number.isFinite(data.router_time) ? new Date(data.router_time * 1000).toLocaleString() : '-', '. ',
				_('Проверьте дату и время. Если они неверны, исправьте их в '),
				E('a', { 'href': '/cgi-bin/luci/admin/system/system' }, [ _('настройках системы') ]), '.' ]),
			confirmTime && canWrite() ? E('button', { 'class': 'btn', 'type': 'button', 'click': confirmTime }, [ _('Время верное — начать учёт') ]) : ''
		]) : '',
		data.stale ? E('p', { 'class': 'alert-message warning' }, [ _('История трафика давно не обновлялась. Показаны последние сохранённые значения.') ]) : '',
		data.ok === false ? E('p', { 'class': 'alert-message warning' }, [
			_('История трафика пока недоступна.') ]) : ''
	]);
}

function sourceInfo(status, name) {
	return record(record(record(status).telemetry).sources)[name] || {};
}

function telemetryMessage(status) {
	var telemetry = record(record(status).telemetry);
	if (!Object.keys(telemetry).length)
		return '';
	if (telemetry.busy === 'sms')
		return _('Выполняется операция SMS. Измерения сигнала временно приостановлены.');
	var sources = record(telemetry.sources);
	if (telemetry.stale || telemetry.error || Object.keys(sources).some(function(name) { return !sources[name] || sources[name].stale || sources[name].error; }))
		return _('Часть измерений устарела или недоступна. Показаны последние полученные значения.');
	var signal = sourceInfo(status, 'qmi_signal');
	return typeof signal.age_seconds === 'number'
		? _('Возраст измерения сигнала: ') + Math.max(0, Math.floor(signal.age_seconds)) + ' ' + _('с') : '';
}

function alignmentSample(status, elapsedSeconds) {
	elapsedSeconds = elapsedSeconds === undefined ? 0 : Number.isFinite(elapsedSeconds) ? Math.max(0, elapsedSeconds) : Infinity;
	function fresh(source, limit) {
		return !source.stale && !source.error && Number.isFinite(source.monotonic_ms) && source.monotonic_ms >= 0 &&
			Number.isFinite(source.age_seconds) && source.age_seconds >= 0 &&
			source.age_seconds + elapsedSeconds <= (limit || 15);
	}
	status = record(status);
	if (status.type !== 't99w175' || !status.present || record(status.telemetry).stale) return null;
	var net = fresh(sourceInfo(status, 'serving'), 20) ? record(status.serving) : {};
	var src = sourceInfo(status, 'location'), loc = fresh(src) ? record(status.location) : {};
	if (noService(net) || net.Forbidden === 'yes' || (net['Registration state'] && net['Registration state'] !== 'registered') ||
		disagree(net, loc, {})) return null;
	if ((net.rat || loc.rat) === 'umts') {
		if (loc.rat !== 'umts') return null;
		if (![loc.id,loc.channel,loc.code,loc.RSCP,loc.ECIO].every(Number.isFinite)) return null;
		return { umts: true, generation: status.generation, stamp: src.monotonic_ms, at: Number(src.updated_at) * 1000,
			rscp: loc.RSCP, ecio: loc.ECIO, cell: ['3G',loc.id,loc.channel,loc.code].join('/'),
			label: '3G · UARFCN ' + loc.channel + ' · PSC ' + loc.code + ' · ' + _('Сота ') + loc.id };
	}
	var cell = record(status.t99_radio);
	var main = primaryCell(cell) || {};
	var source = sourceInfo(status, 't99_radio');
	if (fresh(source) && disagree(net, loc, cell)) return null;
	var signal = { rsrp_dbm: main.rsrp_dbm, rsrq_db: main.rsrq_db, snr_db: main.snr_db };
	var identity = [ cell.cell_id, main.band, main.earfcn, main.pci ];
	// Prefer one DEBUG response for both serving-cell identity and measurements;
	// a cached RF-band response must not label a newer QMI sample from another cell.
	var coherent = fresh(source) &&
		[ signal.rsrp_dbm, signal.rsrq_db, signal.snr_db ].every(Number.isFinite);
	if (!coherent) {
		source = sourceInfo(status, 'qmi_signal');
		signal = record(status.qmi_signal);
		identity = [];
	}
	if (!fresh(source) ||
		![ signal.rsrp_dbm, signal.rsrq_db, signal.snr_db ].every(Number.isFinite)) return null;
	var cellKey = identity.length && identity.every(Number.isFinite) ? identity.join('/') : null;
	return { generation: status.generation, stamp: source.monotonic_ms, at: Number(source.updated_at) * 1000,
		rsrp: signal.rsrp_dbm, rsrq: signal.rsrq_db, snr: signal.snr_db,
		cell: cellKey, label: cellKey ? bandName(main.band) + ' · EARFCN ' + main.earfcn +
			' · PCI ' + main.pci + ' · ' + _('Сота ') + cell.cell_id : _('Сота уточняется') };
}

function pushAlignment(samples, sample) {
	if (!sample) return false;
	if (samples.length && (samples[0].generation !== sample.generation || !!samples[0].umts !== !!sample.umts))
		samples.splice(0);
	if (samples.length && sample.stamp === samples[samples.length - 1].stamp) return false;
	if (samples.length && sample.stamp < samples[samples.length - 1].stamp)
		samples.splice(0); // Collector/boot monotonic epoch changed.
	samples.push(sample);
	while (samples.length > 120 || (samples.length && sample.stamp - samples[0].stamp > 600000))
		samples.shift();
	return true;
}

function alignmentSnapshot(samples, label) {
	var last = samples[samples.length - 1];
	if (!last || !last.cell)
		return null;
	var windowSamples = [];
	for (var i = samples.length - 1; i >= 0 && windowSamples.length < 6; i--) {
		if (samples[i].cell !== last.cell || last.stamp - samples[i].stamp > 30000 ||
			(i < samples.length - 1 && samples[i + 1].stamp - samples[i].stamp > 12000))
			break;
		windowSamples.unshift(samples[i]);
	}
	if (windowSamples.length < 2)
		return null;
	function median(key) {
		var values = windowSamples.map(function(item) { return item[key]; }).sort(function(a, b) { return a - b; });
		var mid = Math.floor(values.length / 2);
		return values.length % 2 ? values[mid] : (values[mid - 1] + values[mid]) / 2;
	}
	if (last.umts) return { umts: true, label: String(label || '').trim().slice(0, 60) || _('Замер'), cell: last.cell,
		cell_label: last.label, at: last.at, count: windowSamples.length, rscp: median('rscp'), ecio: median('ecio') };
	return { label: String(label || '').trim().slice(0, 60) || _('Замер'), cell: last.cell,
		cell_label: last.label, at: last.at, count: windowSamples.length,
		rsrp: median('rsrp'), rsrq: median('rsrq'), snr: median('snr') };
}

function readSnapshots(storage) {
	try {
		var text = storage.getItem('vtmodem.antenna.samples.v1');
		if (!text || text.length > 12000) return [];
		var data = JSON.parse(text);
		return Array.isArray(data) ? data.slice(-6).filter(function(item) {
			return item && typeof item.label === 'string' && item.label.length <= 60 &&
				typeof item.cell === 'string' && item.cell.length < 100 &&
				typeof item.cell_label === 'string' && item.cell_label.length < 180 &&
				(item.umts ? [item.rscp,item.ecio,item.at,item.count] : [ item.rsrp, item.rsrq, item.snr, item.at, item.count ]).every(Number.isFinite);
		}) : [];
	}
	catch (error) { return []; }
}

function signalGraph(samples, key, title, unit) {
	if (samples.length < 2)
		return E('div', {}, [ E('strong', {}, [ title ]), E('p', {}, [ _('Ожидание новых измерений…') ]) ]);
	var values = samples.map(function(item) { return item[key]; });
	var low = Math.floor(Math.min.apply(null, values) - 1), high = Math.ceil(Math.max.apply(null, values) + 1);
	var begin = samples[0].stamp, span = Math.max(1, samples[samples.length - 1].stamp - begin);
	function node(tag, attrs, value) {
		var element = document.createElementNS('http://www.w3.org/2000/svg', tag);
		Object.keys(attrs || {}).forEach(function(name) { element.setAttribute(name, attrs[name]); });
		if (value !== undefined) element.textContent = value;
		return element;
	}
	var svg = node('svg', { viewBox: '0 0 360 130', role: 'img', 'aria-label': title + ' (' + unit + ')',
		style: 'display:block;width:100%;height:auto;color:inherit' });
	[ low, (low + high) / 2, high ].forEach(function(value) {
		var y = 100 - (value - low) / (high - low) * 85;
		svg.appendChild(node('line', { x1: 38, y1: y, x2: 352, y2: y, stroke: 'currentColor', 'stroke-opacity': '.15' }));
		svg.appendChild(node('text', { x: 34, y: y + 4, 'text-anchor': 'end', fill: 'currentColor', 'font-size': 10 },
			String(Number(value.toFixed(1)))));
	});
	var segments = [], segment = [];
	samples.forEach(function(sample, index) {
		if (index && (sample.cell !== samples[index - 1].cell || sample.stamp - samples[index - 1].stamp > 12000)) {
			segments.push(segment); segment = [];
		}
		segment.push((38 + (sample.stamp - begin) / span * 314).toFixed(1) + ',' +
			(100 - (sample[key] - low) / (high - low) * 85).toFixed(1));
	});
	segments.push(segment);
	segments.forEach(function(points) {
		svg.appendChild(node('polyline', { points: points.join(' '), fill: 'none', stroke: '#35b8d3',
			'stroke-width': 2, 'stroke-linecap': 'round', 'stroke-linejoin': 'round' }));
	});
	svg.appendChild(node('text', { x: 38, y: 123, fill: 'currentColor', 'font-size': 10 }, '-' + Math.round(span / 1000) + ' ' + _('с')));
	svg.appendChild(node('text', { x: 352, y: 123, fill: 'currentColor', 'font-size': 10, 'text-anchor': 'end' }, _('Сейчас')));
	return E('div', {}, [ E('strong', {}, [ title + ' · ' + unit ]), svg ]);
}

function renderSnapshots(snapshots) {
	var labels = [ _('Замер'), _('Сота'), 'RSRP / RSCP', 'RSRQ / Ec/Io', 'SNR' ];
	return E('table', { 'class': 'table' }, [ E('tr', { 'class': 'tr table-titles' }, labels.map(function(label) {
		return E('th', { 'class': 'th', 'scope': 'col' }, [ label ]);
	})) ].concat(snapshots.map(function(sample) {
		return E('tr', { 'class': 'tr' }, [ sample.label + ' (' + sample.count + ')', sample.cell_label,
			measurement(sample.umts ? sample.rscp : sample.rsrp, 'dBm'), measurement(sample.umts ? sample.ecio : sample.rsrq, 'dB'), measurement(sample.snr, 'dB')
		].map(function(value, index) { return E('td', { 'class': 'td', 'data-title': labels[index] }, [ value ]); }));
	})));
}


return view.extend({
	load: function() {
		return Promise.resolve().then(callStatus).then(function(value) {
			return { status: requireStatus(value), completedAt: Date.now() };
		}).catch(function(error) {
			return { error: errorText(error) };
		});
	},

	render: function(initial) {
		var connectionPanel = connection.create();
		var content = E('div');
		var telemetryNotice = E('p', { 'role': 'status', 'style': 'opacity:.8' });
		var trafficContent = E('div', {}, [ _('Статистика загружается…') ]);
		var trafficNotice = E('p', { 'role': 'status' });
		var lastTraffic = null, renderedTraffic = null;
		var samples = [], snapshots = [], alignmentEnabled = false, normalInterval = 30000;
		try { snapshots = readSnapshots(window.localStorage); } catch (error) { /* Storage is optional. */ }
		var alignmentIntro = E('p', {}, [ _('Во время наведения измерения отображаются каждые 5 секунд. Графики и замеры помогают сравнить положения антенны.') ]);
		var alignmentContent = E('div', {}, [alignmentIntro]);
		var snapshotContent = E('div', {}, [ renderSnapshots(snapshots) ]);
		var alignmentNotice = E('p', { 'role': 'status' });
		var snapshotName = E('input', { 'type': 'text', 'maxlength': '60', 'placeholder': _('Название положения антенны'),
			'aria-label': _('Название замера'), 'style': 'max-width:360px;width:100%' });
		var saveSample = E('button', { 'type': 'button', 'class': 'btn', 'click': function() {
			var state = controller.state(), current = currentAlignment(state), last = samples[samples.length - 1];
			var saved = alignmentSnapshot(samples, snapshotName.value);
			if (!alignmentEnabled || !saved || !current || state.error || current.cell !== last.cell ||
				current.stamp !== last.stamp || current.generation !== last.generation)
				return;
			snapshots.push(saved); snapshots = snapshots.slice(-6);
			replaceContent(snapshotContent, renderSnapshots(snapshots));
			try {
				window.localStorage.setItem('vtmodem.antenna.samples.v1', JSON.stringify(snapshots));
				alignmentNotice.textContent = _('Замер сохранён в этом браузере.');
			}
			catch (error) { alignmentNotice.textContent = _('Замер сохранён до закрытия страницы.'); }
		} }, [ _('Сохранить замер') ]);
		var alignButton = E('button', { 'type': 'button', 'class': 'btn cbi-button-action', 'click': function() {
			alignmentEnabled = !alignmentEnabled;
			if (alignmentEnabled) {
				normalInterval = controller.state().interval;
				samples = [];
				setPeriod(5000);
				controller.refresh();
			}
			else setPeriod(normalInterval);
			alignButton.textContent = alignmentEnabled ? _('Завершить наведение') : _('Начать наведение');
			autoSelect.disabled = alignmentEnabled;
			showAlignment(controller.state());
		} }, [ _('Начать наведение') ]);
		function replaceContent(node, child) {
			while (node.firstChild) node.removeChild(node.firstChild);
			node.appendChild(child);
		}
		function confirmTime(event) {
			var button = event.currentTarget;
			button.disabled = true;
			return callConfirmTime(Math.floor(Date.now() / 1000)).then(function(result) {
				if (!result || result.ok !== true) throw new Error(_('Время роутера отличается от времени браузера. Проверьте часы в настройках системы.'));
				return trafficController.refresh();
			}).catch(function(error) {
				trafficNotice.className = 'alert-message warning';
				trafficNotice.textContent = errorText(error);
			}).then(function() { button.disabled = false; });
		}
		function currentAlignment(state) {
			return alignmentSample(state.status, typeof state.lastSuccess === 'number' ? (Date.now() - state.lastSuccess) / 1000 : Infinity);
		}
		function setPeriod(value) {
			controller.setInterval(value);
			trafficController.setInterval(value === 0 ? 0 : 5000);
			if (!value && lastTraffic) { replaceContent(trafficContent, renderTraffic(lastTraffic, null, confirmTime)); lastTraffic = null; }
		}
		function showAlignment(state) {
			if (!alignmentEnabled) {
				saveSample.disabled = true;
				if (alignmentContent.firstChild !== alignmentIntro) {
					samples = [];
					replaceContent(alignmentContent, alignmentIntro);
				}
				return;
			}
			var sample = !state.error && currentAlignment(state);
			if (sample) pushAlignment(samples, sample);
			else samples = [];
			saveSample.disabled = !sample || !alignmentSnapshot(samples, '');
			replaceContent(alignmentContent, E('div', {}, [
				E('p', {}, [ sample ? sample.label : _('Ожидание свежих измерений сигнала…') ]),
				sample && sample.umts ? grid([card('RSCP', measurement(sample.rscp, 'dBm')), card('Ec/Io', measurement(sample.ecio, 'dB'))]) : grid([ card('RSRP', measurement(sample && sample.rsrp, 'dBm')), card('RSRQ', measurement(sample && sample.rsrq, 'dB')),
					card('SNR', measurement(sample && sample.snr, 'dB')) ]),
				samples.length && samples[0].umts ? grid([ signalGraph(samples, 'rscp', 'RSCP', 'dBm'), signalGraph(samples, 'ecio', 'Ec/Io', 'dB') ]) : grid([ signalGraph(samples, 'rsrp', 'RSRP', 'dBm'), signalGraph(samples, 'rsrq', 'RSRQ', 'dB'),
					signalGraph(samples, 'snr', 'SNR', 'dB') ])
			]));
		}
		var message = E('div', { 'role': 'status', 'aria-live': 'polite',
			'style': 'margin:10px 0' });
		var updated = E('span', { 'style': 'opacity:.8' });
		var refreshButton = E('button', { 'class': 'btn cbi-button-action',
			'type': 'button', 'click': function() {
				return Promise.all([ controller.refresh(), trafficController.refresh() ]).then(function(results) { return results[0]; });
			} }, [ _('Обновить') ]);
		var autoSelect = E('select', { 'style': 'width:auto', 'aria-label': _('Автообновление'),
			'change': function(event) { setPeriod(Number(event.target.value)); } }, [
			E('option', { 'value': '0' }, [ _('Выключено') ]),
			E('option', { 'value': '5000' }, [ _('5 с') ]),
			E('option', { 'value': '10000' }, [ _('10 с') ]),
			E('option', { 'value': '30000', 'selected': 'selected' }, [ _('30 с') ]),
			E('option', { 'value': '60000' }, [ _('60 с') ])
		]);
		var root = E('div', { 'class': 'vtmodem-status' }, [
			dashboardStyles(),
			E('div', { 'class': 'vt-tools' }, [
				E('a', { href:'#vt-session' }, [ _('Соединение') ]),
				E('a', { href:'#vt-traffic' }, [ _('Трафик') ]),
				E('a', { href:'#vt-align' }, [ _('Антенна') ]),
				E('a', { href:'#vt-device' }, [ _('Модем') ])
			]),
			E('div', { 'class':'vt-tools' }, [
				E('label', {}, [ _('Автообновление'), ' ', autoSelect ]), refreshButton, updated
			]), message, telemetryNotice, content,
			E('div', { id:'vt-session', style:'scroll-margin:5rem' }, [connectionPanel.node]),
			E('div', { 'id':'vt-traffic', 'class': 'cbi-section' }, [ E('h3', {}, [ _('Трафик модема') ]), trafficNotice, trafficContent ]),
			E('div', { 'id':'vt-align', 'class': 'cbi-section' }, [ E('h3', {}, [ _('Наведение антенны') ]), alignButton, alignmentContent,
				E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:10px;align-items:center' }, [ snapshotName, saveSample ]),
				alignmentNotice, snapshotContent,
				E('p', { 'style': 'opacity:.75' }, [ _('Замер — медиана до 6 последних измерений одной соты. При смене соты или паузе линия графика прерывается. Сохранённые замеры остаются в этом браузере.') ])
			])
		]);
		var renderedStatus;

		function showState(state) {
			connectionPanel.update(state.status);
			refreshButton.disabled = state.busy;
			refreshButton.textContent = state.busy ? _('Обновление…') : _('Обновить');
			autoSelect.value = String(state.interval);
			updated.textContent = state.lastSuccess === null || state.lastSuccess === undefined
				? _('Успешных обновлений пока нет')
				: _('Обновлено в ') + new Date(state.lastSuccess).toLocaleTimeString();
			message.className = state.error ? 'alert-message warning' : '';
			message.textContent = state.error
				? _('Не удалось обновить данные. ') + (state.status
					? _('Показаны последние полученные значения. ') : '') + state.error : '';
			telemetryNotice.textContent = telemetryMessage(state.status);
			showAlignment(state);
			if (renderedStatus !== state.status) {
				while (content.firstChild)
					content.removeChild(content.firstChild);
				content.appendChild(state.status ? renderStatus(state.status, function() { controller.refresh(); })
					: E('p', {}, [ _('Данные модема пока не получены.') ]));
				renderedStatus = state.status;
			}
		}

		var controller = createRefreshController({
			initial: initial,
			query: callStatus,
			now: function() { return Date.now(); },
			setTimer: function(fn, delay) { return window.setTimeout(fn, delay); },
			clearTimer: function(id) { window.clearTimeout(id); },
			isHidden: function() { return document.hidden; },
			onState: showState
		});
		var trafficController = createRefreshController({
			query: function() {
				return callTraffic().then(function(value) {
					if (!value || typeof value !== 'object' || Array.isArray(value) || typeof value.ok !== 'boolean')
						throw new Error(_('Получен некорректный ответ счётчика трафика.'));
					return { present: true, traffic: value };
				});
			},
			now: function() { return Date.now(); },
			setTimer: function(fn, delay) { return window.setTimeout(fn, delay); },
			clearTimer: function(id) { window.clearTimeout(id); },
			isHidden: function() { return document.hidden; },
			onState: function(state) {
				trafficNotice.className = state.error ? 'alert-message warning' : '';
				trafficNotice.textContent = state.error ? _('Не удалось обновить счётчик. Показаны предыдущие значения; текущая скорость недоступна.') : '';
				if (state.error && lastTraffic) {
					replaceContent(trafficContent, renderTraffic(lastTraffic, null, confirmTime));
					lastTraffic = null;
				}
				if (state.status && state.status !== renderedTraffic) {
					var data = state.status.traffic;
					replaceContent(trafficContent, renderTraffic(data, trafficRate(lastTraffic, data), confirmTime));
					lastTraffic = data; renderedTraffic = state.status;
				}
			}
		});
		trafficController.setInterval(5000);
		showState(controller.state());
		// One page lifecycle suspends both independent request streams.
		var combined = {};
		[ 'start', 'stop', 'suspend', 'resume', 'visibilityChanged' ].forEach(function(method) {
			combined[method] = function() {
				controller[method](); trafficController[method]();
				if (connectionPanel[method]) connectionPanel[method]();
			};
		});
		bindRefreshLifecycle(root, combined, document, window, MutationObserver);
		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
