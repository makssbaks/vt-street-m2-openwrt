'use strict';

// Feed only decoded SMS-DELIVER PDUs here. Group independently of storage
// indices. Reused references and incomplete sets must not produce mixed texts.
function timestamp(s) {
	let m = match(s, /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})$/);
	if (!m) return null;
	return timegm({ year: +m[1], mon: +m[2], mday: +m[3], hour: +m[4], min: +m[5], sec: +m[6] });
}
function candidates(messages, seen, digest) {
	let groups = {}, made = [], visible = {}, waiting = false;
	for (let m in messages) {
		if (!m?.fingerprint || !match(m.fingerprint, /^[A-F0-9]+$/)) continue;
		let id = digest(m.fingerprint);
		if (visible[id]) continue;
		visible[id] = true;
		let entry = { id, sender: m.sender, time: m.time, text: m.text };
		if (m.concat_total <= 1) {
			if (!seen[id]) push(made, { ...entry, ids: [id] });
			continue;
		}
		let at = timestamp(m.time);
		if (at == null || m.concat_total > 255 || m.concat_seq < 1 || m.concat_seq > m.concat_total) continue;
		let key = sprintf('%J', [m.sender, m.dcs, m.concat_total, m.concat_ref]);
		groups[key] ??= [];
		push(groups[key], { ...entry, at, seq: m.concat_seq, total: m.concat_total });
	}
	function assemble(parts) {
		if (!length(parts)) return;
		let first = parts[0];
		// If even one segment predates activation, do not forward old content.
		for (let p in parts) if (seen[p.id]) return;
		if (length(parts) != first.total || parts[-1].at - first.at > 600) { waiting = true; return; }
		sort(parts, (a, b) => a.seq - b.seq);
		for (let i = 0; i < length(parts); i++)
			if (parts[i].seq != i + 1) { waiting = true; return; }
		push(made, { sender: first.sender, time: first.time,
			text: join('', map(parts, p => p.text)), ids: map(parts, p => p.id) });
	}
	for (let key, list in groups) {
		sort(list, (a,b) => a.at - b.at);
		let parts = [];
		for (let p in list) {
			if (length(parts) && p.at - parts[-1].at > 600) { assemble(parts); parts = []; }
			push(parts, p);
		}
		assemble(parts);
	}
	return { visible, made, waiting };
}

// Use a conservative byte cap, leaving room for the label on every part.
// UTF-8 continuation bytes always stay with their leading byte.
function chunks(m) {
	let body = m.text, parts = [], head = 'SMS · ' + m.sender + '\n' + replace(m.time, 'T', ' ') + '\n';
	while (length(body) > 3700) {
		let end = 3700;
		while (end && (ord(body, end) & 192) == 128) end--;
		if (!end) return [];
		push(parts, substr(body, 0, end));
		body = substr(body, end);
	}
	push(parts, body);
	return map(parts, (s, i) => head + (length(parts) > 1 ? sprintf('[%d/%d] ', i+1, length(parts)) : '') + s);
}
function payload(chat, text) {
	return sprintf('%J', { chat_id: chat, text, protect_content: true,
		link_preview_options: { is_disabled: true } });
}
function outcome(reply) {
	let r;
	try { r = json(reply.output); } catch (e) {}
	if (reply.ok && r?.ok === true && type(r.result?.message_id) == 'int') return 'sent';
	if (r?.ok === false) return r.error_code == 429 ? 'limit' : 'refused';
	// Curl can safely retry a later poll on DNS, connect or TLS handshake errors.
	// A timeout after the POST is ambiguous. Never automatically repeat it.
	return index([5,6,7,35,60,77,97], reply.exit_code) >= 0 ? 'offline' : 'uncertain';
}
export { candidates, chunks, payload, outcome };
