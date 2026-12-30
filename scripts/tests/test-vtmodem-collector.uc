'use strict';
import { readfile } from 'fs';
import { cached_status_at } from '../../package/vtmodem/files/usr/share/vtmodem/telemetry-cache.uc';
import { parse_scan, specs, new_cache, same_endpoints, apply_sample, collect_round, worker_command } from '../../package/vtmodem/files/usr/share/vtmodem/collector-core.uc';

let m = { type: 't99w175', generation: '1-1:4', at_port: '/dev/t99w175-at', control_device: '/dev/cdc-wdm0' };
let cache = new_cache(m, 1000, 100), qs = specs(m);
let early = { ...m, control_device: '' };
assert(same_endpoints(cache, m) && same_endpoints(new_cache(null, 0, 0), null), 'Stable endpoints keep telemetry');
assert(!same_endpoints(new_cache(early, 0, 0), m) && !same_endpoints(cache, early), 'Late or missing WDM needs new probes');
assert(!same_endpoints(cache, { ...m, data_interface: 'wwan0' }), 'Late network interface refreshes metadata');
assert(length(filter(specs(early), q => q.name == 'qmi_signal')) == 0, 'No QMI probe before WDM');
let boot = cached_status_at(cache, m, 1001);
assert(boot.telemetry.stale && boot.telemetry.error == 'starting' && length(keys(boot.telemetry.sources)) == 0, 'Published empty boot cache remains explicitly starting until a real source sample arrives');
let signal = filter(qs, q => q.name == 'qmi_signal')[0];
apply_sample(cache, signal, { ok: true, output: "LTE:\n RSRP: '-107 dBm'\n SNR: '4.4 dB'" }, 1000, 100);
let seen = cached_status_at(cache, m, 2000);
assert(seen.qmi_signal.rsrp_dbm == -107 && seen.telemetry.sources.qmi_signal.age_seconds == 1, 'RPC reads cached measurements with source age');
assert(seen.telemetry.sources.qmi_signal.monotonic_ms == 1000, 'Repeated HTTP reads do not invent new signal samples');
apply_sample(cache, signal, { ok: false, output: '' }, 3000, 103);
seen = cached_status_at(cache, m, 4000);
assert(seen.qmi_signal.rsrp_dbm == -107 && seen.telemetry.sources.qmi_signal.stale && seen.telemetry.sources.qmi_signal.error == 'query_failed', 'Failed read preserves explicit stale measurement, not fabricated zero');
assert(seen.telemetry.sources.qmi_signal.monotonic_ms == 1000, 'Failure does not advance source sample timestamp');
seen = cached_status_at(null, m, 10000);
assert(seen.present && seen.telemetry.stale && seen.telemetry.error == 'starting' && seen.imei == '', 'Startup is explicit and performs no AT query');
seen = cached_status_at(cache, { ...m, generation: '1-1:5' }, 4000);
assert(seen.qmi_signal == null && seen.telemetry.error == 'starting', 'USB replacement cannot inherit signal or identity cache');
cache.status.t99_session = { up: true, ipv4: [ { address: '192.0.2.1', mask: 32 } ], dns: [] };
cache.sources.t99_session = { monotonic_ms: 1000, updated_at: 100, max_age: 15, error: null };
seen = cached_status_at(cache, m, 20000);
assert(seen.t99_session == null && seen.telemetry.sources.t99_session.stale, 'Old session is no longer presented as connected');

cache.sources.qmi_signal = { monotonic_ms: 30000, updated_at: 100, max_age: 15 };
seen = cached_status_at(cache, m, 20000);
assert(seen.telemetry.sources.qmi_signal.stale && seen.telemetry.sources.qmi_signal.monotonic_ms == null, 'Future monotonic sample cannot be treated as fresh after invalid cache metadata');
cache.sources.qmi_signal = { monotonic_ms: '1000', updated_at: 100, max_age: 15 };
seen = cached_status_at(cache, m, 20000);
assert(seen.telemetry.sources.qmi_signal.age_seconds == null && seen.telemetry.sources.qmi_signal.stale, 'String sample timestamp is rejected');

let ticks = 0, calls = [], publishes = [], attempted = {};
collect_round(new_cache(m, 0, 0), m, qs, attempted,
	(argv, budget) => { push(calls, { argv, budget }); ticks += budget; return { ok: false, output: '' }; },
	() => ticks, () => 1000, () => false, value => push(publishes, value.monotonic_ms));
assert(ticks <= 4500 && length(calls) <= 3 && length(publishes) >= 1, 'Worst-case query round has one overall 4500ms deadline');
for (let c in calls) assert(c.budget <= 1500, 'Every spawned query has a deadline');
calls = [];
collect_round(cache, m, qs, {}, (argv, budget) => push(calls, argv), () => 0, () => 1000, () => true, () => null);
assert(length(calls) == 0, 'Accepted SMS job interrupts scheduling before another telemetry query');
let dw = { type: 'dell-dw5821e', generation: '2-1:2', at_port: '/dev/dw5821e-at', control_device: '/dev/cdc-wdm0' };
let dqs = specs(dw);
assert(length(filter(dqs, q => q.name == 'qmi_signal')) == 1 && length(filter(dqs, q => q.name == 'qmi_radio')) == 1 && length(filter(dqs, q => q.name == 't99_session')) == 1, 'DW5821e uses QMI signal/radio/session telemetry');
assert(length(filter(dqs, q => index([ 'cell_measurement', 'ca_state', 'data_channel' ], q.name) >= 0)) == 0, 'DW5821e never receives Fibocom-only AT commands');
let immutable = filter(qs, q => index([ 'manufacturer', 'model', 'firmware', 'imei' ], q.name) >= 0);
assert(length(immutable) == 4, 'All static identity fields collected');
for (let q in immutable) assert(q.seconds == 300, 'Static identity is not polled at antenna-mode cadence');
let reply = worker_command([ '/bin/sh', '-c', 'printf "{\\\"ok\\\":false,\\\"parts_confirmed\\\":1}"; exit 2' ], 1000);
assert(!reply.ok && json(reply.output).parts_confirmed == 1, 'Structured partial failure survives nonzero worker exit');
let rpc = readfile('package/vtmodem/files/usr/share/rpcd/ucode/vtmodem');
assert(index(rpc, 'return cached_status();') >= 0 && index(rpc, 'function command(') < 0 && index(rpc, 'function sms_call(') < 0, 'HTTP status and SMS RPC have no synchronous modem execution path');
print('VTMODEM_COLLECTOR_TESTS_OK\n');

function sample_for(name, output) {
	return filter(qs, q => q.name == name)[0].parse(output);
}
let site3 = sample_for('location', `UMTS Info
 Cell ID: '31976'
 PLMN: '25001'
 Location Area Code: '3280'
 UTRA Absolute RF Channel Number: '10587'
 Primary Scrambling Code: '233'
 RSCP: '-113' dBm
 ECIO: '-12' dBm
 Cell [0]:
 UTRA Absolute RF Channel Number: '10563'
 Primary Scrambling Code: '233'
 RSCP: '-121' dBm
 ECIO: '-22' dBm
UMTS Cell ID: '621800'
UMTS Info Neighboring LTE
 Frequency [0]:
 EUTRA Absolute RF Channel Number: '1591' (E-UTRA band 3: 1800+)
 Physical Cell ID: '206'
 RSRP: '-129.000000' dBm
 RSRQ: '-15.000000' dB`);
assert(site3.id == 621800 && site3.channel == 10587 && site3.area == 3280 && site3.code == 233, 'Full UMTS ID and serving channel');
assert(site3.short_id == 31976 && site3.MCC === '250' && site3.MNC === '01',
	'UMTS short ID is not a full ID; PLMN preserves leading zeroes');
assert(site3.RSCP == -113 && site3.ECIO == -12 && site3.neighbors[0].RSCP == -121, 'Separate neighbors');
assert(site3.neighbors[1].channel == 1591 && site3.neighbors[1].RSRP == -129, 'LTE neighbor');
let site4 = sample_for('location', `Intrafrequency LTE Info
 PLMN: '25020'
 Tracking Area Code: '1446'
 Global Cell ID: '118667785'
 EUTRA Absolute RF Channel Number: '1275' (E-UTRA band 3: 1800+)
 Serving Cell ID: '213'
 Cell [0]:
 Physical Cell ID: '213'
 RSRP: '-106.7' dBm
 Cell [1]:
 Physical Cell ID: '215'
 RSRP: '-111.6' dBm
Interfrequency LTE Info
 Frequency [0]:
 EUTRA Absolute RF Channel Number: '6350'
 Cell [0]:
 PLMN: '25099'
 Global Cell ID: '999'
 Tracking Area Code: '100'
 Physical Cell ID: '213'
 RSRP: '-110' dBm
UMTS Cell ID: '621800'`);
assert(site4.id == 118667785 && site4.MCC === '250' && site4.MNC === '20' &&
	site4.code == 213 && site4.channel == 1275 && site4.area == 1446 && site4.RSRP == -106.7,
	'Neighbors and UMTS metadata cannot replace serving LTE cell identity');
assert(length(site4.neighbors) == 2 && site4.neighbors[1].channel == 6350, 'Matching PCI on a different channel is a neighbor');
let short_umts = sample_for('location', "UMTS Info\n Cell ID: '31976'\n UTRA Absolute RF Channel Number: '10587'");
assert(short_umts.short_id == 31976 && short_umts.id == null, 'A partial cell identity never becomes a complete UMTS identifier');
let w = sample_for('qmi_signal', "WCDMA:\n RSSI: '-101 dBm'\n RSCP: '-114 dBm'");
assert(w.rssi_dbm == -101 && w.rscp_dbm == -114, 'WCDMA signal');
let detected = sample_for('serving', "Registration state: 'not-registered-searching'\n [0]: 'umts'\n MCC: '250'\n MNC: '20'\n Status: 'limited'");
assert(detected.rat == 'umts' && detected.MNC == '20' && detected.Status == 'limited', 'Limited service');
let roamer = "Registration state: 'registered'\n [0]: 'lte'\nCurrent PLMN:\n MCC: '250'\n MNC: '1'\n";
let pcs = "Full operator code info:\n MCC: '250'\n MNC: '1'\n MNC with PCS digit: 'yes'";
assert(sample_for('serving', roamer + pcs).MNC === '001' &&
	sample_for('serving', roamer + replace(pcs, "'1'", "'99'")).MNC === '01',
	'PCS padding only applies to the matching registered PLMN');
let dual = `Registration state: 'registered'
 Radio interfaces: '2'
  [0]: '5gnr'
  [1]: 'lte'
 Roaming status: 'on'
 Data service capabilities: '1'
  [0]: 'umts'
 Current PLMN:
  MCC: '250'
  MNC: '20'
 3GPP location area code: '3280'
 3GPP cell ID: '118667785'
 CDMA system info:
  MCC: '123'
 LTE tracking area code: '1446'`;
let dual_site = sample_for('serving', dual);
assert(dual_site.rat === 'lte' && dual_site.MCC === '250' && dual_site.MNC === '20' &&
	dual_site.id === 118667785 && dual_site.area === 1446,
	'LTE anchor and cell from one serving snapshot, not CDMA or capability labels');
let no_lte = sample_for('serving', replace(dual, "[1]: 'lte'", "[1]: '5gnr'"));
assert(no_lte.rat == null && no_lte.id == null, 'Capabilities are not a serving interface');
let three_site = sample_for('serving', replace(dual, "[1]: 'lte'", "[1]: 'umts'"));
assert(three_site.rat === 'umts' && three_site.area === 3280, 'UMTS uses the 3GPP LAC, not TAC');
let limited_site = sample_for('serving', replace(dual, "'registered'", "'not-registered-searching'"));
assert(limited_site.id == null && limited_site.area == null, 'Ignore IDs without registration');
let invalid_site = sample_for('serving', replace(replace(dual, '118667785', '4294967295'), '1446', '65535'));
assert(invalid_site.id == null && invalid_site.area == null, 'Reject missing identity sentinels');
let full_only = sample_for('serving', "Registration state: 'registered'\n [0]: 'lte'\n" + pcs);
assert(full_only.MCC === '250' && full_only.MNC === '001', 'Complete NAS operator code when current PLMN block is absent');
let scan = parse_scan("Network [0]:\n MCC: '250'\n MNC: '20'\nNetwork [0]:\n RAT: 'umts'");
assert(length(scan) == 1 && scan[0].MCC == '250' && scan[0].RAT == 'umts', 'Join scan blocks');

// A synthetic Tele2 B3+B20 CPHY result, in both qmicli output formats.
let pcc = `DL Bandwidth: '5'
Primary Cell Info
 Physical Cell ID: '213'
 RX Channel: '1275'
 DL Bandwidth: '15'
 LTE Band: 'eutran-3'
`;
let scc = `Secondary Cell 1 Info
 Physical Cell ID: '215'
 RX Channel: '6350'
 DL Bandwidth: '10'
 LTE Band: 'eutran-20'
 State: 'activated'
 Cell index: '1'
`;
let registered = "Registration state: 'registered'\n [0]: 'lte'\n MCC: '250'\n MNC: '20'";
let serving = filter(qs, q => q.name == 'serving')[0];
let rf = filter(qs, q => q.name == 'qmi_radio');
let ca_cache = new_cache(m, 0, 0), ca_attempts = {}, ca_ticks = 0;
function radio_slot(network, output, option) {
	ca_ticks += 30001;
	apply_sample(ca_cache, serving, { ok: true, output: network }, ca_ticks, 100);
	let count = 0;
	collect_round(ca_cache, m, rf, ca_attempts, (argv, budget) => {
		count++;
		assert(join(' ', argv) == 'timeout -s INT 1 /usr/bin/qmicli -d /dev/cdc-wdm0 -p ' + option,
			'Radio query uses proxy and bounded NAS client');
		return { ok: output != null, output };
	}, () => ca_ticks, () => 100, () => false, () => null);
	assert(count == 1, 'No additional NAS request for CA, including on failure');
	return ca_cache.status.qmi_radio;
}
let cphy = '--nas-get-lte-cphy-ca-info', standard = '--nas-get-rf-band-info';
let ca = radio_slot(registered, pcc + scc + replace(replace(scc, '1 Info', '2 Info'),
	"'activated'", "'deactivated'"), cphy);
assert(ca.band == 3 && ca.earfcn == 1275 && ca.pci == 213 && ca.bandwidth_mhz == 15, 'CPHY retains primary RF details');
assert(ca.secondary[0].band == 20 && ca.secondary[0].state == 'activated' &&
	ca.secondary[1].state == 'deactivated', 'Activation is associated with its own SCell');
ca = radio_slot(registered, pcc + replace(replace(scc, '1 Info', 'Info'), "'activated'", "'deconfigured'"), cphy);
assert(ca.secondary[0].state == 'deconfigured', 'Legacy unnumbered SCell output');
ca = radio_slot(registered, pcc + 'No Secondary Cells', cphy);
assert(type(ca.secondary) == 'array' && length(ca.secondary) == 0, 'Explicit empty array is meaningful');
ca = radio_slot(registered, pcc, cphy);
assert(ca.band == 3 && ca.secondary == null, 'No activation data does not mean inactive');
ca = radio_slot(registered, pcc + scc, cphy);
apply_sample(ca_cache, serving, { ok: true, output: replace(registered, "'20'", "'99'") }, ca_ticks, 100);
assert(ca_cache.status.qmi_radio.secondary == null, 'An operator change invalidates the previous CA sample');

// CPHY and serving-system can be due in either order. The same PLMN,
// channel and PCI are not sufficient to carry activation across a handover.
function update_cell(name, output) {
	let spec = filter(qs, q => q.name == name)[0];
	ca_ticks++;
	apply_sample(ca_cache, spec, { ok: output != null, output }, ca_ticks, 100);
	return ca_cache.status.qmi_radio.secondary;
}
let moved = replace(dual, '118667785', '118667786');
for (let next in [ moved, replace(dual, '1446', '1447'), registered, null ]) {
	radio_slot(dual, pcc + scc, cphy);
	assert(update_cell('serving', dual)[0].state == 'activated', 'Same cell retains its CPHY result');
	assert(update_cell('serving', next) == null, 'New cell, changed TAC or lost identity invalidates CA');
	assert(update_cell('serving', dual) == null, 'NAS alone cannot restore an earlier CPHY result');
}
ca = radio_slot(moved, pcc + scc, cphy);
assert(ca.secondary[0].state == 'activated', 'CPHY after a handover can confirm CA again');
let location4 = "Intrafrequency LTE Info\n Global Cell ID: '118667785'\n EUTRA Absolute RF Channel Number: '1275'\n Serving Cell ID: '213'";
let debug4 = "RAT: LTE\nlte_cell_id: 118667785\nlte_tac: 1446";
for (let pair in [ ['location', location4], ['t99_radio', debug4] ]) {
	update_cell(pair[0], pair[1]);
	radio_slot(registered, pcc + scc, cphy);
	assert(update_cell('serving', registered)[0].state == 'activated', 'Optional NAS IDs may be absent on both reads');
	assert(update_cell(pair[0], replace(pair[1], '118667785', '118667786')) == null,
		'Location or AT handover invalidates CA even without IDs from serving-system');
}

radio_slot(registered, pcc + replace(scc, "'activated'", "'invalid'"), cphy);
assert(ca_cache.sources.qmi_radio.error == 'unrecognized_reply', 'Unrecognized state is never active');
let rf_text = readfile('scripts/tests/fixtures/t99-radio.txt');
ca = radio_slot(registered, rf_text, standard);
assert(ca.band == 3 && ca.secondary == null, 'Unsupported CPHY backs off to ordinary RF');
ca_ticks += 300000;
radio_slot(replace(registered, "'lte'", "'umts'"), rf_text, standard);
radio_slot(replace(registered, "'registered'", "'not-registered-searching'"), rf_text, standard);
radio_slot(registered, null, cphy);
assert(ca_cache.sources.qmi_radio.error == 'query_failed', 'A failed command does not renew old CPHY data');

// A single lost command is retried in the next normal RF slot. A persistent
// failure falls back to RF. No additional client is opened within a round.
ca = radio_slot(registered, pcc + scc, cphy);
assert(ca.secondary[0].state == 'activated', 'Transient CPHY failure recovers after one slot');
radio_slot(registered, null, cphy);
radio_slot(registered, null, cphy);
radio_slot(registered, rf_text, standard);

let mix = "WCDMA:\n RSSI: '-88 dBm'\n RSCP: '-96 dBm'\nLTE:\n RSRP:   '-113 dBm'\n SNR:\t'0.0 dB'\n5G:\n RSRP: '-79 dBm'";
let sample = new_cache(m, 0, 0);
function put_sample(spec, out, ms) { apply_sample(sample, spec, { ok: true, output: out }, ms, 100); }
put_sample(signal, mix, 10);
assert(sample.sources.qmi_signal.error && sample.status.qmi_signal == null, 'Mixed RAT is unknown on cold boot');
put_sample(serving, registered, 100);
put_sample(signal, mix, 110);
assert(sample.status.qmi_signal.rsrp_dbm == -113 && sample.status.qmi_signal.snr_db === 0.0 &&
       sample.status.qmi_signal.rscp_dbm == null, 'LTE wins on registered LTE including a zero SNR');
put_sample(signal, "LTE:\n RSRP: '-32768 dBm'\n RSRQ: 'n/a'\n RSSI: '0 dBm'", 120);
assert(sample.sources.qmi_signal.error == 'unrecognized_reply' && sample.sources.qmi_signal.monotonic_ms == 110,
	'No plausible data cannot advance a good sample');
put_sample(signal, mix, 150);
put_sample(serving, replace(registered, "'lte'", "'umts'"), 180);
assert(cached_status_at(sample, m, 181).telemetry.sources.qmi_signal.stale, 'A previous LTE measurement is no longer live');
put_sample(signal, mix, 210);
assert(sample.status.qmi_signal.rscp_dbm == -96 && sample.status.qmi_signal.rsrp_dbm == null, 'Serving WCDMA selected');
put_sample(signal, mix, 25000);
assert(sample.sources.qmi_signal.error == 'unrecognized_reply', 'Expired serving RAT cannot disambiguate mixed NAS');
assert(cached_status_at(sample, early, 25001).qmi_signal == null, 'Removed control port invalidates its cache');
let private_text = "+123456\nстрока 1\n' $literal\n";
let echo_private = worker_command(['/bin/cat'], 1500, private_text);
assert(echo_private.ok && echo_private.output === private_text, 'Private fd input including apostrophe and newlines');

let backoff = {}, retries = [], out_count = 0, tick = 0;
for (let t in [ 0, 5000, 10000, 15000, 20000, 25000, 30000, 35000, 40000, 45000, 50000 ]) {
	tick = t;
	collect_round(sample, m, [signal], backoff, () => {
		push(retries, tick);
		return { ok: false, output: '' };
	}, () => tick, () => 100, () => false, () => out_count++);
}
assert(join(',', retries) == '0,5000,20000,50000', 'NAS failure throttling is bounded per source');
assert(out_count == 11, 'One status publication per round, including retries');
let slow = {}, did = {}, rounds = 0;
for (let n = 0; n < 16; n++) {
	tick = n * 5000;
	collect_round(sample, m, qs, slow, (argv, budget) => {
		did[argv[-1]] = true;
		tick += budget;
		return { ok: false, output: '' };
	}, () => tick, () => 100, () => false, () => rounds++);
}
assert(rounds == 16 && did['AT+CGMI'] && did['AT+CIMI'] && did['AT^DEBUG?'] && did['--nas-get-serving-system'],
	'Bounded rounds give lower-frequency requests a turn under persistent failures');
print('VTMODEM_R30_SCHEDULER_AND_SIGNAL_OK\n');

// Resolve the actual detector code against sysfs snapshots. It must not
// combine a T99 AT port with another modem's QMI control node or data link.
let detector_text = readfile('package/vtmodem/files/usr/share/vtmodem/telemetry-cache.uc');
let start_detect = index(detector_text, 'function find_usb(');
let length_detect = index(detector_text, 'function empty_status(') - start_detect;
assert(start_detect > 0 && length_detect > 0);
let fixture = loadstring(`
let files = {}, dirs = {}, paths = {}, types = {};
function readfile(p) { return files[p]; }
function stat(p) { return { type: types[p] }; }
function glob(p) { return dirs[p] ?? []; }
function realpath(p) { return paths[p]; }
function basename(p) { return split(p, '/')[-1]; }
function dirname(p) { let a = split(p, '/'); pop(a); return join('/', a); }
` + substr(detector_text, start_detect, length_detect) +
'\nreturn { files, dirs, paths, types, detect: detect_modem };', { raw_mode: true })();
let parent = '/sys/bus/usb/devices/1-1', real = '/sys/devices/usb1/1-1';
let ser = real + '/1-1:1.2', wdm = real + '/1-1:1.4';
fixture.dirs['/sys/bus/usb/devices/*/idVendor'] = [parent + '/idVendor'];
fixture.files[parent + '/idVendor'] = '05c6';
fixture.files[parent + '/idProduct'] = '9025';
fixture.files[parent + '/devnum'] = '4';
fixture.paths[parent] = real;
fixture.paths['/dev/t99w175-at'] = '/dev/ttyUSB7';
fixture.types['/dev/ttyUSB7'] = fixture.types['/dev/cdc-wdm0'] = 'char';
fixture.paths['/sys/class/tty/ttyUSB7/device'] = ser + '/ttyUSB7';
fixture.files[ser + '/bInterfaceProtocol'] = '40';
fixture.paths['/sys/class/usbmisc/cdc-wdm0/device'] = wdm;
fixture.paths['/sys/class/net/wwan0/device'] = wdm;
let identified = fixture.detect();
assert(identified.generation === '1-1:4' && identified.at_port == '/dev/t99w175-at' &&
	identified.data_interface == 'wwan0' && identified.control_device == '/dev/cdc-wdm0', 'Renumbered ttyUSB7');
fixture.paths['/sys/class/usbmisc/cdc-wdm0/device'] = real + '0/1-10:1.4';
assert(fixture.detect().control_device === '' && fixture.detect().data_interface === '', 'Foreign QMI rejected');
fixture.files[ser + '/bInterfaceProtocol'] = '30';
assert(fixture.detect() == null, 'Stale alias now points to DIAG');
fixture.files[parent + '/idVendor'] = '8087';
fixture.files[parent + '/idProduct'] = '095a';
fixture.dirs['/dev/ttyACM*'] = ['/dev/ttyACM0', '/dev/ttyACM4'];
for (let n in ['0','4']) {
	fixture.types['/dev/ttyACM' + n] = 'char';
	fixture.paths['/dev/ttyACM' + n] = '/dev/ttyACM' + n;
}
fixture.paths['/sys/class/tty/ttyACM0/device'] = real + '0/1-10:1.2';
fixture.paths['/sys/class/tty/ttyACM4/device'] = ser;
assert(fixture.detect().at_port === '/dev/ttyACM4', 'Only use ACM on the matching USB parent');
print('VTMODEM_R30_USB_OWNERSHIP_OK\n');
