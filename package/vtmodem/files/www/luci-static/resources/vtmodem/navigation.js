'use strict';
'require baseclass';

var pages = [
	['status', _('Сеть')], ['radio', _('Радио')], ['sms', _('SMS')],
	['telegram', 'Telegram'], ['esim', 'eSIM'], ['performance', _('Нагрузка')]
];

function header(current) {
	return E('div', { 'class': 'vt-head' }, [
		E('style', {}, [
			'.vt-head{margin:0 0 1rem}.vt-head h2{margin-bottom:.55rem!important}' +
			'.vt-head nav{display:flex;flex-wrap:wrap;border-bottom:1px solid #8797aa55;gap:.22rem}' +
			'.vt-head nav a{padding:.68rem 1rem;text-align:center;border-radius:6px 6px 0 0;font-weight:600;white-space:nowrap;' +
				'color:inherit;text-decoration:none;border-bottom:3px solid transparent}' +
			'.vt-head nav a:hover,.vt-head nav a:focus-visible{background:#8294a51c}' +
			'.vt-head nav a[aria-current]{background:#14988c20;border-bottom-color:#169789}' +
			'@media(max-width:600px){.vt-head nav{display:grid;grid-template-columns:repeat(3,minmax(0,1fr))}' +
				'.vt-head nav a{padding:.65rem .15rem}}'
		]),
		E('h2', {}, [ 'VT Modem' ]),
		E('nav', { 'aria-label': _('Разделы VT Modem') }, pages.map(function(page) {
			var attrs = { href: L.url('admin','vtmodem',page[0]) };
			if (page[0] === current) attrs['aria-current'] = 'page';
			return E('a', attrs, [ page[1] ]);
		}))
	]);
}
return baseclass.extend({ header: header });
