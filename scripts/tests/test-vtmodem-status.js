'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname,
	'../../package/vtmodem/files/www/luci-static/resources/view/vtmodem/status.js'), 'utf8');
const pureSource = source.slice(0, source.lastIndexOf('\nreturn view.extend(')) + '\nreturn { render: renderStatus };';

function element(tag, attrs, children) {
	return Array.isArray(tag)
		? { tag: null, attrs: {}, children: attrs || [] }
		: { tag, attrs: attrs || {}, children: children || [] };
}

const page = new Function('view', 'rpc', 'ui', '_', 'E', pureSource)(
	{ extend: value => value },
	{ declare: () => () => Promise.resolve({}) },
	{ createHandlerFn: () => () => {} },
	value => value,
	element
);

function text(node) {
	if (node === null || node === undefined)
		return '';
	return typeof node === 'object' ? node.children.map(text).join('') : String(node);
}

function section(root, title) {
	return root.children.find(node => node && node.attrs &&
		node.attrs.class === 'cbi-section' && text(node.children[0]) === title).children[title === 'Обзор' ? 2 : 1];
}

function values(root, title) {
	return Object.fromEntries(section(root, title).children.map(node =>
		[ text(node.children[0]), text(node.children[1]) ]));
}

function signalNote(root, label) {
	const card = section(root, 'Сигнал').children.find(node => text(node.children[0]) === label);
	return text(card.children[2]);
}

function carrierRows(root) {
	const radioSection = root.children.find(node => node && node.attrs &&
		node.attrs.class === 'cbi-section' && text(node.children[0]) === 'Радиосеть и сота');
	const carriers = radioSection.children[2];
	if (!carriers || carriers.tag !== 'div')
		return [];
	return carriers.children[0].children.slice(1).map(row => row.children.map(text));
}

function render(overrides) {
	return page.render(Object.assign({
		present: true,
		type: 't99w175',
		csq: '21,99',
		cesq: '99,99,255,255,15,45'
	}, overrides));
}

const measured = render({
	qmi_signal: { rssi_dbm: -71, rsrp_dbm: -107, rsrq_db: -16, snr_db: 3 },
	qmi_radio: { band: 3, earfcn: 1275, bandwidth_mhz: 15 }
});
assert.deepEqual(values(measured, 'Сигнал'), {
	RSSI: '-71 dBm', RSRP: '-107 dBm', RSRQ: '-16 dB', SNR: '3 dB', 'Температура': '-'
});
const radio = values(measured, 'Радиосеть и сота');
assert.equal(radio['Диапазон LTE'], 'B3');
assert.equal(radio.EARFCN, '1275');
assert.equal(radio['Ширина канала'], '15 MHz');
assert.equal(radio['Агрегация LTE'], 'Нет данных');
assert.deepEqual(carrierRows(measured), []);

const carriers = render({
	qmi_signal: { rssi_dbm: -72, rsrp_dbm: -107, rsrq_db: -17, snr_db: 4.4000000000000004 },
	t99_temperature: { tsens_c: 29, pa_c: 30, skin_c: 28 },
	t99_ca: [
		{ role: 'pcc', band: 3, bandwidth_mhz: 15 },
		{ role: 'scc1', band: 1, bandwidth_mhz: 10 }
	],
	t99_radio: {
		cell_id: 118667785, tac: 1446, tx_power_dbm: 12,
		antenna_rsrp_dbm: [ -106.6, -110.8, null, null ],
		cells: [
			{ role: 'primary', band: 3, bandwidth_mhz: 15, earfcn: 1275, pci: 213,
				rsrp_dbm: -106.7, rsrq_db: -16.5, rssi_dbm: -69.9, snr_db: 2.4 },
			{ role: 'secondary', band: 1, bandwidth_mhz: 10, earfcn: 550, pci: 224,
				rsrp_dbm: -111.6, rsrq_db: -17.3, rssi_dbm: -75.2, snr_db: 12.4 }
		]
	}
});
assert.equal(values(carriers, 'Сигнал').SNR, '4.4 dB');
assert.equal(values(carriers, 'Сигнал').RSRP, '-107 dBm');
assert.equal(values(carriers, 'Сигнал')['Температура'], '29 °C');
assert.equal(signalNote(carriers, 'Температура'), 'TSENS; PA: 30 °C; Корпус: 28 °C');
assert.equal(values(carriers, 'Радиосеть и сота')['Агрегация LTE'], 'Активация не подтверждена');
assert.equal(values(carriers, 'Радиосеть и сота')['Список несущих · AT^CA_INFO?'], 'PCC B3 / 15 MHz · SCC1 B1 / 10 MHz');
assert.equal(values(carriers, 'Радиосеть и сота')['Идентификатор соты'], '118667785');
assert.equal(values(carriers, 'Радиосеть и сота').TAC, '1446');
assert.equal(values(carriers, 'Радиосеть и сота')['Мощность передачи'], '12 dBm');
assert.equal(values(carriers, 'Радиосеть и сота')['RSRP по антеннам'],
	'RX1: -106.6 dBm; RX2: -110.8 dBm; RX3: -; RX4: -');
assert.deepEqual(carrierRows(carriers), [
	[ 'Основная', 'B3', '15 MHz', '1275', '213', '-106.7 dBm', '-16.5 dB', '-69.9 dBm', '2.4 dB' ],
	[ 'Дополнительная 1', 'B1', '10 MHz', '550', '224', '-111.6 dBm', '-17.3 dB', '-75.2 dBm', '12.4 dB' ]
]);

const partialCarriers = render({
	temperature: '42',
	t99_temperature: { tsens_c: null, pa_c: 0, skin_c: 28.5 },
	t99_ca: null,
	t99_radio: { tx_power_dbm: 0, cells: [
		{ role: 'primary', band: 3, bandwidth_mhz: 1.4, earfcn: 0, pci: 0,
			rsrp_dbm: null, rsrq_db: 0, rssi_dbm: NaN, snr_db: Infinity }
	] }
});
assert.equal(values(partialCarriers, 'Сигнал')['Температура'], '-');
assert.equal(signalNote(partialCarriers, 'Температура'), 'TSENS; PA: 0 °C; Корпус: 28.5 °C');
assert.equal(values(partialCarriers, 'Радиосеть и сота')['Агрегация LTE'], 'Нет данных');
assert.equal(values(partialCarriers, 'Радиосеть и сота')['Идентификатор соты'], '-');
assert.equal(values(partialCarriers, 'Радиосеть и сота')['Мощность передачи'], '0 dBm');
assert.deepEqual(carrierRows(partialCarriers), [
	[ 'Основная', 'B3', '1.4 MHz', '0', '0', '-', '0 dB', '-', '-' ]
]);

const unavailable = render({ t99_temperature: null, t99_ca: null, t99_radio: null });
assert.equal(values(unavailable, 'Сигнал')['Температура'], '-');
assert.equal(values(unavailable, 'Радиосеть и сота')['Агрегация LTE'], 'Нет данных');
assert.deepEqual(carrierRows(unavailable), []);
assert.match(text(unavailable), /Измерения несущих недоступны/);

const partial = render({
	qmi_signal: { rssi_dbm: -70.5, rsrp_dbm: null, rsrq_db: 0, snr_db: 0 },
	qmi_radio: { band: null, earfcn: 0, bandwidth_mhz: 1.4 }
});
assert.deepEqual(values(partial, 'Сигнал'), {
	RSSI: '-70.5 dBm', RSRP: '-95 dBm', RSRQ: '0 dB', SNR: '0 dB', 'Температура': '-'
});
assert.equal(values(partial, 'Радиосеть и сота')['Диапазон LTE'], '-');
assert.equal(values(partial, 'Радиосеть и сота').EARFCN, '0');
assert.equal(values(partial, 'Радиосеть и сота')['Ширина канала'], '1.4 MHz');

for (const missing of [ {}, { qmi_signal: null, qmi_radio: null }, {
	qmi_signal: { rssi_dbm: '0', rsrp_dbm: Infinity, rsrq_db: NaN, snr_db: null },
	qmi_radio: { band: NaN, earfcn: '1275', bandwidth_mhz: Infinity }
} ]) {
	const fallback = render(missing);
	assert.deepEqual(values(fallback, 'Сигнал'), {
		RSSI: '-71 dBm', RSRP: '-95 dBm', RSRQ: '-12 dB', SNR: '-', 'Температура': '-'
	});
	assert.equal(values(fallback, 'Радиосеть и сота')['Диапазон LTE'], '-');
	assert.equal(values(fallback, 'Радиосеть и сота').EARFCN, '-');
	assert.equal(values(fallback, 'Радиосеть и сота')['Ширина канала'], '-');
}

const connectedSession = {
	up: true, pending: false, available: true, interface: 'wwan0',
	ipv4: [ { address: '10.169.86.163', mask: 29 } ], dns: [ '85.249.22.248' ]
};
const connected = render({
	attached: '0', data_channel: 'old AT value', dns: [ 'stale DNS profile' ],
	iccid: '8901234567890123456',
	t99_session: connectedSession,
	t99_link: { raw_ip: true, mac: null }
});
assert.equal(values(connected, 'Обзор')['Передача данных'], 'Интерфейс активен');
assert.equal(values(connected, 'Радиосеть и сота')['Канал данных'], 'Интерфейс активен (QMI / wwan0)');
assert.equal(values(connected, 'Радиосеть и сота')['Адрес IPv4'], '10.169.86.163/29');
assert.equal(values(connected, 'Сведения о модеме')['Серверы DNS'], '85.249.22.248');
assert.equal(values(connected, 'Сведения о модеме')['MAC интерфейса данных'], 'Не применяется (Raw IP)');
assert.equal(values(connected, 'Сведения о модеме').ICCID, '8901234567890123456');
assert.equal(Object.hasOwn(values(connected, 'Сведения о модеме'), 'Профили DNS'), false);
assert.doesNotMatch(text(connected), /stale DNS profile|old AT value/);

// A netifd address and a positive AT indication cannot prove packet service.
const activeSource = { stale:false, age_seconds:3 };
const failedNAS = { rat:'none', PS:'detached', Forbidden:'yes', 'Registration state':'registration-denied' };
const clash = { serving:failedNAS, registration:'0,1', t99_session:connectedSession,
	telemetry:{ stale:false, sources:{ serving:activeSource, t99_session:activeSource } } };
const deniedPage = render(clash);
assert.equal(values(deniedPage, 'Обзор')['Сеть'], 'Регистрация отклонена');
assert.equal(values(deniedPage, 'Обзор')['Передача данных'], 'Недоступна');
assert.equal(values(deniedPage, 'Радиосеть и сота')['Канал данных'], 'Интерфейс активен (QMI / wwan0)');
assert.equal(values(deniedPage, 'Радиосеть и сота')['Адрес IPv4'], '10.169.86.163/29');
assert.match(text(deniedPage), /Интерфейс modem активен, но передача данных/);
assert.doesNotMatch(text(deniedPage), /Подключено|SIM заблокирована/);
for (const serving of [ { Forbidden:'yes' }, { rat:'none' }, { Status:'power-save' }, { Status:'no-service' },
	{ 'Registration state':'registered', rat:'lte', PS:'detached' } ])
	assert.equal(values(render({ ...clash, serving }), 'Обзор')['Передача данных'], 'Недоступна');
for (const telemetry of [
	{}, { ...clash.telemetry, stale:true }, { ...clash.telemetry, busy:true },
	...['serving', 't99_session'].flatMap(key => [ { stale:true }, { error:'timeout' },
		{ age_seconds:key === 'serving' ? 21 : 16 }, { age_seconds:null } ].map(change => ({
			stale:false, sources:{ ...clash.telemetry.sources, [key]:{ ...activeSource, ...change } }
		})))
]) assert.doesNotMatch(text(render({ ...clash, telemetry })), /Интерфейс modem активен, но/);
for (const changes of [ { t99_session:{up:false, pending:true} }, { type:'dell-dw5821e' },
	{ serving:{ rat:'lte', 'Registration state':'registered', PS:'attached' } } ])
	assert.doesNotMatch(text(render({ ...clash, ...changes })), /Интерфейс modem активен, но/);

for (const [ state, expected ] of [
	[ { up: false, pending: false, available: true }, 'Отключено' ],
	[ { up: false, pending: true, available: true }, 'Подключение' ],
	[ { up: false, pending: true, available: false }, 'Недоступно' ],
	[ { up: false, pending: null, available: null }, 'Отключено' ],
	[ null, 'Неизвестно' ],
	[ {}, 'Неизвестно' ],
	[ { up: 'true', pending: 'true', available: 'false' }, 'Неизвестно' ]
]) {
	const statePage = render({ attached: '1', data_channel: '1,AT channel', t99_session: state });
	assert.equal(values(statePage, 'Обзор')['Передача данных'], expected);
	assert.equal(values(statePage, 'Радиосеть и сота')['Канал данных'], expected);
}

for (const malformed of [ null, false, 42, 'invalid', [], [ connectedSession ], {
	up: null, pending: null, available: null, interface: { name: 'wwan0' },
	ipv4: [ null, false, 'bad', [], { address: '10.0.0.1', mask: '24' },
		{ address: '999.0.0.1', mask: 24 }, { address: '10.0.0.1', mask: 33 },
		{ address: '10.0.0.1', mask: 1.5 }, { address: 'bad', mask: 24 } ],
	dns: [ null, false, {}, [], '' ]
} ]) {
	const malformedPage = render({
		attached: '1', data_interface: 'wwan0', dns: [ 'stale DNS profile' ],
		data_mac: '00:11:22:33:44:55', t99_session: malformed, t99_link: malformed
	});
	assert.equal(values(malformedPage, 'Обзор')['Передача данных'], 'Неизвестно');
	assert.equal(values(malformedPage, 'Радиосеть и сота')['Канал данных'], 'Неизвестно');
	assert.equal(values(malformedPage, 'Радиосеть и сота')['Адрес IPv4'], '-');
	assert.equal(values(malformedPage, 'Сведения о модеме')['Серверы DNS'], '-');
	assert.equal(values(malformedPage, 'Сведения о модеме')['MAC интерфейса данных'], '-');
	assert.doesNotMatch(text(malformedPage), /\[object Object\]|stale DNS profile|Packet attachedwwan0/);
}

for (const [ link, expected ] of [
	[ { raw_ip: false, mac: '02:85:2f:d9:04:8e' }, '02:85:2f:d9:04:8e' ],
	[ { raw_ip: null, mac: '02:85:2F:D9:04:8E' }, '02:85:2F:D9:04:8E' ],
	[ { raw_ip: true, mac: '02:85:2f:d9:04:8e' }, 'Не применяется (Raw IP)' ],
	[ { raw_ip: 'true', mac: null }, '-' ],
	[ { raw_ip: false, mac: 'invalid' }, '-' ],
	[ { raw_ip: false, mac: [] }, '-' ],
	[ { raw_ip: false, mac: null }, '-' ]
]) {
	assert.equal(values(render({ t99_link: link }), 'Сведения о модеме')['MAC интерфейса данных'], expected);
}

const partialSession = render({ t99_session: {
	up: true, interface: 'invalid interface',
	ipv4: [ { address: '0.0.0.0', mask: 0 } ], dns: [ '2001:db8::53', null, '85.249.22.248' ]
} });
assert.equal(values(partialSession, 'Радиосеть и сота')['Канал данных'], 'Интерфейс активен (QMI)');
assert.equal(values(partialSession, 'Радиосеть и сота')['Адрес IPv4'], '0.0.0.0/0');
assert.equal(values(partialSession, 'Сведения о модеме')['Серверы DNS'], '2001:db8::5385.249.22.248');

const l860 = render({
	type: 'fibocom-l860',
	csq: '15,99',
	cesq: '99,99,255,255,20,60',
	temperature: '42.3',
	ca_state: 'existing AT result',
	qmi_signal: { rssi_dbm: -1, rsrp_dbm: -2, rsrq_db: -3, snr_db: 4 },
	qmi_radio: { band: 3, earfcn: 1275, bandwidth_mhz: 15 },
	t99_temperature: { tsens_c: 29, pa_c: 30, skin_c: 28 },
	t99_ca: [ { role: 'pcc', band: 3, bandwidth_mhz: 15 } ],
	t99_radio: { cells: [ { role: 'primary', band: 3, bandwidth_mhz: 15 } ] },
	attached: '1', data_channel: '1,existing AT channel', data_interface: 'wwan1',
	data_mac: '00:11:22:33:44:55', dns: [ 'existing DNS profile' ],
	t99_session: { up: false, pending: true, available: false, dns: [ 'wrong DNS' ] },
	t99_link: { raw_ip: true, mac: null }
});
assert.deepEqual(values(l860, 'Сигнал'), {
	RSSI: '-83 dBm', RSRP: '-80 dBm', RSRQ: '-9.5 dB', 'Температура': '42 °C'
});
assert.equal(values(l860, 'Радиосеть и сота')['Агрегация LTE'], 'existing AT result');
assert.equal(Object.hasOwn(values(l860, 'Радиосеть и сота'), 'Диапазон LTE'), false);
assert.equal(Object.hasOwn(values(l860, 'Радиосеть и сота'), 'EARFCN'), false);
assert.equal(Object.hasOwn(values(l860, 'Радиосеть и сота'), 'Ширина канала'), false);
assert.deepEqual(carrierRows(l860), []);
assert.equal(signalNote(l860, 'Температура'), '');
assert.equal(values(l860, 'Обзор')['Передача данных'], 'Канал данных готов');
assert.equal(values(l860, 'Радиосеть и сота')['Канал данных'], '1,existing AT channel');
assert.equal(Object.hasOwn(values(l860, 'Радиосеть и сота'), 'Адрес IPv4'), false);
assert.equal(values(l860, 'Сведения о модеме')['MAC интерфейса данных'], '00:11:22:33:44:55');
assert.equal(values(l860, 'Сведения о модеме')['Профили DNS'], 'existing DNS profile');
assert.equal(Object.hasOwn(values(l860, 'Сведения о модеме'), 'Серверы DNS'), false);

// The T2 SIM service label is a known exception to whole-phrase de-duplication.
for (const [ raw, expected ] of [
	[ 't2 t2 Black', 't2 Black' ],
	[ 'T2 Black', 'T2 Black' ],
	[ 'Example Example Black', 'Example Example Black' ],
	[ 'beeline beeline', 'beeline' ],
	[ 'Test Mobile Test Mobile', 'Test Mobile' ],
	[ 'beeline Beeline', 'beeline Beeline' ],
	[ 'Test Mobile', 'Test Mobile' ],
	[ 'beeline  beeline', 'beeline  beeline' ],
	[ 'beeline beeline beeline', 'beeline beeline beeline' ]
]) {
	assert.equal(values(render({ operator: '0,0,"' + raw + '"' }), 'Обзор')['Оператор'], expected);
}
assert.equal(values(render({ sim_state: 'READY' }), 'Обзор').SIM, 'Готова');
assert.equal(values(render({ sim_state: 'SIM PIN' }), 'Обзор').SIM, 'Требуется PIN');
for (const [ raw, expected ] of [ [ 0, 'Не зарегистрирован' ], [ '0', 'Не зарегистрирован' ],
	[ 1, 'Зарегистрирован' ], [ '1', 'Зарегистрирован' ], [ null, '-' ], [ 'unexpected', 'unexpected' ] ]) {
	assert.equal(values(render({ attached: raw }), 'Радиосеть и сота')['Регистрация в пакетной сети'], expected);
}

console.log('VT Modem status fixtures passed: QMI rounding, T99 radio/session/link details, partial and malformed data, L860.');

const umtsFixture = {
	imsi: '250990000000000', registration: '0,0', registration_ps: '0,2',
	serving: { rat: 'umts', MCC: '250', MNC: '20', Status: 'limited', PS: 'detached', 'Registration state': 'not-registered-searching' },
	location: { rat: 'umts', id: 621800, area: 3280, channel: 10587, code: 233, RSCP: -113, ECIO: -12,
		neighbors: [{ rat: 'lte', channel: 1591, code: 206, RSRP: -129, RSRQ: -15 }] },
	qmi_signal: { rssi_dbm: -101, rscp_dbm: -114 }, qmi_radio: { wcdma: '2100' }
};
const threeG = render(umtsFixture);
assert.equal(values(threeG, 'Обзор')['Сеть'], 'Поиск сети');
assert.equal(values(threeG, 'Радиосеть и сота')['Идентификатор соты'], '621800');
for (const field of ['25099','25020','10587','233','3280','-113 dBm','-12 dB','1591','206','-129 dBm'])
	assert.ok(text(threeG).includes(field), field);
const expired = render({ ...umtsFixture, telemetry: { sources: {
	location: { stale: true }, qmi_signal: { error: 'query_failed' }
} } });
assert.doesNotMatch(text(expired), /621800|-113 dBm|-101 dBm|1591/);

const tele2 = {
	serving: { rat: 'lte', MCC: '250', MNC: '20', 'Registration state': 'registered' },
	location: { rat: 'lte', channel: 1275, code: 213 },
	telemetry: { sources: { qmi_radio: { age_seconds: 4, updated_at: 1700000000 } } },
	qmi_radio: { band: 3, earfcn: 1275, pci: 213, bandwidth_mhz: 15,
		secondary: [{ band: 20, state: 'activated' }, { band: 7, state: 'deactivated' }] },
	t99_ca: [{ role: 'pcc', band: 3, bandwidth_mhz: 15 }, { role: 'scc1', band: 20, bandwidth_mhz: 10 }]
};
function lte(overrides) {
	return values(render({ ...tele2, ...overrides }), 'Радиосеть и сота');
}
assert.match(lte()['Агрегация LTE'], /^Активна при замере · B3 \+ B20 · QMI · /);
assert.match(lte()['Дополнительные несущие · QMI'], /B20 — активна · B7 — настроена, неактивна/);
for (const secondary of [[], [{ band: 20, state: 'deactivated' }], [{ band: 20, state: 'deconfigured' }]]) {
	const result = lte({ qmi_radio: { ...tele2.qmi_radio, secondary } });
	assert.match(result['Агрегация LTE'], /^Неактивна при замере/);
	assert.match(result['Список несущих · AT^CA_INFO?'], /SCC1 B20/);
}
for (const change of [
	{ location: { rat: 'lte', channel: 1275, code: 215 } },
	{ t99_radio: { cells: [{ role: 'primary', band: 20, earfcn: 6350, pci: 213 }] } },
	{ serving: { rat: 'lte', 'Registration state': 'not-registered-searching' } },
	{ telemetry: { stale: true, sources: tele2.telemetry.sources } },
	{ telemetry: { sources: { qmi_radio: { age_seconds: 1, error: 'query_failed' } } } },
	{ telemetry: { sources: { qmi_radio: { age_seconds: 41 } } } },
	{ telemetry: null }
]) assert.doesNotMatch(lte(change)['Агрегация LTE'], /B3 \+ B20/);
assert.equal(lte({ telemetry: { sources: { t99_ca: { age_seconds: 41 } } } })['Список несущих · AT^CA_INFO?'], '-');
assert.equal(lte({ qmi_radio:{ ...tele2.qmi_radio, secondary:null },
	location:{rat:'lte', channel:6350, code:215} })['Диапазон LTE'], '-');

// Use a Beeline SIM on a visited T2 PLMN. The map receives only the serving identity.
const sample = { age_seconds: 3, updated_at: 1700000000, stale: false };
const fallbackDebug = {
	...tele2, cesq:'', generation:'1-1:5',
	qmi_signal:{ rsrp_dbm:-90, rssi_dbm:-58, snr_db:9 },
	t99_radio:{ cell_id:118667785, tac:1446, cells:[
		{ role:'secondary', band:20, rsrp_dbm:-79 },
		{ role:'primary', band:3, earfcn:1275, pci:213, rsrp_dbm:-109.4, rsrq_db:-11, snr_db:0 }
	] },
	telemetry:{ stale:false, sources:{ serving:sample, location:sample, t99_radio:sample,
		qmi_radio:sample, qmi_signal:{ ...sample, error:'timeout' } } }
};
const debugPage = render(fallbackDebug);
assert.deepEqual(values(debugPage, 'Сигнал'), {
	RSSI:'-', RSRP:'-109.4 dBm', RSRQ:'-11 dB', SNR:'0 dB', 'Температура':'-'
});
assert.match(text(debugPage), /основной несущей по AT\^DEBUG\?/);
assert.doesNotMatch(text(debugPage), /Восстановить NAS|Найти сети/);
const admin = new Function('rpc', '_', 'E', 'L', pureSource)(
	{ declare: () => () => {} }, x => x, element, { hasViewPermission: () => true });
assert.match(text(admin.render({...fallbackDebug, present:true, type:'t99w175'})), /Восстановить NAS/);
for (const change of [
	{ location:{ ...tele2.location, code:215 } },
	{ location:{ ...tele2.location, id:118667786 } },
	{ serving:{ ...tele2.serving, area:100 } }
]) {
	const switching = render({...fallbackDebug, ...change});
	assert.equal(values(switching, 'Сигнал').RSRP, '-');
	assert.equal(values(switching, 'Радиосеть и сота')['Диапазон LTE'], '-');
	assert.match(values(switching, 'Радиосеть и сота')['Агрегация LTE'], /Сота изменилась/);
	assert.deepEqual(carrierRows(switching), []);
}
assert.equal(values(render({ ...fallbackDebug, telemetry:{ sources:{...fallbackDebug.telemetry.sources,
	t99_radio:{...sample, stale:true}} } }), 'Сигнал').RSRP, '-');
for (const type of ['t99w175','dell-dw5821e','fibocom-l860'])
	assert.equal(values(render({ type, telemetry:{ stale:true } }), 'Сигнал').RSRP, '-');
const malformedCa = lte({ qmi_radio:{...tele2.qmi_radio, secondary:[null]}, t99_ca:[null],
	t99_radio:{cells:[null]}, location:{neighbors:{}}, diagnostic:{action:'scan', networks:[null]}, generation:'1-1:4' });
assert.equal(malformedCa['Агрегация LTE'], 'Нет данных');
console.log('VT_MODEM_STATUS_DEBUG_FALLBACK_OK');
const registered = {
	...tele2, present: true, type: 't99w175', imsi: '250990000000000',
	telemetry: { stale: false, sources: { serving: sample, location: sample, t99_radio: sample } },
	location: { ...tele2.location, id: 118667785, area: 1446, MCC: '250', MNC: '20',
		neighbors: [{ id: 300, code: 215, channel: 1275, MCC: '250', MNC: '99' }] },
	t99_radio: { cell_id: 118667785, tac: 1446, MCC: '250', MNC: '20', cells: [
		{ role:'secondary', band:20, earfcn:6350, pci:230 },
		{ role:'primary', band:3, earfcn:1275, pci:213 }
	] }
};
function findNode(node, tag) {
	if (!node || !node.children) return;
	if (node.tag === tag) return node;
	for (const c of node.children) { const result = findNode(c, tag); if (result) return result; }
}
const url4g = 'https://4cells.ru/?plmn=250020&tech=3&num=463546';
const url3g = 'https://4cells.ru/?plmn=250020&tech=2&num=31976&lac=3280';
const three = { ...registered, ...umtsFixture, serving: { ...registered.serving, rat: 'umts' } };
let cachedStatus = registered, modal, calls = 0;
const stationPage = new Function('rpc', 'ui', '_', 'E', pureSource)(
	{ declare: ({method}) => async () => { assert.equal(method, 'status'); calls++; return cachedStatus; } },
	{ showModal: (title, items) => { modal = element('dialog', {}, items); } }, x => x, element
);
async function testStation() {
	const button = findNode(stationPage.render(registered), 'button');
	assert.equal(text(button), 'Базовая станцияeNB 463546');
	assert.equal(calls, 0);
	const direct = findNode(stationPage.render(registered), 'a');
	assert.match(text(direct), /БС на карте.*4Cells/);
	assert.equal(direct.attrs.href, url4g);
	assert.equal(direct.attrs.rel, 'noopener noreferrer');
	assert.equal(direct.attrs.referrerpolicy, 'no-referrer');
	assert.equal(findNode(stationPage.render(three), 'a').attrs.href, url3g);
	const lost = stationPage.render({ ...registered, serving: umtsFixture.serving });
	assert.match(text(lost), /БС на карте.*Идёт поиск сети/);
	assert.ok(!findNode(lost, 'a'));
	assert.match(text(stationPage.render({ present:false })), /БС на карте/);
	const now = Date.now;
	try {
		let expired = false;
		Date.now = () => now() + 60000;
		cachedStatus = three;
		await direct.attrs.click({ preventDefault: () => { expired = true; } });
		assert.ok(expired);
		assert.equal(findNode(modal, 'a').attrs.href, url3g);
	} finally { Date.now = now; }
	async function open(overrides) {
		cachedStatus = { ...registered, ...overrides };
		modal = null;
		await button.attrs.click({ currentTarget: button });
		assert.ok(modal);
		assert.equal(button.disabled, false);
		return findNode(modal, 'a')?.attrs;
	}
	const map = await open({});
	assert.equal(map.href, url4g);
	assert.equal(map.target, '_blank');
	assert.equal(map.rel, 'noopener noreferrer');
	for (const field of ['T2 · 25020', 'B3', '463546', 'Локальный ID соты9', 'PCI213', 'EARFCN1275', 'TAC1446', '118667785'])
		assert.ok(text(modal).includes(field), field);
	assert.doesNotMatch(text(modal), /25099|6350|B20/);
	assert.equal((await open({location: null})).href, url4g);
	assert.equal((await open({t99_radio: null})).href, url4g);
	const nas = { ...registered.serving, id:118667785, area:1446 };
	for (const source of [{ location:null, serving:nas }, { location:registered.location }]) {
		const rows = lte({ ...registered, t99_radio:null, ...source });
		assert.equal(rows['Идентификатор соты'], '118667785');
		assert.equal(rows.TAC, '1446');
	}
	const expiredNAS = lte({ ...registered, serving:nas, t99_radio:null, location:null,
		telemetry:{ stale:false, sources:{ serving:{ ...sample, age_seconds:30 } } } });
	assert.equal(expiredNAS['Идентификатор соты'], '-');
	assert.equal(expiredNAS.TAC, '-');
	assert.equal((await open({serving:nas, location:null, t99_radio:null})).href, url4g);
	assert.equal(await open({serving:{...nas, id:118667786}}), undefined);
	const at = {serving:null, location:null, registration:'2,5', telemetry:{stale:false,
		sources:{registration:sample, t99_radio:sample}}};
	assert.equal((await open(at)).href, url4g);
	assert.equal(await open({...at, registration:'2,2'}), undefined);
	assert.equal(await open({...at, serving:umtsFixture.serving, telemetry:{stale:false,
		sources:{...at.telemetry.sources, serving:sample}}}), undefined);
	assert.equal(await open({...at, telemetry:{stale:false,
		sources:{...at.telemetry.sources, registration:{...sample, age_seconds:36}}}}), undefined);
	assert.equal(await open({...at, t99_radio:{cells:[{role:'secondary', band:20}]}}), undefined);
	assert.equal((await open({...three, location:null,
		serving:{...three.serving, id:621800, area:3280}})).href, url3g);
	assert.equal((await open(three)).href, url3g);
	assert.equal((await open({ ...three, location: { ...three.location, short_id:31976, id:null } })).href, url3g);
	assert.equal((await open({ ...three, serving: { ...three.serving, MNC:'01' } })).href, url3g.replace('250020', '250001'));
	for (const change of [
		{ present:false }, { type:'unknown' }, { serving:umtsFixture.serving }, { serving:null },
		{ serving: { ...registered.serving, MNC:'20&num=5' } },
		{ serving: { ...registered.serving, MNC:'99' } },
		{ location: { ...registered.location, id:118667786 } },
		{ location: { ...registered.location, code:215 } },
		{ location: { ...registered.location, rat:'umts' } },
		{ location: { ...registered.location, area:2567 } },
		{ location: { ...registered.location, id:0x10000000 }, t99_radio:null },
		{ location: { ...registered.location, id:null }, t99_radio:null },
		{ telemetry: { ...registered.telemetry, stale:true } },
		{ telemetry: { stale:false, sources:{ serving:sample, location:{...sample, stale:true} } } },
		{ telemetry: { stale:false, sources:{ serving:{...sample, age_seconds:21}, location:sample } } },
		{ telemetry: { stale:false, sources:{ serving:sample, t99_radio:{...sample, error:'timeout'} } } },
		{ ...three, location: { ...three.location, area:null } },
		{ ...three, location: { ...three.location, short_id:123 } }
	]) assert.equal(await open(change), undefined);
	console.log('VT Modem serving cell fixtures passed: LTE, UMTS, roaming, handover, stale samples, map privacy.');
}
testStation().catch(e => { console.error(e); process.exitCode = 1; });
