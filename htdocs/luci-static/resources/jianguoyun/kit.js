'use strict';
'require baseclass';
'require fs';
'require ui';

/* jianguoyun-backup 的界面组件：卡片、徽章、带忙碌态的按钮、进度条。 */

var TONE = {
	ok:    { fg: '#1b5e20', bg: '#e8f5e9', bd: '#a5d6a7' },
	warn:  { fg: '#e65100', bg: '#fff3e0', bd: '#ffcc80' },
	err:   { fg: '#b71c1c', bg: '#ffebee', bd: '#ef9a9a' },
	info:  { fg: '#0d47a1', bg: '#e3f2fd', bd: '#90caf9' },
	muted: { fg: '#546e7a', bg: '#eceff1', bd: '#cfd8dc' }
};

function toneOf(t) { return TONE[t] || TONE.muted; }

function badge(text, tone) {
	var c = toneOf(tone);
	if (!text) return E('span', {}, [ '—' ]);
	return E('span', {
		'style': 'display:inline-block;padding:1px 8px;border-radius:10px;font-size:12px;' +
		         'line-height:18px;white-space:nowrap;color:' + c.fg + ';background:' + c.bg +
		         ';border:1px solid ' + c.bd
	}, [ text ]);
}

function card(opts, children) {
	opts = opts || {};
	var head = null;

	if (opts.title) {
		head = E('div', {
			'style': 'display:flex;align-items:baseline;justify-content:space-between;' +
			         'gap:12px;margin-bottom:10px;flex-wrap:wrap'
		}, [
			E('div', {}, [
				E('h3', { 'style': 'margin:0;font-size:15px' }, [ opts.title ]),
				opts.desc ? E('div', { 'style': 'margin-top:4px;font-size:12px;opacity:.68;line-height:1.6' },
					[ opts.desc ]) : ''
			]),
			opts.actions ? E('div', { 'style': 'display:flex;gap:8px;flex-wrap:wrap' }, opts.actions) : ''
		]);
	}

	return E('div', {
		'class': 'cbi-section',
		'style': 'border:1px solid rgba(0,0,0,.08);border-radius:8px;padding:14px 16px;margin-bottom:14px'
	}, [ head, E('div', {}, children || []) ]);
}

function kv(rows) {
	return E('table', { 'class': 'table', 'style': 'margin:0' }, (rows || []).map(function (r) {
		if (!r) return '';
		return E('tr', { 'class': 'tr' }, [
			E('td', { 'class': 'td', 'style': 'width:34%;opacity:.7;font-size:13px' }, [ r[0] ]),
			E('td', { 'class': 'td', 'style': 'font-size:13px' }, [ r[1] === undefined || r[1] === '' ? '—' : r[1] ])
		]);
	}));
}

function bar(pct, tone) {
	var p = Math.max(0, Math.min(100, parseInt(pct, 10) || 0));
	var c = tone ? toneOf(tone) : TONE.info;
	return E('div', { 'style': 'height:8px;border-radius:4px;background:rgba(0,0,0,.08);overflow:hidden' }, [
		E('div', { 'style': 'height:100%;width:' + p + '%;background:' + c.fg + ';transition:width .3s' }, [])
	]);
}

function empty(text) {
	return E('p', { 'style': 'margin:8px 0;padding:18px;text-align:center;opacity:.6;font-size:13px' }, [ text ]);
}

function note(text, tone) {
	var c = toneOf(tone || 'info');
	return E('div', {
		'style': 'padding:8px 12px;border-radius:6px;font-size:13px;line-height:1.6;' +
		         'color:' + c.fg + ';background:' + c.bg + ';border:1px solid ' + c.bd + ';margin-bottom:10px'
	}, [ text ]);
}

function field(label, input, desc) {
	return E('div', { 'style': 'display:flex;gap:12px;align-items:flex-start;margin-bottom:10px;flex-wrap:wrap' }, [
		E('label', { 'style': 'flex:0 0 130px;font-size:13px;padding-top:6px;opacity:.8' }, [ label ]),
		E('div', { 'style': 'flex:1;min-width:200px' }, [
			input,
			desc ? E('div', { 'style': 'font-size:12px;opacity:.6;margin-top:4px' }, [ desc ]) : ''
		])
	]);
}

function textInput(opts) {
	opts = opts || {};
	var el = E('input', {
		'type': opts.password ? 'password' : 'text',
		'class': 'cbi-input-text',
		'placeholder': opts.placeholder || '',
		'style': 'width:100%;max-width:' + (opts.width || 380) + 'px'
	});
	if (opts.value != null) el.value = opts.value;
	return el;
}

function selectInput(opts, items) {
	return E('select', { 'class': 'cbi-input-select', 'style': 'min-width:200px' },
		(items || []).map(function (it) {
			return E('option', { 'value': it[0], 'selected': opts && opts.value === it[0] ? '' : null }, [ it[1] ]);
		}));
}

/* 按钮：确认 -> 禁用并显示忙碌文案 -> 结束恢复。
 * opts.fail(err) 会在失败时先调用，页面可以借此把错误写进常驻的结果区，
 * 不再只靠顶部那条点一下就消失的通知。 */
function btn(opts) {
	opts = opts || {};
	var label = opts.label || '确定';
	var el;

	function setBusy(on, text) {
		el.disabled = !!on;
		el.style.opacity = on ? '.6' : '';
		el.textContent = on ? (text || '处理中…') : label;
	}

	el = E('button', {
		'class': 'cbi-button cbi-button-' + (opts.tone || 'action'),
		'title': opts.desc || null,
		'click': function (ev) {
			ev.preventDefault();
			if (el.disabled) return;
			if (opts.confirm && !confirm(opts.confirm)) return;

			setBusy(true, opts.busyText);

			var p;
			try { p = opts.run(); } catch (e) { p = Promise.reject(e); }

			Promise.resolve(p).then(function (r) {
				setBusy(false);
				if (opts.done) opts.done(r);
			}).catch(function (e) {
				setBusy(false);
				if (opts.fail) {
					try { opts.fail(e); } catch (ignore) {}
				}
				notify('err', (e && e.message) || String(e));
			});
		}
	}, [ label ]);

	return el;
}

function notify(tone, msg) {
	var t = tone === 'err' ? 'danger' : (tone === 'ok' ? 'success' : (tone === 'warn' ? 'warning' : 'info'));
	ui.addNotification(null, E('p', { 'style': 'margin:0' }, [ msg ]), t);
}

function exec(args) {
	return fs.exec('/usr/bin/jianguoyun-backup.sh', args || []).then(function (res) {
		if (res.code !== 0) {
			var msg = ((res.stdout || '') + (res.stderr || '')).trim();
			throw new Error(msg || ('命令执行失败，退出码 ' + res.code));
		}
		return ((res.stdout || '') + (res.stderr || '')).trim();
	});
}

function parseKV(text) {
	var o = {};
	(text || '').split(/\r?\n/).forEach(function (l) {
		var i = l.indexOf('=');
		if (i > 0) o[l.slice(0, i)] = l.slice(i + 1);
	});
	return o;
}

function fmtSize(n) {
	var v = parseInt(n || '0', 10);
	if (!v) return '—';
	if (v < 1024) return v + ' B';
	if (v < 1048576) return (v / 1024).toFixed(1) + ' KB';
	if (v < 1073741824) return (v / 1048576).toFixed(1) + ' MB';
	return (v / 1073741824).toFixed(2) + ' GB';
}

function showText(title, text) {
	ui.showModal(title, [
		E('pre', {
			'style': 'max-height:60vh;overflow:auto;font-size:12px;white-space:pre-wrap;' +
			         'background:rgba(0,0,0,.04);padding:10px;border-radius:6px;margin:0'
		}, [ text || '（无输出）' ]),
		E('div', { 'class': 'right', 'style': 'margin-top:12px' }, [
			E('button', { 'class': 'btn', 'click': ui.hideModal }, [ '关闭' ])
		])
	]);
}

function reload(delay) {
	setTimeout(function () { location.reload(); }, delay || 900);
}

/*
 * LuCI 26.x 的模块加载器要求工厂返回值是 baseclass 子类，
 * 返回普通对象会报 "factory yields invalid constructor"。
 */
return baseclass.extend({
	badge: badge, card: card, kv: kv, bar: bar, empty: empty, note: note,
	field: field, textInput: textInput, selectInput: selectInput, btn: btn,
	notify: notify, exec: exec, parseKV: parseKV, fmtSize: fmtSize,
	showText: showText, reload: reload
});
