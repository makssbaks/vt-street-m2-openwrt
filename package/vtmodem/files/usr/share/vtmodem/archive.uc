'use strict';
import { glob, lstat, open } from 'fs';

// Read only persisted v3.9.43 records. Never execute, mutate or forward these.
function archive_records(raw, out, source) {
	let current;
	function commit() {
		if (!current || current.sender == null) return;
		current.time ??= '';
		current.text = join('\n', current.text);
		let parts = match(current.time, /^([0-9]{2}|[0-9]{4})[-\/]([0-9]{2})[-\/]([0-9]{2})[ T,]([0-9]{2}:[0-9]{2}:[0-9]{2})/);
		if (parts) current.time = (length(parts[1]) == 2 ? '20' : '') + parts[1] + '-' + parts[2] + '-' + parts[3] + 'T' + parts[4];
		if (length(out) < 2000) push(out, current);
	}
	for (let line in split(raw, '\n')) {
		let prefix = substr(line, 0, 1), value = substr(line, 1);
		if (prefix == '@') {
			commit();
			let f = split(value, '|');
			current = null;
			if (length(f) < 4 || !match(f[0], /^[0-9]+$/)) continue;
			current = { source, id: length(out) + 1, added: int(f[2]) ?? 0, text: [] };
			let part = match(f[3], /^([0-9]+)\/([0-9]+)\/([0-9]+)$/);
			if (part) {
				current.concat_seq = int(part[1]);
				current.concat_total = int(part[2]);
				current.concat_ref = int(part[3]);
			}
		}
		else if (current && prefix == 'T') current.time = substr(value, 0, 64);
		else if (current && prefix == 'F') current.sender = substr(value, 0, 160);
		else if (current && prefix == ' ') push(current.text, value);
	}
	commit();
}
function sms_archive() {
	let messages = [], truncated = false, size = 0, result = [];
	if (lstat('/etc/5gmodem')?.type == 'directory') {
		for (let path in glob('/etc/5gmodem/sms_arch*.db')) {
			let st = lstat(path);
			if (st?.type != 'file' || !match(path, /\/sms_arch(\.[a-zA-Z0-9_]+)?\.db$/)) continue;
			if (size + st.size > 1048576 || length(messages) >= 2000) { truncated = true; break; }
			let fd = open(path, 'r');
			if (!fd) { truncated = true; continue; }
			let data = fd.read(st.size + 1);
			fd.close();
			if (length(data) != st.size) { truncated = true; continue; }
			archive_records(data, messages, length(messages) + 1);
			size += st.size;
		}
	}
	sort(messages, (a, b) => b.added - a.added);
	size = 0;
	for (let m in messages) {
		size += length(sprintf('%J', m)) + 1;
		if (size > 180000 || length(result) >= 500) { truncated = true; break; }
		push(result, m);
	}
	return { ok: true, messages: result, truncated };
}
export { sms_archive, archive_records };
