'use strict';
'require view';
'require fs';
'require ui';

var BIN = '/usr/bin/jianguoyun-backup.sh';

function run(args) {
	return fs.exec(BIN, args).then(function (res) {
		return { code: res.code, out: ((res.stdout || '') + (res.stderr || '')).trim() };
	});
}

return view.extend({
	load: function () {
		return Promise.all([ run([ 'log' ]), run([ 'audit_log' ]) ]);
	},

	render: function (data) {
		var self = this;
		var logText = (data[0] || {}).out || '';
		var auditText = (data[1] || {}).out || '';

		function pre(text) {
			return E('pre', {
				'style': 'max-height:420px;overflow:auto;font-size:12px;background:#fafafa;' +
				         'padding:8px;border:1px solid #e0e0e0;border-radius:4px;white-space:pre-wrap'
			}, [ text || _('暂无内容') ]);
		}

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ _('日志') ]),
			E('div', { 'class': 'cbi-page-actions' }, [
				E('button', {
					'class': 'cbi-button cbi-button-action',
					'click': ui.createHandlerFn(self, function () {
						location.reload();
					})
				}, [ _('刷新') ]),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-reset',
					'click': ui.createHandlerFn(self, function () {
						if (!confirm(_('清空运行日志？审计日志不受影响。'))) return;
						return run([ 'clear_log' ]).then(function () {
							ui.addNotification(null, E('p', {}, [ _('已清空') ]), 'info');
							setTimeout(function () { location.reload(); }, 800);
						});
					})
				}, [ _('清空运行日志') ])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('运行日志') ]),
				pre(logText)
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('审计日志') ]),
				E('p', { 'class': 'cbi-map-descr' }, [
					_('记录每次备份、恢复、连接测试的结果，用于事后核对。')
				]),
				pre(auditText)
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
