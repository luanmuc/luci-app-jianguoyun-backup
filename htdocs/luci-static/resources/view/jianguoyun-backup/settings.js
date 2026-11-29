'use strict';
'require view';
'require form';
'require fs';
'require ui';
'require uci';

/*
 * 密码在 UCI 里存的是 {v2}<base64>，算法和后端 shell 完全一致：
 * 每个字符 ascii+47，超过 126 就减 94 绕回可打印区，然后整串 base64。
 * 这是混淆不是加密，后端 decrypt_password 也只做反算。
 */
var OFFSET = 47;
var PREFIX = '{v2}';

function obfuscate(plain) {
	if (!plain) return '';

	var buf = '';
	for (var i = 0; i < plain.length; i++) {
		var a = plain.charCodeAt(i) + OFFSET;
		if (a > 126) a -= 94;
		buf += String.fromCharCode(a);
	}
	return PREFIX + btoa(buf);
}

return view.extend({
	load: function () {
		return uci.load('jianguoyun-backup');
	},

	render: function () {
		var hasPass = !!uci.get('jianguoyun-backup', 'global', 'password');
		var m, s, o;

		m = new form.Map('jianguoyun-backup', _('坚果云备份'),
			_('把系统配置和插件备份到坚果云 WebDAV。密码只用于 WebDAV 认证，不会被上传到别处。'));

		/* ---------- 连接 ---------- */
		s = m.section(form.NamedSection, 'global', 'global', _('WebDAV 连接'));
		s.anonymous = true;

		o = s.option(form.Value, 'webdav_url', _('服务器地址'));
		o.default = 'https://dav.jianguoyun.com/dav/';
		o.rmempty = false;
		o.placeholder = 'https://dav.jianguoyun.com/dav/';

		o = s.option(form.Value, 'username', _('账号'));
		o.rmempty = true;

		o = s.option(form.Value, 'password', _('应用密码'));
		o.password = true;
		o.rmempty = true;
		o.placeholder = hasPass ? _('已设置，留空则不修改') : _('坚果云「安全选项」里生成的应用密码');
		o.write = function (section_id, value) {
			if (!value) return;
			this.map.data.set('jianguoyun-backup', section_id, 'password', obfuscate(value));
		};
		/* 留空 = 保持原密码。不覆盖 remove 的话，rmempty 会把已有密码直接删掉。 */
		o.remove = function () {};

		o = s.option(form.Value, 'remote_root', _('远程目录'));
		o.default = 'OpenWrt_Backup';
		o.rmempty = true;

		/* ---------- 保留策略 ---------- */
		s = m.section(form.NamedSection, 'global', 'global', _('保留策略'));
		s.anonymous = true;

		o = s.option(form.Value, 'max_remote_backups', _('云端最多保留'));
		o.datatype = 'uinteger';
		o.default = '10';

		o = s.option(form.Value, 'max_local_backups', _('本地最多保留'));
		o.datatype = 'uinteger';
		o.default = '5';

		o = s.option(form.ListValue, 'keep_local_backup', _('保留本地副本'));
		o.value('0', _('不保留（只传云端）'));
		o.value('1', _('保留'));
		o.default = '0';

		/* ---------- 定时 ---------- */
		function cronSection(name, title, defSchedule, defTime) {
			var sec = m.section(form.NamedSection, name, name, title);
			sec.anonymous = true;

			var en = sec.option(form.Flag, 'enabled', _('启用'));
			en.default = '0';
			en.rmempty = true;

			var sch = sec.option(form.ListValue, 'schedule', _('频率'));
			sch.value('daily', _('每天'));
			sch.value('weekly', _('每周'));
			sch.value('monthly', _('每月'));
			sch.default = defSchedule;

			var tm = sec.option(form.Value, 'time', _('时间'));
			tm.default = defTime;
			tm.placeholder = '03:00';
			tm.rmempty = false;
			tm.validate = function (section_id, value) {
				return /^([01]\d|2[0-3]):[0-5]\d$/.test(value) ? true : _('格式应为 HH:MM');
			};

			return sec;
		}

		cronSection('light_backup', _('轻量备份（系统配置 + 插件配置）'), 'daily', '03:00');
		cronSection('full_backup', _('全量备份（含插件二进制）'), 'weekly', '04:00');

		/* ---------- 操作 ---------- */
		s = m.section(form.NamedSection, 'global', 'global', _('测试与生效'));
		s.anonymous = true;

		o = s.option(form.Button, '_test', _('测试连接'));
		o.inputstyle = 'action';
		o.inputtitle = _('测试');
		o.onclick = function () {
			return fs.exec('/usr/bin/jianguoyun-backup.sh', [ 'test' ]).then(function (res) {
				var txt = ((res.stdout || '') + (res.stderr || '')).trim();
				ui.showModal(_('连接测试'), [
					E('pre', { 'style': 'max-height:50vh;overflow:auto;font-size:12px' }, [ txt || _('无输出') ]),
					E('div', { 'class': 'right' }, [
						E('button', { 'class': 'btn', 'click': ui.hideModal }, [ _('关闭') ])
					])
				]);
			});
		};

		o = s.option(form.Button, '_cron', _('写入 cron'));
		o.inputstyle = 'apply';
		o.inputtitle = _('应用定时任务');
		o.onclick = function () {
			return fs.exec('/usr/bin/jianguoyun-backup.sh', [ 'setup_cron' ]).then(function (res) {
				var ok = res.code === 0;
				ui.addNotification(null, E('p', {}, [
					ok ? _('定时任务已更新') : (((res.stderr || '') + (res.stdout || '')).trim() || _('写入失败'))
				]), ok ? 'info' : 'danger');
			});
		};

		return m.render();
	}
});
