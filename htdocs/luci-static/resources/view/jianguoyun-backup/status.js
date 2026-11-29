'use strict';
'require view';
'require fs';
'require ui';
'require poll';

function cmd(args) {
	return fs.exec('/usr/bin/jianguoyun-backup.sh', args).then(function (res) {
		return { code: res.code, out: ((res.stdout || '') + (res.stderr || '')).trim() };
	});
}

function getStatus() {
	return cmd([ 'status' ]).then(function (r) {
		var o = {};
		(r.out || '').split(/\r?\n/).forEach(function (l) {
			var i = l.indexOf('=');
			if (i > 0) o[l.slice(0, i)] = l.slice(i + 1);
		});
		return o;
	});
}

return view.extend({
	load: function () { return getStatus(); },

	render: function (init) {
		var self = this;
		var state = init;
		var box = E('div', { 'class': 'cbi-section' });

		function draw() {
			var s = state || {};
			var busy = (s.status && s.status !== 'idle');

			box.innerHTML = '';
			box.appendChild(E('h3', {}, [ _('当前状态') ]));
			box.appendChild(E('table', { 'class': 'table' }, [
				E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'width': '25%' }, [ _('状态') ]),
					E('td', { 'class': 'td' }, [
						E('span', { 'style': 'font-weight:bold;color:' + (busy ? '#1565c0' : '#616161') }, [
							s.status || 'idle'
						])
					])
				]),
				E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td' }, [ _('进度') ]),
					E('td', { 'class': 'td' }, [ (s.progress || '0') + '%' ])
				]),
				E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td' }, [ _('说明') ]),
					E('td', { 'class': 'td' }, [ s.message || '—' ])
				]),
				E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td' }, [ _('更新时间') ]),
					E('td', { 'class': 'td' }, [ s.timestamp || '—' ])
				])
			]));

			if (s.progress && !isNaN(parseInt(s.progress, 10))) {
				var p = Math.max(0, Math.min(100, parseInt(s.progress, 10)));
				box.appendChild(E('div', { 'style': 'margin-top:10px;background:#e0e0e0;border-radius:4px;height:12px;overflow:hidden' }, [
					E('div', { 'style': 'width:' + p + '%;height:100%;background:#1565c0' }, [])
				]));
			}
		}

		function refresh() {
			return getStatus().then(function (s) { state = s; draw(); });
		}

		function start(kind, label) {
			return cmd([ kind === 'light' ? 'light_backup' : 'full_backup' ]).then(function () {
				ui.addNotification(null, E('p', {}, [
					label, _(' 已在后台开始，进度会在这页自动刷新。')
				]), 'info');
				setTimeout(refresh, 1500);
			});
		}

		poll.add(refresh, 5);
		draw();

		setTimeout(function () {
			cmd([ 'audit_log' ]).then(function (r) {
				var el = document.getElementById('audit-tail');
				if (!el) return;
				var lines = (r.out || '').split(/\r?\n/).filter(Boolean);
				el.textContent = lines.slice(-20).join('\n') || _('暂无记录');
			});
		}, 300);

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ _('备份') ]),
			box,
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('手动备份') ]),
				E('p', { 'class': 'cbi-map-descr' }, [
					_('轻量备份包含 /etc/config、/etc/passwd 这类配置；' +
					  '全量备份额外包含已安装插件的二进制，恢复时可以不联网直接装回。')
				]),
				E('div', { 'class': 'cbi-page-actions' }, [
					E('button', {
						'class': 'cbi-button cbi-button-apply',
						'click': ui.createHandlerFn(self, function () { return start('light', _('轻量备份')); })
					}, [ _('轻量备份') ]),
					' ',
					E('button', {
						'class': 'cbi-button cbi-button-action',
						'click': ui.createHandlerFn(self, function () {
							if (!confirm(_('全量备份要打包所有插件二进制，体积可能上百 MB，耗时较长。继续？')))
								return;
							return start('full', _('全量备份'));
						})
					}, [ _('全量备份') ])
				])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('审计日志（最近 20 条）') ]),
				E('pre', {
					'id': 'audit-tail',
					'style': 'max-height:240px;overflow:auto;font-size:12px;background:#fafafa;padding:8px'
				}, [ _('加载中…') ])
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
