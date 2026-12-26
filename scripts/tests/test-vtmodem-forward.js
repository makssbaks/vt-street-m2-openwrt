'use strict';
const fs = require('node:fs'), path = require('node:path'), assert = require('node:assert/strict');
const root = path.resolve(__dirname, '../../package/vtmodem/files');
const js = name => fs.readFileSync(path.join(root, 'www/luci-static/resources', name + '.js'), 'utf8');
const menu = JSON.parse(fs.readFileSync(path.join(root, 'usr/share/luci/menu.d/luci-app-vtmodem.json')));
const element = (tag, attrs, children) => ({
	tag, attrs:attrs||{}, children:children||[], events:{}, value:'',
	addEventListener(name,fn){this.events[name]=fn;}, appendChild(node){this.children.push(node);},
	replaceChildren(...nodes){this.children = nodes;}
});
const L = { url:(...args)=>args.join('/'), hasViewPermission:()=>true };
const nav = new Function('baseclass','E','_','L',js('vtmodem/navigation'))({extend:x=>x},element,x=>x,L);
const tabs = nav.header('sms').children[2].children;
assert.equal(tabs.length,6);
assert.equal(tabs.filter(n=>n.attrs['aria-current']).length,1);
for (let link of tabs) {
	const page = menu[link.attrs.href];
	assert.equal(page.title, link.children[0]);
	assert.equal(page.action.path, link.attrs.href.slice(6));
	assert.match(js('view/'+page.action.path), /require vtmodem\.navigation as vtNav/);
}
assert(!menu['admin/status/vtmodem']);
function walk(n) { return n && n.tag ? [n,...n.children.flatMap(walk)] : []; }
let calls = [], allow = false;
let current = {ok:true,enabled:false,revision:''};
const rpc = {declare: spec => async (...args) => {
	calls.push(spec.method);
	if (spec.method === 'telegram_save') {
		assert.equal(args[5],true);
		assert.equal(args[4],current.revision);
		if (!args[0]) assert.deepEqual(args.slice(1,4),['','','']);
		current = {ok:true, enabled:args[0],chat:args[2],proxy:args[3],revision:args[0]?'v1':'',sent:0,sim_suffix:'1234',state:'ready'};
	}
	if (spec.method === 'telegram_test') {
		assert.deepEqual(args,['v1',true]);
		current.test='pending';
	}
	return current;
}};
const page = new Function('view','E','_','L','vtNav','window','rpc',js('view/vtmodem/telegram'))(
	{extend:x=>x},element,x=>x,L,nav,{confirm:()=>allow},rpc);
(async()=>{
	let tree = page.render(await page.load());
	let [enable,token,chat,proxy] = walk(tree).filter(n=>n.tag==='input');
	let [save,test,refresh] = walk(tree).filter(n=>n.tag==='button');
	assert(token.disabled && test.disabled && token.attrs.type==='password');
	enable.checked=true; enable.events.change();
	chat.value='123'; token.value='mock-token'; proxy.value='';
	await save.attrs.click(); assert.deepEqual(calls,['telegram_status']);
	allow=true;
	await save.attrs.click();
	assert(!test.disabled && token.value==='');
	await test.attrs.click();
	assert(test.disabled && current.test==='pending');
	current.test='sent'; await refresh.attrs.click();
	assert(!test.disabled);
	enable.checked=false; enable.events.change();
	await save.attrs.click();
	assert(token.disabled && test.disabled && !current.enabled);
	console.log('VT_MODEM_FORWARD_JS_OK');
})().catch(err=>{console.error(err);process.exitCode=1;});
