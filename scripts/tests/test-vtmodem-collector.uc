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
assert(site3.RSCP == -113 && site3.ECIO == -12 && site3.neighbors[0].RSCP == -121, 'Separate neighbors');
assert(site3.neighbors[1].channel == 1591 && site3.neighbors[1].RSRP == -129, 'LTE neighbor');
let w = sample_for('qmi_signal', "WCDMA:\n RSSI: '-101 dBm'\n RSCP: '-114 dBm'");
assert(w.rssi_dbm == -101 && w.rscp_dbm == -114, 'WCDMA signal');
let detected = sample_for('serving', "Registration state: 'not-registered-searching'\n [0]: 'umts'\n MCC: '250'\n MNC: '20'\n Status: 'limited'");
assert(detected.rat == 'umts' && detected.MNC == '20' && detected.Status == 'limited', 'Limited service');
let scan = parse_scan("Network [0]:\n MCC: '250'\n MNC: '20'\nNetwork [0]:\n RAT: 'umts'");
assert(length(scan) == 1 && scan[0].MCC == '250' && scan[0].RAT == 'umts', 'Join scan blocks');
