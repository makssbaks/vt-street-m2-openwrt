'use strict';
// 5G Modem's status requests reuse the generation-checked collector cache.
// Never serialize the raw status object (contains subscriber identifiers).
import { cached_status } from './telemetry-cache.uc';
let s = cached_status();
function fresh(key) {
	return !s.telemetry.stale && s.telemetry.sources[key]?.stale === false ? s[key] : null;
}
let n = fresh('serving') ?? {}, c = fresh('location') ?? {};
let sig = fresh('qmi_signal') ?? {}, rf = fresh('qmi_radio') ?? {};
let umts = n.rat == 'umts', lte = n.rat == 'lte';
if (n.rat != c.rat) c = {};
let reg = n['Registration state'];
let home = fresh('imsi') ?? '';
let csq = match(fresh('csq') ?? '', /^([0-9]+),/);
let level = csq && int(csq[1]) <= 31 ? int(csq[1]) : null;
let temp = fresh('t99_temperature') ?? {};
let result = {
	backend: 'at', protocol: 't99w175qmi', iface_proto: 't99w175qmi',
	csq: level, signal: level != null ? int(level * 100 / 31) : null,
	temperature: temp.tsens_c, roaming: n['Roaming status'] == 'on' ? '1' : '0',
	modem: 'DELL T99W175', path: s.usb_device, onbus: '1', vidpid: s.usb_id,
	mode: umts ? 'UMTS' : (lte ? 'LTE' : '-'),
	registration: reg == 'registered' ? (n['Roaming status'] == 'on' ? '5' : '1') :
		(reg == 'registration-denied' ? '3' : (reg == 'not-registered-searching' ? '2' : '0')),
	operator_mcc: n.MCC, operator_mnc: n.MNC,
	operator_name: n.MCC && n.MNC ? n.MCC + ' ' + n.MNC : '-',
	home_mcc: substr(home, 0, 3), home_mnc: substr(home, 0, 3) == '250' ? substr(home, 3, 2) : '-',
	cid_dec: c.id, lac_dec: umts ? c.area : null, tac_dec: lte ? c.area : null,
	pci: c.code, earfcn: c.channel, pband: umts ? rf.wcdma : (lte ? rf.band : null),
	rssi: sig.rssi_dbm, rscp: umts ? c.RSCP : null,
	rsrp: lte ? sig.rsrp_dbm : null, rsrq: lte ? sig.rsrq_db : null, sinr: lte ? sig.snr_db : null
};
for (let k, v in result) result[k] = v == null ? '-' : sprintf('%s', v);
print(sprintf('%J\n', s.type == 't99w175' ? result : {}));
