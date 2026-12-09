'use strict';
'require view';
'require uci';
'require jianguoyun.kit as kit';

var PKG = 'jianguoyun-backup';
var OFFSET = 47;
var PREFIX = '{v2}';

var WEEK = [ [ '0', '周日' ], [ '1', '周一' ], [ '2', '周二' ], [ '3', '周三' ],
             [ '4', '周四' ], [ '5', '周五' ], [ '6', '周六' ] ];

/*
 * 密码在 UCI 里存 {v2}<base64>：每个字符 +47，超过 126 就减 94 绕回可打印区。
 * 和后端 encrypt_password 完全一致，只是让配置文件里不是明文，不是加密。
 */
function obfuscate(plain) {
	if (!plain) return '';
	var buf = '';
	for (var i = 0; i < plain.length; i++) {
		var code = plain.charCodeAt(i);
		/* 后端用 printf "%d" 逐字节处理，中文/emoji 这类多字节字符会算错，
		 * btoa 也会直接抛 InvalidCharacterError，所以这里先给出人话错误。 */
		if (code < 32 || code > 126)
			throw new Error('应用密码里不能有中文或其他非 ASCII 字符，坚果云的应用密码是字母加数字');
		var a = code + OFFSET;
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
		var storage = kit.selectInput({ value: g('backup_storage', 'tmp') },
			[ [ 'tmp', '/tmp（重启丢失）' ], [ 'permanent', '/etc（重启保留）' ] ]);
		var tlsInsecure = E('input', { 'type': 'checkbox' });
		if (g('tls_insecure', '0') === '1') tlsInsecure.checked = true;
		var fullScope = kit.selectInput({ value: g('full_backup_scope', 'plugins') },
			[ [ 'plugins', '仅插件及依赖（推荐）' ], [ 'all', '所有已安装包（体积很大）' ] ]);

		/* 一块定时：启用 / 频率 / 时间 / 星期或几号，collect() 把值交回给保存逻辑 */
		function cronSection(name, title, desc) {
			var en = E('input', { 'type': 'checkbox' });
			if (gn(name, 'enabled', '0') === '1') en.checked = true;

			var sch = kit.selectInput({ value: gn(name, 'schedule', 'daily') },
				[ [ 'daily', '每天' ], [ 'weekly', '每周' ], [ 'monthly', '每月' ] ]);

			var time = kit.textInput({ value: gn(name, 'time', '03:00'), width: 120 });

			var daySel = kit.selectInput({ value: gn(name, 'day', '0') }, WEEK);

			var monthSel = kit.selectInput({ value: gn(name, 'day_month', '1') },
				Array.apply(null, Array(28)).map(function (_, i) {
					return [ String(i + 1), (i + 1) + ' 号' ];
				}));

			var dayField   = kit.field('星期', daySel);
			var monthField = kit.field('每月几号', monthSel);

			function sync() {
				dayField.style.display   = (sch.value === 'weekly')  ? '' : 'none';
				monthField.style.display = (sch.value === 'monthly') ? '' : 'none';
			}
			sch.addEventListener('change', sync);
			sync();

			var node = kit.card({ title: title, desc: desc }, [
				kit.field('启用', E('label', { 'style': 'display:inline-flex;gap:6px;align-items:center;font-size:13px' },
					[ en, '按下面的时间自动跑' ])),
				kit.field('频率', sch),
				dayField,
				monthField,
				kit.field('时间', time, '24 小时制，例如 03:00')
			]);

			return {
				node: node,
				collect: function () {
					var t = time.value.trim();
					if (en.checked && !/^([01]?\d|2[0-3]):[0-5]\d$/.test(t))
						throw new Error(title + '：时间要写成 03:00 这种格式');

					return [
						[ name, 'enabled', en.checked ? '1' : '0' ],
						[ name, 'schedule', sch.value ],
						[ name, 'time', t || '03:00' ],
						[ name, 'day', daySel.value ],
						[ name, 'day_month', monthSel.value ]
					];
				}
			};
		}

		var light = cronSection('light_backup', '轻量备份定时',
			'只备份 /etc 下的配置，几十 KB，适合每天跑。');
		var full = cronSection('full_backup', '全量备份定时',
			'额外打包插件安装包。默认只打包非核心插件，体积大，建议每周一次。');

		/*
		 * 结果区：保存和测试的结果都留在这块，不再只弹一次性通知——
		 * 顶部的通知关掉就没了，用户会不知道到底成没成。
		 */
		var resultBox = E('div', { 'style': 'margin-top:12px' });

		function showResult(what, ok, text) {
			var d = new Date();
			var ts = [ d.getHours(), d.getMinutes(), d.getSeconds() ].map(function (n) {
				return (n < 10 ? '0' : '') + n;
			}).join(':');

			resultBox.innerHTML = '';
			resultBox.appendChild(E('div', {
				'style': 'display:flex;gap:8px;align-items:center;margin-bottom:6px'
			}, [
				kit.badge(ok ? '成功' : '失败', ok ? 'ok' : 'err'),
				E('span', { 'style': 'font-size:12px;opacity:.65' }, [ what + ' · ' + ts ])
			]));
			resultBox.appendChild(E('pre', {
				'style': 'margin:0;max-height:260px;overflow:auto;font-size:12px;white-space:pre-wrap;' +
				         'background:rgba(0,0,0,.04);padding:10px;border-radius:6px'
			}, [ text || '（无输出）' ]));
		}

		function saveAll() {
			var fields = [
				[ 'global', 'webdav_url', url.value.trim() ],
				[ 'global', 'username', user.value.trim() ],
				[ 'global', 'remote_root', root.value.trim() ],
				[ 'global', 'max_remote_backups', maxRemote.value.trim() ],
				[ 'global', 'max_local_backups', maxLocal.value.trim() ],
				[ 'global', 'keep_local_backup', keepLocal.value ],
				[ 'global', 'backup_storage', storage.value ],
				[ 'global', 'tls_insecure', tlsInsecure.checked ? '1' : '0' ],
				[ 'global', 'full_backup_scope', fullScope.value ]
			];

			if (!fields[0][2]) throw new Error('服务器地址不能为空');
			if (!fields[2][2]) fields[2][2] = 'OpenWrt_Backup';

			[ maxRemote, maxLocal ].forEach(function (el, i) {
				var v = el.value.trim();
				if (!/^\d+$/.test(v) || +v < 1 || +v > 100)
					throw new Error((i ? '本地' : '云端') + '保留份数要填 1-100 的整数');
			});

			var all = fields
				.concat(light.collect())
				.concat(full.collect());

			all.forEach(function (f) { uci.set(PKG, f[0], f[1], f[2]); });

			/* 密码单独处理：只有填了才覆盖，空着表示保持原值 */
			if (pass.value) {
				uci.set(PKG, 'global', 'password', obfuscate(pass.value));
			}

			/*
			 * 客户端 uci 没有 commit()，save() 只是把改动推给 ubus 暂存，
			 * 真正落盘要 apply()（内部 uci commit + 回滚保护，成功后自动 confirm）。
			 * 以前这里写 uci.commit(PKG)，在 LuCI 上必然抛 TypeError。
			 */
			return uci.save().then(function () { return uci.apply(30); });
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
				kit.field('本地最多保留', maxLocal, '只统计本地 .tar.gz，不含 .md5'),
				kit.field('本地副本', keepLocal, '是否在路由器上再留一份'),
				kit.field('本地副本位置', storage, 'tmp 重启丢失；permanent 放 /etc，重启保留'),
				kit.field('全量备份范围', fullScope, 'plugins 只打包非核心包，all 会包含系统包')
			]),

			kit.card({ title: '连接安全' }, [
				kit.field('跳过 TLS 证书校验', E('label', {
					'style': 'display:inline-flex;gap:6px;align-items:center;font-size:13px'
				}, [ tlsInsecure, '仅当固件 CA 证书不全、连接报证书错误时临时开启' ]),
					'默认关闭。开启后不再验证服务器证书，备份凭据可能被中间人截获。')
			]),

			light.node,
			full.node,

			kit.card({ title: '保存' }, [
				kit.note('「写入定时任务」会先保存当前设置，再把上面的时间同步到 crontab；' +
				         '只点「保存设置」不会改已有定时。', 'info'),
				E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap;margin-top:10px' }, [
					kit.btn({
						label: '保存设置', tone: 'apply', busyText: '保存中…',
						run: function () {
							return saveAll().then(function () {
								kit.notify('ok', '设置已保存');
								showResult('保存设置', true, '配置已写入 /etc/config/' + PKG);
							});
						},
						fail: function (err) {
							showResult('保存设置', false, (err && err.message) || String(err));
						}
					}),
					kit.btn({
						label: '测试连接', tone: 'action', busyText: '测试中，最长约 1 分钟…',
						run: function () {
							/* 测试连接前先保存，否则测的是旧配置，用户会以为新配置可用。 */
							return saveAll().catch(function (err) {
								throw new Error('保存配置失败，测试没执行：' + ((err && err.message) || err));
							}).then(function () {
								return kit.exec([ 'test' ]);
							});
						},
						done: function (out) {
							showResult('连接测试', true, out);
							kit.notify('ok', '连接测试通过');
						},
						fail: function (err) {
							showResult('连接测试', false, (err && err.message) || String(err));
						}
					}),
					kit.btn({
						label: '写入定时任务', tone: 'action', busyText: '写入中…',
						desc: '先保存设置，再把上面两个定时写进 crontab',
						run: function () {
							/* 先保存，避免用户改了时间但 crontab 仍写旧值。 */
							return saveAll().then(function () {
								return kit.exec([ 'setup_cron' ]);
							}).then(function (out) {
								kit.notify('ok', '设置已保存，定时任务已更新');
								showResult('写入定时任务', true, out);
								return out;
							});
						},
						fail: function (err) {
							showResult('写入定时任务', false, (err && err.message) || String(err));
						}
					})
				]),
				resultBox
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
