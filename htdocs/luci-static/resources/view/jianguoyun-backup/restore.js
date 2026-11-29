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

/*
 * `list` 输出分两段：
 *   === 轻量备份 ===
 *   <文件名>  <大小>  <时间>
 *   === 全量备份 ===
 */
function parseList(text) {
	var cur = null;
	var out = { light: [], full: [] };

	(text || '').split(/\r?\n/).forEach(function (line) {
		var t = line.trim();
		if (!t) return;

		if (/^===\s*轻量备份/.test(t)) { cur = 'light'; return; }
		if (/^===\s*全量备份/.test(t)) { cur = 'full'; return; }

		if (!cur) return;
		if (/^无法获取/.test(t)) return;

		/* 跳过 webdav_list 的表头行 */
		if (/^(文件名|Name|total|总计)/i.test(t)) return;

		/* webdav_list 只回文件名，一行一个，没有大小和时间 */
		out[cur].push({ name: t });
	});

	return out;
}

return view.extend({
	load: function () {
		return run([ 'list' ]).then(function (r) { return parseList(r.out); });
	},

	render: function (lists) {
		var self = this;
		var light = lists.light || [];
		var full = lists.full || [];

		function table(rows, type) {
			if (!rows.length)
				return E('p', {}, [ _('没有找到备份文件。') ]);

			return E('table', { 'class': 'table cbi-section-table' }, [
				E('tr', { 'class': 'tr table-titles' }, [
					E('th', { 'class': 'th' }, [ _('文件') ]),
					E('th', { 'class': 'th' }, [ _('操作') ])
				]),
				rows.map(function (r) {
					return E('tr', { 'class': 'tr' }, [
						E('td', { 'class': 'td' }, [ E('code', {}, [ r.name ]) ]),
						E('td', { 'class': 'td' }, [
							E('button', {
								'class': 'cbi-button cbi-button-apply',
								'click': ui.createHandlerFn(self, function () {
									return self.openRestore(type, r.name);
								})
							}, [ _('恢复…') ]),
							' ',
							E('button', {
								'class': 'cbi-button cbi-button-action',
								'click': ui.createHandlerFn(self, function () {
									return run([ 'list_plugins', type, r.name ]).then(function (res) {
										ui.showModal(_('包内插件 ') + r.name, [
											E('pre', { 'style': 'max-height:60vh;overflow:auto;font-size:12px' }, [ res.out || _('无内容') ]),
											E('div', { 'class': 'right' }, [
												E('button', { 'class': 'btn', 'click': ui.hideModal }, [ _('关闭') ])
											])
										]);
									});
								})
							}, [ _('看内容') ])
						])
					]);
				})
			]);
		}

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ _('云端备份') ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				_('恢复会覆盖当前配置。系统类恢复完成后通常需要重启，插件二进制恢复需要设备架构一致。')
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('轻量备份') ]),
				table(light, 'light')
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ _('全量备份') ]),
				table(full, 'full')
			])
		]);
	},

	openRestore: function (type, filename) {
		var mode = E('select', { 'class': 'cbi-input-select' }, [
			E('option', { 'value': 'system_only' }, [ _('只恢复系统配置（推荐）') ]),
			E('option', { 'value': 'system_plugins' }, [ _('系统配置 + 插件（联网装依赖）') ]),
			E('option', { 'value': 'full_offline' }, [ _('完整离线恢复（含插件二进制）') ])
		]);

		var self = this;

		ui.showModal(_('恢复备份'), [
			E('p', {}, [ E('code', {}, [ filename ]) ]),
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, [ _('方式') ]),
				E('div', { 'class': 'cbi-value-field' }, [ mode ])
			]),
			E('p', { 'class': 'cbi-value-description' }, [
				_('恢复过程中会停止相关服务，请不要关闭页面或断电。')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, [ _('取消') ]),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-apply',
					'click': function () {
						var m = mode.value;
						return run([ 'restore', type, filename, m ]).then(function (res) {
							ui.hideModal();
							ui.showModal(_('恢复结果'), [
								E('pre', { 'style': 'max-height:60vh;overflow:auto;font-size:12px' }, [ res.out || _('无输出') ]),
								E('div', { 'class': 'right' }, [
									E('button', {
										'class': 'btn',
										'click': function () { ui.hideModal(); location.reload(); }
									}, [ _('关闭') ])
								])
							]);
						});
					}
				}, [ _('开始恢复') ])
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
