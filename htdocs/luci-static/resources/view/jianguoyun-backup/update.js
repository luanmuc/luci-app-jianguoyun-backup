'use strict';
'require view';
'require jianguoyun.kit as kit';
'require fs';

function run(args) {
	return fs.exec('/usr/bin/jianguoyun-update.sh', args || []).then(function (res) {
		if (res.code !== 0) {
			var msg = ((res.stdout || '') + (res.stderr || '')).trim();
			throw new Error(msg || ('命令执行失败，退出码 ' + res.code));
		}
		return ((res.stdout || '') + (res.stderr || '')).trim();
	});
}

return view.extend({
	load: function () {
		return run([ 'status' ]).then(kit.parseKV).catch(function () { return {}; });
	},

	render: function (st) {
		var state = {
			installed: st.installed || '未知',
			pkgfmt: st.pkgfmt || '—',
			file: '',
			sha256: '',
			size: '',
			base: '',
			update: ''
		};

		var resultBox = E('div', { 'style': 'margin-top:12px' });

		function line(k, v) {
			return E('div', { 'style': 'margin:2px 0' }, [
				E('span', { 'style': 'opacity:.7' }, [ k + '：' ]),
				E('span', {}, [ v ])
			]);
		}

		function showCheck(out) {
			var kv = kit.parseKV(out);
			state.file = kv.file || '';
			state.sha256 = kv.sha256 || '';
			state.size = kv.size || '';
			state.base = kv.base || '';
			state.update = kv.update || 'unknown';

			resultBox.innerHTML = '';
			resultBox.appendChild(line('最新版本', kv.latest || '—'));
			resultBox.appendChild(line('当前版本', state.installed));
			resultBox.appendChild(line('包格式', state.pkgfmt));
			resultBox.appendChild(line('更新源', state.base || '—'));
			if (state.size) resultBox.appendChild(line('包大小', Math.round(parseInt(state.size, 10) / 1024) + ' KB'));

			if (state.update === 'yes') {
				resultBox.appendChild(kit.note('发现新版本，点「立即更新」下载安装。装完页面会自动刷新。', 'info'));
				installBtn.disabled = false;
				installBtn.style.opacity = '';
			} else if (state.update === 'no') {
				resultBox.appendChild(kit.note('已经是最新版本。', 'ok'));
				installBtn.disabled = true;
				installBtn.style.opacity = '.5';
			} else if (state.update === 'local_newer') {
				resultBox.appendChild(kit.note('本地版本比更新源更新（可能是自己编译的包），已禁用自动更新，避免降级。', 'ok'));
				installBtn.disabled = true;
				installBtn.style.opacity = '.5';
			} else {
				resultBox.appendChild(kit.note('无法比较版本（版本号格式异常或更新源返回不完整），已禁用自动更新。', 'warn'));
				installBtn.disabled = true;
				installBtn.style.opacity = '.5';
			}
		}

		var checkBtn = kit.btn({
			label: '检查更新',
			tone: 'action',
			busyText: '检查中…',
			run: function () {
				/* 每次检查前先作废上一次的结果，避免拿着旧 sha 去装 */
				state.file = ''; state.sha256 = ''; state.size = '';
				installBtn.disabled = true;
				installBtn.style.opacity = '.5';
				resultBox.innerHTML = '';
				resultBox.appendChild(kit.note('正在连接更新源…', 'muted'));
				return run([ 'check' ]).catch(function (err) {
					resultBox.innerHTML = '';
					resultBox.appendChild(kit.note('检查失败：' + ((err && err.message) || err), 'err'));
					throw err;
				});
			},
			done: showCheck
		});

		var installBtn = kit.btn({
			label: '立即更新',
			tone: 'apply',
			busyText: '下载安装中…',
			confirm: '确认更新到最新版本？安装过程中 LuCI 会短暂不可用。',
			run: function () {
				if (!state.file) return Promise.reject(new Error('还没检查更新'));
				resultBox.innerHTML = '';
				resultBox.appendChild(kit.note('正在下载并校验…', 'muted'));
				return run([ 'install', state.file, state.sha256, state.size || '0' ]);
			},
			done: function (out) {
				var kv = kit.parseKV(out);
				resultBox.innerHTML = '';
				resultBox.appendChild(kit.note('更新完成，当前版本：' +
					(kv.installed_now || '已安装') + '。页面马上刷新。', 'ok'));
				kit.notify('ok', '更新完成：' + (kv.installed_now || '已安装'));
				kit.reload(1600);
			},
			fail: function (err) {
				/* 失败时别让「正在下载并校验…」一直留在页面上 */
				resultBox.innerHTML = '';
				resultBox.appendChild(kit.note('更新失败：' + ((err && err.message) || err), 'err'));
			}
		});
		installBtn.disabled = true;
		installBtn.style.opacity = '.5';

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ '插件更新' ]),

			kit.card({ title: '当前状态' }, [
				kit.kv([
					[ '插件版本', state.installed ],
					[ '包格式', state.pkgfmt ],
					[ '仓库', E('a', {
						'href': 'https://github.com/luanmuc/luci-app-jianguoyun-backup',
						'target': '_blank', 'rel': 'noopener'
					}, [ 'luanmuc/luci-app-jianguoyun-backup' ]) ]
				])
			]),

			kit.card({
				title: '在线更新',
				desc: '清单优先走 gh-proxy / ghproxy 的 raw 反代（没有 CDN 长缓存，发版后立刻可见），' +
				      '再退 jsDelivr 三个域名，最后直连 raw。下载后先做 sha256 校验再安装；' +
				      '全都不通只影响本页，不影响备份功能。'
			}, [
				E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap' }, [ checkBtn, installBtn ]),
				resultBox
			]),

			kit.card({
				title: '说明',
				desc: '更新只替换插件自己的文件，/etc/config/jianguoyun-backup 里的 WebDAV 帐号和备份计划不动。'
			}, [
				kit.note('刷固件（sysupgrade）会重建 overlay，手动装过的插件会丢，需要重装或在固件里预装。', 'warn')
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
