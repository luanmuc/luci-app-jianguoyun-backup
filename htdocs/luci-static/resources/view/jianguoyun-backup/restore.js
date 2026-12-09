'use strict';
'require view';
'require jianguoyun.kit as kit';
'require ui';

/*
 * `list` 的输出是两段，每段一个表头 + 文件名列表：
 *   === 轻量备份 ===
 *   OpenWrt_light_20261130.tar.gz
 *   === 全量备份 ===
 */
function parse(text) {
	var cur = null, out = { light: [], full: [] };

	(text || '').split(/\r?\n/).forEach(function (raw) {
		var t = raw.trim();
		if (!t) return;
		if (/^===\s*轻量备份/.test(t)) { cur = 'light'; return; }
		if (/^===\s*全量备份/.test(t)) { cur = 'full'; return; }
		if (!cur) return;
		if (/^无法获取/.test(t)) return;
		if (/\s/.test(t)) return;          /* 任何带空格的都不是文件名 */
		out[cur].push(t);
	});

	return out;
}

var MODE = [
	[ 'system_only', '只恢复系统配置（推荐）', '恢复 /etc 配置；默认跳过登录、SSH 和当前 WebDAV 配置' ],
	[ 'system_plugins', '配置 + 插件（联网安装）', '恢复配置后按包名重新 opkg/apk 安装，需要联网' ],
	[ 'full_offline', '完整离线恢复', '用备份里的安装包装回插件；只恢复自己生成的备份' ]
];

return view.extend({
	load: function () {
		return kit.exec([ 'list' ]).then(parse).catch(function (err) {
			return { light: [], full: [], error: (err && err.message) || '无法获取云端备份列表' };
		});
	},

	render: function (lists) {
		var self = this;

		function table(type, files, title) {
			if (!files.length)
				return kit.card({ title: title }, [ kit.empty('云端没有找到这类备份') ]);

			return kit.card({ title: title }, [
				E('table', { 'class': 'table', 'style': 'margin:0' }, [
					E('tr', { 'class': 'tr table-titles' }, [
						E('th', { 'class': 'th' }, [ '文件' ]),
						E('th', { 'class': 'th', 'style': 'width:180px' }, [ '操作' ])
					])
				].concat(files.map(function (f) {
					return E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td' }, [ E('code', { 'style': 'font-size:12px' }, [ f ]) ]),
						E('td', { 'class': 'td' }, [
							E('button', {
								'class': 'cbi-button cbi-button-action',
								'style': 'margin-right:6px',
								'click': function (ev) { ev.preventDefault(); self.pickPlugin(type, f); }
							}, [ '看内容' ]),
							E('button', {
								'class': 'cbi-button cbi-button-apply',
								'click': function (ev) { ev.preventDefault(); self.pickMode(type, f); }
							}, [ '恢复' ])
						])
					]);
				})))
			]);
		}

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ '云端恢复' ]),

			lists.error
				? kit.note('获取备份列表失败：' + lists.error, 'err')
				: '',

			E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px' }, [
				kit.btn({
					label: '刷新列表', tone: 'action', busyText: '刷新中…',
					run: function () { return Promise.resolve().then(function () { location.reload(); }); }
				})
			]),

			kit.note('恢复会覆盖当前配置，恢复前脚本会自动打一份快照到 /etc/jianguoyun-backup/snapshots，' +
			         '出问题可以用快照回退。为确保还能登录，默认不恢复 /etc/passwd、/etc/shadow、' +
			         'SSH host key 和当前 WebDAV 配置。', 'warn'),

			table('light', lists.light || [], '轻量备份'),
			table('full', lists.full || [], '全量备份')
		]);
	},

	pickPlugin: function (type, file) {
		kit.exec([ 'list_plugins', type, file ]).then(function (out) {
			kit.showText('包内插件 · ' + file, out);
		}).catch(function (err) {
			kit.notify('err', '读取包内插件失败：' + ((err && err.message) || err));
		});
	},

	pickMode: function (type, file) {
		var mode = kit.selectInput({ value: 'system_only' },
			MODE.map(function (m) { return [ m[0], m[1] ]; }));

		var hint = E('div', { 'style': 'font-size:12px;opacity:.65;margin-top:6px' },
			[ MODE[0][2] ]);

		mode.addEventListener('change', function () {
			MODE.forEach(function (m) {
				if (m[0] === mode.value) hint.textContent = m[2];
			});
		});

		ui.showModal('恢复 ' + file, [
			E('p', { 'style': 'margin:0 0 12px;font-size:13px;opacity:.8' }, [
				'文件 ', E('code', {}, [ file ])
			]),
			kit.field('恢复方式', mode),
			hint,
			E('div', { 'class': 'right', 'style': 'margin-top:18px' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, [ '取消' ]),
				' ',
				kit.btn({
					label: '开始恢复', tone: 'apply', busyText: '恢复中，别断电…',
					run: function () {
						return kit.exec([ 'restore', type, file, mode.value ]).then(function (out) {
							ui.hideModal();
							/* 老版本后端只把过程写进日志文件，stdout 可能是空的 */
							kit.showText('恢复结果',
								out || '恢复命令已执行完成。详细过程见「日志」页。');
						});
					},
					fail: function (err) {
						ui.hideModal();
						kit.showText('恢复失败', (err && err.message) || String(err));
					}
				})
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
