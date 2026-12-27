import { readfile } from 'fs';
const root = 'package/vtmodem/files/usr/share/';
const menu = json(readfile(root + 'luci/menu.d/luci-app-vtmodem.json'));
const template = loadfile(root + 'ucode/luci/template/vtmodem.ut', { raw_mode: false });
function page(name) {
	return render(call, template, null, proto({
		ctx: { path: ['admin', 'vtmodem', name] },
		dispatcher: { build_url: (...args) => '/cgi-bin/luci/' + join('/', args) },
		pkgs_update_time: 12345,
		include: (part, opts) => {
			if (part == 'header')
				print('@@26.255.67114~2629964-', opts.pkgs_update_time, '@@');
			else
				assert(part == 'footer');
		}
	}, global));
}
const links = filter(keys(menu), k => index(k, 'admin/vtmodem/') == 0);
assert(length(links) == 6);
for (let path in links) {
	let name = split(path, '/')[-1];
	let html = page(name);
	assert(index(html, '12345-vt29-') >= 0);
	assert(index(html, '<small>r29') >= 0);
	assert(index(html, 'class="vt-head"') >= 0 && index(html, 'class="vt-head"') < index(html, 'id="view"'));
	assert(index(html, '</nav>') > index(html, 'class="vt-head"') && index(html, '</nav>') < index(html, 'id="view"'));
	let nav_start = index(html, '<nav class="vt-tabs"');
	assert(nav_start >= 0 && nav_start < index(html, '</nav>'));
	let nav = substr(html, nav_start, index(html, '</nav>') - nav_start);
	assert(index(html, "ui.instantiateView('vtmodem/" + name + "')") >= 0);
	assert(length(split(html, 'aria-current="page"')) == 2);
	assert(length(split(html, '<a href=')) == 7);
	for (let link in links) {
		let active = link == path ? ' aria-current="page"' : '';
		assert(index(nav, '<a href="/cgi-bin/luci/' + link + '" target="_self"' + active + '>' + menu[link].title + '</a>') >= 0);
	}
}
assert(index(page("bad'path"), "ui.instantiateView('vtmodem/status')") >= 0);
print('VT Modem LuCI template passed for all six routes.\n');
