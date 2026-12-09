'use strict';
'require view';
'require jianguoyun.kit as kit';
'require poll';

var TEXT = {
	idle:       [ '空闲', 'muted' ],
	running:    [ '进行中', 'info' ],
	preparing:  [ '准备中', 'info' ],
	backing_up: [ '备份中', 'info' ],
	uploading:  [ '上传中', 'info' ],
	success:    [ '完成', 'ok' ],
	failed:     [ '失败', 'err' ],
	restoring:  [ '恢复中', 'warn' ]
};

function getStatus() {
	return kit.exec([ 'status' ]).then(kit.parseKV);
}

return view.extend({
	load: function () {
		return Promise.all([
			getStatus(),
			kit.exec([ 'audit_log' ]).catch(function () { return ''; })
		]);
	},

	render: function (data) {
		var st = data[0] || {};
		var audit = data[1] || '';

		var box = E('div', {});
		var state = st;

		function draw() {
			var m = TEXT[(state.status || 'idle')] || [ state.status || '未知', 'muted' ];
			var pct = parseInt(state.progress || '0', 10) || 0;
			var running = state.status && state.status !== 'idle' && state.status !== 'success'
			              && state.status !== 'failed';

			box.innerHTML = '';
			box.appendChild(kit.kv([
				[ '状态', kit.badge(m[0], m[1]) ],
				[ '进度', pct + '%' ],
				[ '说明', state.message || '—' ],
				[ '更新时间', state.timestamp || '—' ]
			]));

			if (running || pct > 0) {
				box.appendChild(E('div', { 'style': 'margin-top:10px' }, [ kit.bar(pct) ]));
			}
		}

		function refresh() {
			return getStatus().then(function (s) { state = s; draw(); });
		}

		draw();
		poll.add(refresh, 5);

		/* 「最近操作」只在渲染时取过一次，备份完要重新拉，否则看到的还是上一轮。 */
		function refreshAudit() {
			return kit.exec([ 'audit_log' ]).catch(function () { return ''; }).then(function (text) {
				var lines = (text || '').split(/\r?\n/).filter(Boolean);
				auditBox.innerHTML = '';
				if (lines.length)
					auditBox.appendChild(E('pre', {
						'style': 'margin:0;max-height:220px;overflow:auto;font-size:12px;white-space:pre-wrap;' +
						         'background:rgba(0,0,0,.04);padding:10px;border-radius:6px'
					}, [ lines.slice(-20).join('\n') ]));
				else
					auditBox.appendChild(kit.empty('还没有操作记录'));
			});
		}

		/*
		 * 后端是同步跑的，备份没结束命令就不返回，所以这里不能用「已下发」这种说法，
		 * 按钮的忙碌态会一直挂到脚本退出。跑完再刷新一次状态。
		 */
		function backup(kind) {
			return kit.exec([ kind ]).then(function (out) {
				kit.notify('ok', kind === 'full_backup' ? '全量备份完成' : '轻量备份完成');
				setTimeout(refresh, 500);
				refreshAudit();
				return out;
			});
		}

		var auditLines = (audit || '').split(/\r?\n/).filter(Boolean);
		var auditBox = E('div', {}, [
			auditLines.length
				? E('pre', {
					'style': 'margin:0;max-height:220px;overflow:auto;font-size:12px;white-space:pre-wrap;' +
					         'background:rgba(0,0,0,.04);padding:10px;border-radius:6px'
				}, [ auditLines.slice(-20).join('\n') ])
				: kit.empty('还没有操作记录')
		]);

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ '备份' ]),

			kit.card({ title: '当前状态' }, [ box ]),

			kit.card({
				title: '手动备份',
				desc: '轻量备份只有配置，几十 KB；全量备份会把插件安装包也打进去，可能上百 MB。'
			}, [
				E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap' }, [
					kit.btn({
						label: '轻量备份', tone: 'apply', busyText: '备份中，别关页面…',
						run: function () { return backup('light_backup'); }
					}),
					kit.btn({
						label: '全量备份', tone: 'action', busyText: '打包中，可能要几分钟…',
						confirm: '全量备份要打包所有插件，体积大、耗时长。继续？',
						run: function () { return backup('full_backup'); }
					})
				])
			]),

			kit.card({
				title: '最近操作',
				desc: '完整的运行日志在「日志」页。'
			}, [ auditBox ])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
