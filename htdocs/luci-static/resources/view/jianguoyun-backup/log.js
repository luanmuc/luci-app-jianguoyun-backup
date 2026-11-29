'use strict';
'require view';
'require jianguoyun.kit as kit';

return view.extend({
	load: function () {
		return Promise.all([
			kit.exec([ 'log' ]).catch(function () { return ''; }),
			kit.exec([ 'audit_log' ]).catch(function () { return ''; })
		]);
	},

	render: function (data) {
		function block(text) {
			if (!text) return kit.empty('暂无内容');
			return E('pre', {
				'style': 'margin:0;max-height:420px;overflow:auto;font-size:12px;white-space:pre-wrap;' +
				         'background:rgba(0,0,0,.04);padding:10px;border-radius:6px'
			}, [ text ]);
		}

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ '日志' ]),

			kit.card({
				title: '运行日志',
				desc: '每次备份/恢复的过程记录，超过 1MB 自动截断。',
				actions: [
					kit.btn({
						label: '刷新', tone: 'action', busyText: '刷新中…',
						run: function () { return Promise.resolve().then(function () { location.reload(); }); }
					}),
					kit.btn({
						label: '清空', tone: 'reset', confirm: '清空运行日志？审计日志不受影响。',
						busyText: '清空中…',
						run: function () {
							return kit.exec([ 'clear_log' ]).then(function () {
								kit.notify('ok', '已清空');
								kit.reload();
							});
						}
					})
				]
			}, [ block(data[0]) ]),

			kit.card({
				title: '审计日志',
				desc: '每次备份、恢复、连接测试的结果一行，用来事后核对到底哪次成功了。'
			}, [ block(data[1]) ])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
