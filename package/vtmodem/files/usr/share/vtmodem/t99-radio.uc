'use strict';

// These parsers consume complete, successful vt-at replies. Missing values
// remain unknown; in particular an empty CA reply never means CA is disabled.
function parse_temperature(out) {
	let result = { tsens_c: null, pa_c: null, skin_c: null };
	for (let line in split(out ?? '', '\n')) {
		let m = match(trim(line), /^(PA|Skin Sensor|TSENS):[ \t]*(-?[0-9]+(\.[0-9]+)?)[ \t]*C$/);
		if (!m)
			continue;
		let key = m[1] == 'PA' ? 'pa_c' : (m[1] == 'TSENS' ? 'tsens_c' : 'skin_c');
		result[key] = +m[2];
	}
	return result;
}

function parse_ca(out) {
	let carriers = [];
	let lte = true;
	for (let line in split(out ?? '', '\n')) {
		line = trim(line);
		if (match(line, /serving information[ \t]*:$/)) {
			lte = match(line, /^LTE[ \t]+serving information[ \t]*:$/) != null;
			continue;
		}
		let m = match(line, /^(PCC|SCC[0-9]+) info:[ \t]*Band is LTE_B([0-9]+),[ \t]*Band_width is ([0-9]+(\.[0-9]+)?)[ \t]*MHz$/);
		if (lte && m)
			push(carriers, { role: lc(m[1]), band: +m[2], bandwidth_mhz: +m[3] });
	}
	return carriers;
}

function parse_cells(out) {
	let result = {
		cells: [], cell_id: null, tac: null, tx_power_dbm: null,
		antenna_rsrp_dbm: null
	};
	let lte = false, secondary = false;
	let cell = null;
	for (let line in split(out ?? '', '\n')) {
		line = trim(line);
		let m = match(line, /^RAT:[ \t]*(.*)$/);
		if (m) {
			lte = trim(m[1]) == 'LTE';
			secondary = false;
			cell = null;
			continue;
		}
		// Do not let a following NR or other technology section overwrite
		// the last LTE cell, even if that section uses generic field names.
		if (match(line, /^(NR|NR5G|5G|WCDMA|GSM)(:|[ \t])/)) {
			lte = false;
			cell = null;
			continue;
		}
		m = match(line, /^(pcell|scell[0-9]*):/);
		if (m) {
			secondary = m[1] != 'pcell';
			cell = null;
			let b = match(line, /(^|[ \t])lte_band:[ \t]*([0-9]+)([ \t]|$)/);
			if (!lte || !b)
				continue;
			cell = {
				role: m[1] == 'pcell' ? 'primary' : 'secondary',
				band: +b[2], bandwidth_mhz: null, earfcn: null, pci: null,
				rsrp_dbm: null, rsrq_db: null, rssi_dbm: null, snr_db: null
			};
			let width = match(line, /(^|[ \t])lte_band_width:[ \t]*([0-9]+(\.[0-9]+)?)[ \t]*MHz([ \t]|$)/);
			if (width)
				cell.bandwidth_mhz = +width[2];
			push(result.cells, cell);
			continue;
		}
		if (!lte)
			continue;
		m = match(line, /^mcc:[ \t]*([0-9]{3})[ \t]*,[ \t]*mnc:[ \t]*([0-9]{1,3})$/);
		if (!secondary && m && m[1] != '000') {
			result.MCC = m[1];
			result.MNC = length(m[2]) == 1 ? '0' + m[2] : m[2];
		}
		m = match(line, /^lte_cell_id:[ \t]*([0-9]{1,9})$/);
		if (!secondary && m && +m[1] > 0 && +m[1] <= 268435455)
			result.cell_id = +m[1];
		m = match(line, /^lte_tac:[ \t]*([0-9]{1,5})$/);
		if (!secondary && m && +m[1] <= 65535)
			result.tac = +m[1];
		m = match(line, /^lte_tx_pwr:[ \t]*(-?[0-9]+(\.[0-9]+)?)[ \t]*dBm$/);
		if (!secondary && m)
			result.tx_power_dbm = +m[1];
		m = match(line, /^lte_ant_rsrp:[ \t]*rx_diversity:[ \t]*[0-9]+[ \t]*\(([^)]*)\)$/);
		if (!secondary && m) {
			let antennas = [];
			for (let value in split(m[1], ',')) {
				let a = match(trim(value), /^(-?[0-9]+(\.[0-9]+)?)[ \t]*dBm$/);
				push(antennas, a && +a[1] < 0 && +a[1] > -200 ? +a[1] : null);
			}
			result.antenna_rsrp_dbm = antennas;
		}
		if (!cell)
			continue;
		m = match(line, /(^|[ \t,])channel:[ \t]*([0-9]+)([ \t,]|$)/);
		if (m && +m[2] <= 262143)
			cell.earfcn = +m[2];
		m = match(line, /(^|[ \t,])pci:[ \t]*([0-9]+)([ \t,]|$)/);
		if (m && +m[2] <= 503)
			cell.pci = +m[2];
		// Reject clearly invalid placeholders without clamping weak signals
		// or converting valid zero SNR / negative SNR to an absent value.
		m = match(line, /(^|[ \t,])lte_rsrp:[ \t]*(-?[0-9]+(\.[0-9]+)?)[ \t]*dBm([ \t,]|$)/);
		if (m && +m[2] < 0 && +m[2] > -200)
			cell.rsrp_dbm = +m[2];
		m = match(line, /(^|[ \t,])rsrq:[ \t]*(-?[0-9]+(\.[0-9]+)?)[ \t]*dB([ \t,]|$)/);
		if (m && +m[2] > -100 && +m[2] < 100)
			cell.rsrq_db = +m[2];
		m = match(line, /(^|[ \t,])lte_rssi:[ \t]*(-?[0-9]+(\.[0-9]+)?)[ \t]*dBm([ \t,]|$)/);
		if (m && +m[2] < 0 && +m[2] > -200)
			cell.rssi_dbm = +m[2];
		m = match(line, /(^|[ \t,])lte_snr:[ \t]*(-?[0-9]+(\.[0-9]+)?)[ \t]*dB([ \t,]|$)/);
		if (m && +m[2] > -100 && +m[2] < 100)
			cell.snr_db = +m[2];
	}
	return result;
}

function parse_iccid(out) {
	for (let line in split(out ?? '', '\n')) {
		let m = match(trim(line), /^ICCID:[ \t]*([0-9]{19}[Ff]?|[0-9]{20})$/);
		if (!m)
			continue;
		// EFICCID uses BCD with F padding (ETSI TS 102 221 section 13.2).
		// This modem prints the padding nibble after a 19-digit identifier.
		return replace(m[1], /[Ff]$/, '');
	}
	return null;
}

// The caller supplies the bounded runner from the isolated status process.
// Wait for hotplug to resolve USB protocol 40, regardless of ttyUSB numbering.
function t99_at_status(device, run) {
	let result = { t99_temperature: null, t99_ca: null, t99_radio: null, t99_iccid: null };
	if (device !== '/dev/t99w175-at')
		return result;
	let queries = [
		[ 't99_temperature', 'AT^TEMP?', parse_temperature ],
		[ 't99_ca', 'AT^CA_INFO?', parse_ca ],
		[ 't99_radio', 'AT^DEBUG?', parse_cells ],
		[ 't99_iccid', 'AT+ICCID', parse_iccid ]
	];
	for (let query in queries) {
		try {
			let reply = run([ '/usr/bin/vt-at', '-t', '3000', device, query[1] ], 3500);
			if (reply.ok)
				result[query[0]] = query[2](reply.output);
		}
		catch (e) {
			// Failure of one optional query must not discard other readings.
		}
	}
	return result;
}

// Separate exports are required by the OpenWrt build 49 ucode compiler.
export { parse_temperature, parse_ca, parse_cells, parse_iccid, t99_at_status };
