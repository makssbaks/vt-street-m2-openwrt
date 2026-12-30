'use strict';
import { readfile } from 'fs';
import { candidates, chunks, payload, outcome } from '../../package/vtmodem/files/usr/share/vtmodem/telegram-core.uc';
import { configure, valid_account } from '../../package/vtmodem/files/usr/share/vtmodem/telegram.uc';
import { archive_records } from '../../package/vtmodem/files/usr/share/vtmodem/archive.uc';

let sim = '8900000000000000000';
let status = { type: 't99w175', iccid: sim, telemetry: { stale:false, sources:{ iccid:{stale:false} } } };
let rev = '12345678-1234-1234-1234-123456789abc';
let input = { enabled: true, confirm:true, token:'123456789:abcdefghijklmnopqrstuvwxyz_ABCD', chat:'-100111', proxy:'', revision:'' };
let cfg = configure(input, null, rev, status);
assert(valid_account(cfg), 'Valid account and fresh T99 SIM');
for (let bad in [{token:'x'}, {token:input.token + chr(0) + 'x'}, {chat:input.chat + chr(0)},
	{proxy:'http://127.0.0.1:8080' + chr(0)}, {token:input.token + '\nurl=file:///a'}, {chat:'-0'}, {chat:'@name'}, {proxy:'socks5h://123.4.5.6:65536'},
	{proxy:'http://123.4.5.256:1234'}, {proxy:'http://example.org:8080'}, {enabled:'yes'}, {confirm:false}, {revision:rev}])
	assert(configure({...input,...bad},null,rev,status).error, 'No unvalidated curl config, target or stale update');
for (let proxy in ['http://10.1.1.1:8080', 'socks5h://127.0.0.1:1080'])
	assert(valid_account({...cfg,proxy}), 'Support proxy with remote DNS');
assert(configure({...input, token:'', revision:rev, chat:'1111'}, cfg, rev, status).error == 'reenter', 'Cannot redirect stored token');
assert(configure(input, null, rev, {...status,telemetry:{stale:true}}).error == 'sim', 'No stale SIM binding');
let disabled = configure({...input, enabled:false, revision:rev},cfg,rev,null);
assert(disabled.enabled === false && !disabled.token, 'Disable even when modem absent and remove token');

let a = { sender:'T2', text:'Привет ', fingerprint:'AB01', time:'2026-12-27T09:00:00',
	concat_total:2, concat_ref:0, concat_seq:1, dcs:8 };
let b = {...a, concat_seq:2, text:'мир!', fingerprint:'AB02', time:'2026-12-27T09:00:01' };
let single = {...a, concat_total:0, concat_seq:0, text:'<example> "quoted"', fingerprint:'AB03'};
function pack(parts, seen) { return candidates(parts, seen ?? {}, s => s); }
assert(pack([a]).waiting && !length(pack([a]).made), 'Never send partial');
let batch = pack([b,a,single,single]);
assert(length(batch.made)==2 && batch.made[1].text=='Привет мир!', 'Order multipart, deduplicate identical PDUs');
assert(!length(pack([a,b,single], batch.visible).made), 'Do not forward existing messages on startup');
assert(!length(pack([a,b],pack([a]).visible).made), 'Do not expose a segment from before activation');
assert(!length(pack([a,b,{...b,fingerprint:'AF'}]).made), 'Ambiguous sequence');
assert(!length(pack([a,{...b,time:'2026-12-27T09:11:01'}]).made), 'No cross-window concatenation');
let body = '1';
for (let i=0; i<2700; i++) body += 'я🙂';
let blocks = chunks({...single,text:body}), combined = '';
for (let block in blocks) {
	assert(length(block) < 4096, 'Telegram limit');
	let piece = substr(block,index(block,'] ')+2);
	assert(json(sprintf('%J',piece))===piece,'No torn UTF-8 fragments');
	combined += piece;
}
assert(length(blocks) > 1 && combined === body, 'No truncation');
let data = json(payload(input.chat,single.text));
assert(data.text===single.text && data.chat_id===input.chat && !data.parse_mode && data.protect_content && data.link_preview_options.is_disabled,'Plain JSON');
assert(outcome({ok:true,output:'{"ok":true,"result":{"message_id":21}}'})=='sent','Ack');
assert(outcome({ok:true,output:'{"ok":false,"error_code":429}'})=='limit','Rate limit');
assert(outcome({ok:false,exit_code:6})=='offline','DNS outage');
assert(outcome({ok:false,exit_code:28})=='uncertain','A timed out POST cannot be replayed blindly');
let archive = [];
archive_records('@7|abc|187|1/2/0|local\nT26/12/27,01:02:03\nFExample\n первая\n вторая\n@8|def|188||\nTno sender\n', archive, 1);
assert(length(archive) == 1 && archive[0].time == '2026-12-27T01:02:03' && archive[0].concat_ref === 0 &&
	archive[0].text == 'первая\nвторая' && !archive[0].fingerprint && archive[0].sender == 'Example','Read-only archive migration');
let worker = readfile('package/vtmodem/files/usr/share/vtmodem/telegram-worker.uc');
// Exercise the actual transition from a partial to a full modem list without
// accessing any serial port or making an HTTP request.
let poller = loadstring(`
let config = { sim: 'test' }, CACHE_DIR = '/test', seen = null, source = null, progress = {}, report = { sent: 0 };
let listing, candidates, sent = [];
function access() { return false; }
function read_json() { return {}; }
function detect_modem() { return { type:'t99w175', generation:'test', at_port:'unused' }; }
function worker_command() { return { ok:true, output:sprintf('%J', { ok:true, sim:'test', storage:'MT', ...listing }) }; }
function sha256(v) { return v; }
function chunks(m) { return [m.text]; }
function post(c, text) { push(sent, text); return 'sent'; }
function sleep() {}
` + substr(worker, index(worker, 'function poll()'), index(worker, 'while (account()') - index(worker, 'function poll()')) + `
return { sent, run: (fn, data) => { candidates = fn; listing = data; return poll(); } };
`, { raw_mode: true })();
assert(poller.run(candidates, { messages:[] }) == 'ready', 'Initialize notifier baseline');
assert(poller.run(candidates, { messages:[], truncated:true }) == 'overflow', 'Pause on hidden messages');
assert(poller.run(candidates, { messages:[single] }) == 'ready' && !length(poller.sent),
	'Old SMS made visible by clearing space are not forwarded');
let fresh = { ...single, fingerprint:'AB04', text:'fresh' };
assert(poller.run(candidates, { messages:[single, fresh] }) == 'ready' && length(poller.sent) == 1 &&
	poller.sent[0] == 'fresh', 'Resume normal delivery after a complete baseline');
let acl = json(readfile('package/vtmodem/files/usr/share/rpcd/acl.d/luci-app-vtmodem.json'))['luci-app-vtmodem'];
for (let name in ['telegram_status','telegram_save','telegram_test','sms_outbox','sms_forget','sms_archive','esim_start'])
	assert(index(acl.write.ubus.vtmodem,name)>=0 && index(acl.read.ubus.vtmodem,name)<0,'Privileged endpoints');
assert(index(worker,'--insecure')<0 && index(worker,'--location')<0 && index(worker,'--cacert')>=0,'No TLS bypass or redirects');
print('VT_MODEM_FORWARD_UC_OK\n');
