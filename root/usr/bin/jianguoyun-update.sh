#!/bin/sh
#
# 坚果云备份 - 在线更新
#
# 用法：
#   jianguoyun-update.sh status                     看本地版本和包格式，不联网
#   jianguoyun-update.sh check                      联网查最新版本
#   jianguoyun-update.sh install <文件> <sha256> <大小>
#
# 更新源默认走 jsDelivr 的三个域名（gcore / fastly / cdn），都拿不到时
# 再试一次 gh-proxy 反代。想换源就设 UPDATE_BASE，比如指向自己的反代：
#   UPDATE_BASE=https://example.com/gh/luanmuc/luci-app-jianguoyun-backup@main/dist
#
# 包一定要过 sha256 校验才会装，校验不过直接删掉退出。

set -u

PKG=luci-app-jianguoyun-backup
REPO=luanmuc/luci-app-jianguoyun-backup
DIST_DIR=/tmp/jianguoyun-update

MIRRORS="gcore.jsdelivr.net fastly.jsdelivr.net cdn.jsdelivr.net"

log() { echo "$*"; }
err() { echo "$*" >&2; }

# ---------------------------------------------------------------- 本地状态

pkg_format() {
	if [ -f /lib/apk/db/installed ] && command -v apk >/dev/null 2>&1; then
		echo apk
	else
		echo ipk
	fi
}

local_version() {
	_v=

	if [ -f /usr/lib/opkg/status ]; then
		_v=$(awk -v p="$PKG" '
			$1 == "Package:" { cur = $2 }
			cur == p && $1 == "Version:" { print $2; exit }
		' /usr/lib/opkg/status)
	fi

	if [ -z "$_v" ] && [ -f /lib/apk/db/installed ]; then
		_v=$(awk -v p="$PKG" '
			/^P:/ { cur = substr($0, 3) }
			cur == p && /^V:/ { print substr($0, 3); exit }
		' /lib/apk/db/installed)
	fi

	if [ -z "$_v" ] && command -v opkg >/dev/null 2>&1; then
		_v=$(opkg list-installed "$PKG" 2>/dev/null | awk '{ print $3; exit }')
	fi

	echo "$_v"
}

# ---------------------------------------------------------------- 网络

fetch() {
	# fetch <url> <输出文件>
	# 固件里一般有 curl；万一没有（精简版固件），退到 uclient-fetch / wget
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL --connect-timeout 6 --retry 2 --retry-delay 2 \
			--max-time 120 -o "$2" "$1" 2>/dev/null
		return $?
	fi
	if command -v uclient-fetch >/dev/null 2>&1; then
		uclient-fetch -q -O "$2" "$1" 2>/dev/null
		return $?
	fi
	if command -v wget >/dev/null 2>&1; then
		wget -q -O "$2" "$1" 2>/dev/null
		return $?
	fi
	return 1
}

# 依次试各个源，成功就把「实际用的基址」打到 stdout
fetch_manifest() {
	_fmt=$1
	_out=$2

	if [ -n "${UPDATE_BASE:-}" ]; then
		if fetch "$UPDATE_BASE/manifest-$_fmt.json" "$_out"; then
			echo "$UPDATE_BASE"
			return 0
		fi
		err "从自定义源 $UPDATE_BASE 取 manifest 失败"
		return 1
	fi

	for _m in $MIRRORS; do
		_base="https://$_m/gh/$REPO@main/dist"
		if fetch "$_base/manifest-$_fmt.json" "$_out"; then
			echo "$_base"
			return 0
		fi
	done

	_base="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/main/dist"
	if fetch "$_base/manifest-$_fmt.json" "$_out"; then
		echo "$_base"
		return 0
	fi

	return 1
}

json_val() {
	# json_val <键> <文件>
	sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$2" | head -1
}

json_num() {
	sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$2" | head -1
}


# 版本比较：ver_gt A B，A 比 B 新时返回 0。
# 只处理 OpenWrt 常见的 x.y.z-rN 形式；认不出来的版本号由调用方兜底处理。
# 目的是别让本地自己编的高版本被「更新」成 CDN 上的低版本。
ver_gt() {
	awk -v a="$1" -v b="$2" 'BEGIN {
		if (a !~ /^[0-9]+(\.[0-9]+)*(-r[0-9]+)?$/ || b !~ /^[0-9]+(\.[0-9]+)*(-r[0-9]+)?$/)
			exit 1
		split(a, A, "-r"); split(b, B, "-r")
		na = split(A[1], X, "."); nb = split(B[1], Y, ".")
		n = (na > nb ? na : nb)
		for (i = 1; i <= n; i++) {
			x = (i <= na ? X[i] + 0 : 0)
			y = (i <= nb ? Y[i] + 0 : 0)
			if (x > y) exit 0
			if (x < y) exit 1
		}
		ra = (A[2] == "" ? 0 : A[2] + 0)
		rb = (B[2] == "" ? 0 : B[2] + 0)
		if (ra > rb) exit 0
		exit 1
	}'
}

# ---------------------------------------------------------------- 动作

cmd_status() {
	echo "installed=$(local_version)"
	echo "pkgfmt=$(pkg_format)"
	echo "repo=$REPO"
	if [ -n "${UPDATE_BASE:-}" ]; then
		echo "source=$UPDATE_BASE"
	else
		echo "source=jsdelivr"
	fi
}

cmd_check() {
	_fmt=$(pkg_format)
	_local=$(local_version)
	_dir=${DIST_DIR}
	mkdir -p "$_dir" || { err "无法创建临时目录 $_dir"; exit 1; }

	_man="$_dir/manifest-$_fmt.json"
	_base=$(fetch_manifest "$_fmt" "$_man") || {
		err "更新源全部不可达（jsDelivr 三域名 + gh-proxy 都试过了）"
		exit 1
	}

	_ver=$(json_val version "$_man")
	_file=$(json_val file "$_man")
	_sha=$(json_val sha256 "$_man")
	_size=$(json_num size "$_man")

	if [ -z "$_ver" ] || [ -z "$_file" ] || [ -z "$_sha" ]; then
		err "manifest 内容不完整：$(head -c 200 "$_man")"
		exit 1
	fi

	echo "installed=$_local"
	echo "latest=$_ver"
	echo "file=$_file"
	echo "sha256=$_sha"
	echo "size=$_size"
	echo "base=$_base"
	if [ -z "$_local" ]; then
		echo "update=yes"
	elif [ "$_ver" = "$_local" ]; then
		echo "update=no"
	elif ver_gt "$_ver" "$_local"; then
		echo "update=yes"
	elif ver_gt "$_local" "$_ver"; then
		# 本地版本比 CDN 还新（自己编的包），不提示更新，避免降级
		echo "update=no"
	else
		# 版本号不是标准形式，比不了就按「不一样就是有更新」处理
		echo "update=yes"
	fi
}

cmd_install() {
	_file=${1:-}
	_sha=${2:-}
	_size=${3:-0}

	[ -n "$_file" ] && [ -n "$_sha" ] || { err "用法: selfupdate.sh install <文件> <sha256> <大小>"; exit 1; }
	case "$_file" in
		-*|*/*|*..*|*[!A-Za-z0-9._-]*) err "文件名不合法：$_file"; exit 1 ;;
	esac

	_fmt=$(pkg_format)
	_dir=${DIST_DIR}
	mkdir -p "$_dir" || { err "无法创建临时目录 $_dir"; exit 1; }
	_pkg="$_dir/$_file"

	_base=$(fetch_manifest "$_fmt" "$_dir/manifest-$_fmt.json") || {
		err "更新源全部不可达，安装中止"
		exit 1
	}
	_man_sha=$(json_val sha256 "$_dir/manifest-$_fmt.json")
	if [ "$_man_sha" != "$_sha" ]; then
		err "manifest 里的 sha256 与界面传来的不一致，安装中止"
		exit 1
	fi

	log "下载 $_base/$_file"
	rm -f "$_pkg"
	if ! fetch "$_base/$_file" "$_pkg"; then
		err "下载失败：$_base/$_file"
		exit 1
	fi

	_got=$(sha256sum "$_pkg" 2>/dev/null | awk '{ print $1 }')
	if [ "$_got" != "$_sha" ]; then
		rm -f "$_pkg"
		err "sha256 校验不通过（期望 $_sha，实际 ${_got:-空}），已删除下载的文件"
		exit 1
	fi

	if [ "$_size" -gt 0 ] 2>/dev/null; then
		_actual=$(wc -c < "$_pkg" | tr -d ' ')
		if [ "$_actual" != "$_size" ]; then
			rm -f "$_pkg"
			err "文件大小不对（期望 $_size，实际 $_actual），已删除"
			exit 1
		fi
	fi

	log "校验通过，开始安装"
	case "$_fmt" in
		apk)
			apk add --allow-untrusted --force-overwrite "$_pkg" 2>&1 || {
				err "apk 安装失败"
				exit 1
			}
			;;
		*)
			opkg install --force-reinstall "$_pkg" 2>&1 || {
				err "opkg 安装失败"
				exit 1
			}
			;;
	esac

	# 装完清 LuCI 的索引/模块缓存，不然页面还会拿旧的 js
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null

	echo "installed_now=$(local_version)"
	echo "done=yes"
}

case "${1:-status}" in
	status) cmd_status ;;
	check) cmd_check ;;
	install) shift; cmd_install "$@" ;;
	*) err "未知动作：$1"; err "可用：status | check | install <文件> <sha256> <大小>"; exit 1 ;;
esac
