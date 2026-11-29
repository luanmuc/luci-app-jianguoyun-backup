'use strict';
'require view';
'require uci';
'require jianguoyun.kit as kit';

var PKG = 'jianguoyun-backup';
var OFFSET = 47;
var PREFIX = '{v2}';

/*
 * 密码在 UCI 里存 {v2}<base64>：每个字符 +47，超过 126 就减 94 绕回可打印区。
 * 和后端 decrypt_password 完全一致，只是让配置文件里不是明文，不是加密。
 */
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
		return uci.load(PKG);
	},

	render: function () {
		function g(k, d) {
			var v = uci.get(PKG, 'global', k);
			return (v == null || v === '') ? (d || '') : v;
		}
		function gn(sec, k, d) {
			var v = uci.get(PKG, sec, k);
			return (v == null || v === '') ? (d || '') : v;
		}

		var hasPass = !!uci.get(PKG, 'global', 'password');

		var url   = kit.textInput({ value: g('webdav_url', 'https://dav.jianguoyun.com/dav/') });
		var user  = kit.textInput({ value: g('username') });
		var pass  = kit.textInput({ password: true,
		                            placeholder: hasPass ? '已设置，留空则不修改' : '坚果云「安全选项」里生成的应用密码' });
		var root  = kit.textInput({ value: g('remote_root', 'OpenWrt_Backup') });

		var maxRemote = kit.textInput({ value: g('max_remote_backups', '10'), width: 120 });
		var maxLocal  = kit.textInput({ value: g('max_local_backups', '5'), width: 120 });
		var keepLocal = kit.selectInput({ value: g('keep_local_backup', '0') },
			[ [ '0', '不保留，只传云端' ], [ '1', '本地也留一份' ] ]);

		function cronSection(name, title, desc) {
			var en = E('input', { 'type': 'checkbox' });
			if (gn(name, 'enabled', '0') === '1') en.checked = true;

			var sch = kit.selectInput({ value: gn(name, 'schedule', 'daily') },
				[ [ 'daily', '每天' ], [ 'weekly', '每周' ], [ 'monthly', '每月' ] ]);
			var time = kit.textInput({ value: gn(name, 'time', '03:00'), width: 120 });

			return kit.card({ title: title, desc: desc }, [
				kit.field('启用', E('label', { 'style': 'display:inline-flex;gap:6px;align-items:center;font-size:13px' },
					[ en, '按下面的时间自动跑' ])),
				kit.field('频率', sch),
				kit.field('时间', time, '24 小时制，例如 03:00'),
				E('div', { 'style': 'display:none' }, [
					E('span', { 'data-name': name })
				])
			]);
		}

		function saveAll() {
			var fields = [
				[ 'global', 'webdav_url', url.value.trim() ],
				[ 'global', 'username', user.value.trim() ],
				[ 'global', 'remote_root', root.value.trim() ],
				[ 'global', 'max_remote_backups', maxRemote.value.trim() ],
				[ 'global', 'max_local_backups', maxLocal.value.trim() ],
				[ 'global', 'keep_local_backup', keepLocal.value ]
			];

			if (!fields[0][2]) throw new Error('服务器地址不能为空');
			if (!fields[2][2]) fields[2][2] = 'OpenWrt_Backup';

			fields.forEach(function (f) { uci.set(PKG, f[0], f[1], f[2]); });

			/* 密码单独处理：只有填了才覆盖，空着表示保持原值 */
			if (pass.value) {
				uci.set(PKG, 'global', 'password', obfuscate(pass.value));
			}

			return uci.save().then(function () { return uci.commit(PKG); });
		}

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ '坚果云备份' ]),

			kit.card({
				title: 'WebDAV 连接',
				desc: '坚果云网页版「账户信息 → 安全选项 → 添加应用」生成的就是这里的密码，不是你登录密码。'
			}, [
				kit.field('服务器地址', url),
				kit.field('账号', user, '通常是邮箱'),
				kit.field('应用密码', pass),
				kit.field('远程目录', root, '会在坚果云里建这个目录，下面分 light/ 和 full/')
			]),

			kit.card({ title: '保留策略' }, [
				kit.field('云端最多保留', maxRemote, '超出后自动删最旧的'),
				kit.field('本地最多保留', maxLocal),
				kit.field('本地副本', keepLocal, '本地副本放在 /etc/jianguoyun-backup/local')
			]),

			cronSection('light_backup', '轻量备份定时',
				'只备份 /etc 下的配置，几十 KB，适合每天跑。'),

			cronSection('full_backup', '全量备份定时',
				'额外打包已安装插件的安装包，体积大，建议每周一次。'),

			kit.card({ title: '保存' }, [
				E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap' }, [
					kit.btn({
						label: '保存设置', tone: 'apply', busyText: '保存中…',
						run: function () {
							return saveAll().then(function () {
								kit.notify('ok', '设置已保存');
							});
						}
					}),
					kit.btn({
						label: '测试连接', tone: 'action', busyText: '测试中…',
						done: function (out) { kit.showText('连接测试', out); },
						run: function () { return kit.exec([ 'test' ]); }
					}),
					kit.btn({
						label: '写入定时任务', tone: 'action', busyText: '写入中…',
						desc: '保存后点一次，把上面两个定时写进 crontab',
						run: function () {
							return kit.exec([ 'setup_cron' ]).then(function (out) {
								kit.notify('ok', '定时任务已更新');
								return out;
							});
						}
					})
				])
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
