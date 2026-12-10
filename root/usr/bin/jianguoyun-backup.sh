#!/bin/sh
# 坚果云备份插件 - 核心脚本（增强版）
# 严格模式：遇到错误立即退出，未定义变量报错，管道失败返回非零
set -eu
# pipefail 依赖 busybox 的 ASH_BASH_COMPAT 编译选项，不是所有固件都开。
# 直接写 set -o pipefail 在没开的设备上会让脚本第一行就退出，所以先探测。
if (set -o pipefail) 2>/dev/null; then
    set -o pipefail
fi
# 备份包、日志和临时文件都可能包含 /etc/shadow、Wi-Fi 密码等敏感内容。
# 统一收紧默认权限，避免在 umask=022 的固件上生成 644 文件。
umask 077

# 仅使用系统自带工具：curl, tar, uci, md5sum, base64
# 兼容 OpenWrt 24.10/25.12

# ==================== 基础配置 ====================
CONFIG_FILE="/etc/config/jianguoyun-backup"
LOG_FILE="/etc/jianguoyun-backup/backup.log"
AUDIT_LOG="/etc/jianguoyun-backup/audit.log"
BACKUP_DIR="/tmp/jianguoyun-backup"
# 本地备份目录（根据配置动态设置）
LOCAL_BACKUP_DIR=""
# 永久存储的本地备份目录
PERMANENT_BACKUP_DIR="/etc/jianguoyun-backup/local"
# 快照存储目录（永久空间，不受 backup_storage 影响）
SNAPSHOT_STORAGE_DIR="/etc/jianguoyun-backup/snapshots"
# 快照保留数量
MAX_SNAPSHOTS=5
# 临时存储的本地备份目录
TEMP_BACKUP_DIR="/tmp/jianguoyun-backup/local"
LOCK_DIR="/var/run/jianguoyun-backup.lock"
RESTORE_DIR="/tmp/jianguoyun_restore"
SNAPSHOT_DIR="/tmp/restore_snapshot"
STATUS_FILE="/var/run/jianguoyun-backup.status"

MAX_LOG_LINES=1000
MAX_LOG_SIZE=1048576  # 1MB
MAX_AUDIT_LINES=500
MAX_IMPORT_SIZE=102400  # 配置导入文件最大 100KB
# 配置导入最小文件大小（字节）
MIN_IMPORT_SIZE=10

# ==================== 统计变量 ====================
BACKUP_START_TIME=""
BACKUP_END_TIME=""
BACKUP_FILE_COUNT=0
BACKUP_TOTAL_SIZE=0

# 解析 curl 返回码
curl_error_msg() {
    local code="$1"
    case "$code" in
        0) echo "正常完成" ;;
        1) echo "不支持的协议" ;;
        2) echo "初始化失败" ;;
        3) echo "URL格式错误" ;;
        6) echo "无法解析主机（DNS失败）" ;;
        7) echo "无法连接到主机" ;;
        28) echo "操作超时（连接或传输卡住了）" ;;
        35) echo "SSL连接错误" ;;
        56) echo "接收数据失败" ;;
        60) echo "SSL证书验证失败" ;;
        *) echo "未知错误 (代码: $code)" ;;
    esac
}

# 包管理器（自动检测）
PKG_MANAGER=""
# 配置版本号（用于配置迁移）
CONFIG_VERSION=1

DEFAULT_MAX_LOCAL_BACKUPS=5
DEFAULT_MAX_REMOTE_BACKUPS=10
DEFAULT_FULL_BACKUP_SCOPE="plugins"
DEFAULT_TLS_INSECURE="0"

# 常见插件数据目录。备份和恢复共用同一份列表，恢复时只允许写入这些目录，
# 防止异常备份包把内容写到任意 /etc/<name>。
PLUGIN_DATA_DIRS="/etc/AdGuardHome /etc/adguardhome /etc/openclash /etc/mihomo /etc/clash /etc/passwall /etc/passwall2 /etc/homeproxy /etc/shadowvpn /etc/v2ray /etc/v2raya /etc/trojan /etc/xray /etc/sing-box /etc/ssrplus /etc/mosdns /etc/smartdns /etc/aria2 /etc/transmission /etc/samba /etc/vsftpd /etc/nginx /etc/uhttpd /etc/frp /etc/tailscale /etc/zerotier"

# 核心 UCI 配置：系统配置恢复负责它们，插件配置备份/恢复不应重复覆盖。
CORE_CONFIG_FILES="network firewall dhcp system wireless dropbear uhttpd fstab"

# “仅插件”模式排除的系统/基础包。OpenWrt 没有统一的“用户插件”标记，
# 因此用保守的核心包名单过滤；用户仍可在设置里选择备份所有已安装包。
CORE_PACKAGE_PATTERN='^(base-files|busybox|ca-bundle|dnsmasq|dnsmasq-full|dropbear|firewall|firewall4|nftables|iptables|fstools|fwtool|hostapd|hostapd-common|hostapd-utils|kernel|kmod-.*|libc|libgcc|libstdcpp|libustream-.*|logd|mtd|netifd|odhcp6c|odhcpd|odhcpd-ipv6only|opkg|apk|apk-tools|apk-mbedtls|apk-openssl|ppp|ppp-mod-.*|procd|procd-seccomp|procd-ujail|rpcd|rpcd-mod-.*|swconfig|ubox|ubus|ubusd|uci|uclient-fetch|uhttpd|uhttpd-mod-.*|urandom-seed|urngd|wpad|wpad-basic|wpad-basic-mbedtls|wpad-basic-wolfssl|wpad-mbedtls|wpad-openssl|wpad-wolfssl|wifi-scripts|zlib|libjson-c|libblobmsg-json|libubox|libuci|libnl-.*|libpcap|libopenssl|libmbedtls|libustream-openssl|libustream-mbedtls)$'

# 备份大小估算相关常量
ESTIMATE_PKG_SIZE_KB=80          # 每个插件包平均大小（KB，保守估计）
ESTIMATE_DEFAULT_PKG_COUNT=100   # 默认估算的插件数量（无法统计时使用）
ESTIMATE_COMPRESS_RATIO=2        # 压缩比（原始大小/压缩后大小，即压缩后约为原始的50%）
DISK_SPACE_MARGIN=20             # 磁盘空间安全余量百分比

CURL_RETRY=2
# 传输卡死保护：服务器发到一半不再发数据、但连接一直挂着时，
# 只靠 --max-time 要等满 30 分钟才报错。--speed-limit 让 curl 在
# 连续 60 秒低于 1KB/s 时主动放弃，普通宽带备份远高于这个值。
# busybox 的 curl 可能没有这个选项，先探测再用。
CURL_STALL_OPT=""
# 注意：不能拿 `curl --help` 去 grep。curl 7.81 的简版帮助里根本没有
# --speed-limit（只有 `--help all` 才有），会探测成「不支持」。
# 直接让 curl 解析一次这两个参数最可靠：不认识就会以 2 退出。
if curl --speed-limit 1 --speed-time 1 --version >/dev/null 2>&1; then
    CURL_STALL_OPT="--speed-limit 1024 --speed-time 60"
fi
# 日志轮转检查频率（每写N条日志检查一次）
LOG_ROTATE_CHECK_INTERVAL=10
CURL_TIMEOUT=30
# TLS 证书校验默认开启。只有用户在设置里显式打开“跳过证书校验”时才追加 -k，
# 兼容 CA 证书不全的老固件，但不再作为默认行为。
CURL_SSL_OPT=""
# 上传/下载备份可能达到几百 MB，30 秒的默认超时不够用。
CURL_TRANSFER_TIMEOUT_MULT=60
# 每个进程自己的 curl 凭据配置文件，避免密码出现在 ps 的 --user 参数里。
CURL_AUTH_FILE="/tmp/jianguoyun-curl.$$"
# 重试间隔（秒）
CURL_RETRY_DELAY_SHORT=2
CURL_RETRY_DELAY_NORMAL=3
CURL_RETRY_DELAY_LONG=5

# ==================== 工具函数 ====================

# ==================== 安全验证函数 ====================

# 验证文件名安全性（防止路径遍历）
validate_filename() {
    local filename="$1"
    
    # 空文件名
    if [ -z "$filename" ]; then
        return 1
    fi
    
    # 正则验证：只允许字母、数字、下划线、点、横杠
    # 自动排除路径遍历（..、/）、命令注入（$、`、;、|、&、*）等
    if ! echo "$filename" | grep -qE '^[a-zA-Z0-9._-]+$'; then
        return 1
    fi

    # 正则本身允许点，但 "." 和 ".." 是路径段，必须单独拒绝。
    case "$filename" in
        .|..) return 1 ;;
    esac
    
    return 0
}

# 远程目录名里出现 * ? [ 时，旧的 for 循环会被 shell 当通配符展开。
# 现在 mkdir 已改为参数展开，这里仍拒绝这些字符，避免用户配置出
# 语义不明确的远程路径。
contains_glob_chars() {
    printf '%s' "$1" | grep -q '[*?]' && return 0
    printf '%s' "$1" | grep -qF '[' && return 0
    return 1
}

# 验证 1-100 的整数，供 UCI 导入和保留策略使用。
validate_uint_range() {
    local value="$1"
    local min="${2:-1}"
    local max="${3:-100}"

    case "$value" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$value" -ge "$min" ] 2>/dev/null || return 1
    [ "$value" -le "$max" ] 2>/dev/null || return 1
    return 0
}

# 恢复插件数据时只允许已知目录，避免备份包写到任意 /etc/<name>。
is_allowed_appdata_name() {
    local name="$1"
    local dir
    for dir in $PLUGIN_DATA_DIRS; do
        [ "$(basename "$dir")" = "$name" ] && return 0
    done
    return 1
}

# 核心/UCI 配置不属于“插件配置”，避免 plugin_config_only 覆盖网络/登录设置。
is_core_config_name() {
    local name="$1"
    local core
    case "$name" in
        luci*|jianguoyun-backup) return 0 ;;
    esac
    for core in $CORE_CONFIG_FILES; do
        [ "$name" = "$core" ] && return 0
    done
    return 1
}

is_core_package() {
    local pkg="$1"
    printf '%s\n' "$pkg" | grep -qE "$CORE_PACKAGE_PATTERN"
}

validate_backup_scope() {
    case "$1" in
        plugins|all) return 0 ;;
        *) return 1 ;;
    esac
}

# 验证备份类型
validate_backup_type() {
    local type="$1"
    case "$type" in
        light|full)
            return 0
            ;;
        *)
            log_error "无效的备份类型: $type"
            return 1
            ;;
    esac
}

# 验证恢复模式
validate_restore_mode() {
    local mode="$1"
    case "$mode" in
        system_only|system_plugins|full_offline|plugin_config_only|reinstall_only|custom)
            return 0
            ;;
        *)
            log_error "无效的恢复模式: $mode"
            echo "错误：无效的恢复模式"
            return 1
            ;;
    esac
}

# 简单的 base64 编码加密（混淆用）
# 密码编码偏移量
PASSWORD_OFFSET=47
# 版本前缀，用于区分不同的编码方式
PASSWORD_VERSION_PREFIX="{v2}"

# 密码编码（字符偏移 + Base64）
# 注意：这是可逆的字符位移 + base64，属于混淆，不是加密。
# 目的是避免密码在 UCI 配置里以明文直接暴露给肉眼，任何人拿到配置
# 都能还原出原始密码。真正需要保密时应改用 openssl 对称加密。
encrypt_password() {
    local plain="$1"
    if [ -z "$plain" ]; then
        echo ""
        return 0
    fi
    
    local result=""
    local i=1
    local len=$(expr length "$plain")
    
    while [ "$i" -le "$len" ]; do
        char=$(expr substr "$plain" $i 1)
        ascii=$(printf "%d" "'$char")
        new_ascii=$((ascii + PASSWORD_OFFSET))
        if [ "$new_ascii" -gt 126 ]; then
            new_ascii=$((new_ascii - 94))  # 94 = 126 - 32，可打印字符范围
        fi
        result="$result$(printf "\\$(printf '%03o' $new_ascii)")"
        i=$((i + 1))
    done
    
    local encoded=$(printf "%s" "$result" | base64 | tr -d '\n')
    echo "${PASSWORD_VERSION_PREFIX}${encoded}"
}

# 密码解码
decrypt_password() {
    local encoded="$1"
    if [ -z "$encoded" ]; then
        echo ""
        return 0
    fi
    
    # 检查是否是 v2 格式
    if echo "$encoded" | grep -q '^{v2}'; then
        local data=$(echo "$encoded" | sed 's/^{v2}//')
        local decoded=$(printf "%s" "$data" | base64 -d 2>/dev/null)
        
        if [ -z "$decoded" ]; then
            echo ""
            return 0
        fi
        
        local result=""
        local i=1
        local len=$(expr length "$decoded")
        
        while [ "$i" -le "$len" ]; do
            char=$(expr substr "$decoded" $i 1)
            ascii=$(printf "%d" "'$char")
            new_ascii=$((ascii - PASSWORD_OFFSET))
            if [ "$new_ascii" -lt 32 ]; then
                new_ascii=$((new_ascii + 94))
            fi
            result="$result$(printf "\\$(printf '%03o' $new_ascii)")"
            i=$((i + 1))
        done
        
        echo "$result"
        return 0
    else
        # 旧格式：纯 base64 或明文（向后兼容）
        local plain=$(printf "%s" "$encoded" | base64 -d 2>/dev/null)
        if [ -n "$plain" ] && ! printf "%s" "$plain" | grep -q '[^[:print:]]'; then
            echo "$plain"
        else
            echo "$encoded"
        fi
        return 0
    fi
}
# 记录审计日志
log_audit() {
    local action="$1"
    local status="$2"
    local detail="$3"
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    mkdir -p "$(dirname "$AUDIT_LOG")" 2>/dev/null || true
    echo "[$timestamp] [$action] [$status] $detail" >> "$AUDIT_LOG" 2>/dev/null || true
    
    # 限制审计日志行数
    if [ -f "$AUDIT_LOG" ]; then
        local lines=$(wc -l < "$AUDIT_LOG")
        if [ "$lines" -gt "$MAX_AUDIT_LINES" ]; then
            tail -n "$MAX_AUDIT_LINES" "$AUDIT_LOG" > "${AUDIT_LOG}.tmp"
            mv "${AUDIT_LOG}.tmp" "$AUDIT_LOG"
        fi
    fi
}

# 更新状态文件
update_status() {
    local status="$1"
    local progress="$2"
    local message="$3"
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")

    # 界面每 5 秒轮询这个文件，直接覆盖会读到“写了一半”的状态；
    # 先写临时文件再 mv（同一文件系统内 mv 是原子的）。
    # 状态文件写不进去也不能让 set -e 把备份流程杀掉，所以整段都吞掉错误。
    local tmp_status="${STATUS_FILE}.$$"
    if cat > "$tmp_status" 2>/dev/null << EOF
status=$status
progress=$progress
message=$message
timestamp=$timestamp
EOF
    then
        if ! mv -f "$tmp_status" "$STATUS_FILE" 2>/dev/null; then
            cat "$tmp_status" > "$STATUS_FILE" 2>/dev/null || true
            rm -f "$tmp_status" 2>/dev/null || true
        fi
    else
        rm -f "$tmp_status" 2>/dev/null || true
    fi
}

# ==================== 包管理器适配 ====================

# 检测系统使用的包管理器（opkg 或 apk）
detect_package_manager() {
    if [ -n "$PKG_MANAGER" ]; then
        return 0
    fi
    
    if command -v apk >/dev/null 2>&1; then
        PKG_MANAGER="apk"
        log_info "检测到包管理器: apk"
    elif command -v opkg >/dev/null 2>&1; then
        PKG_MANAGER="opkg"
        log_info "检测到包管理器: opkg"
    else
        PKG_MANAGER="unknown"
        log_error "未检测到包管理器（opkg 或 apk）"
        return 1
    fi
    
    return 0
}

# 读取 apk 已安装包名。
# 不能直接用 `apk list --installed` 的 $1：apk 3.x 输出的是
# `name-version arch ...`，$1 会带上版本号，后续按包名判断安装状态、
# reinstall 和下载都会失配。优先读 apk 数据库里的 P: 行，格式稳定。
apk_installed_names() {
    if [ -r /lib/apk/db/installed ]; then
        awk '/^P:/ { print substr($0, 3) }' /lib/apk/db/installed
    else
        apk list --installed --manifest 2>/dev/null | awk 'NF >= 2 { print $1 }'
    fi
}

# 列出已安装的软件包
list_installed_packages() {
    detect_package_manager
    
    case "$PKG_MANAGER" in
        apk)
            apk_installed_names
            ;;
        opkg)
            opkg list-installed 2>/dev/null | awk '{print $1}'
            ;;
        *)
            return 1
            ;;
    esac
}

# 全量备份实际打包的软件包。
# 默认只备份“非核心包”（插件及其依赖），避免把 base-files/busybox/内核模块
# 等几百 MB 系统包全部塞进备份；用户可在设置里改成 all。
list_backup_packages() {
    local tmp
    tmp=$(mktemp /tmp/jgy-pkgs.XXXXXX 2>/dev/null) || return 1

    if ! list_installed_packages > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi

    if [ "${FULL_BACKUP_SCOPE:-plugins}" = "all" ]; then
        cat "$tmp"
    else
        while IFS= read -r pkg; do
            [ -n "$pkg" ] || continue
            is_core_package "$pkg" && continue
            printf '%s\n' "$pkg"
        done < "$tmp"
    fi

    rm -f "$tmp"
    return 0
}

# 下载软件包
download_package() {
    local pkg="$1"
    local dest_dir="$2"
    
    detect_package_manager
    
    case "$PKG_MANAGER" in
        apk)
            apk fetch --output "$dest_dir" "$pkg" 2>/dev/null
            ;;
        opkg)
            (cd "$dest_dir" && opkg download "$pkg" 2>/dev/null)
            ;;
        *)
            return 1
            ;;
    esac
}

# 更新软件源索引
update_package_index() {
    detect_package_manager
    
    case "$PKG_MANAGER" in
        apk)
            apk update 2>/dev/null
            ;;
        opkg)
            opkg update 2>/dev/null
            ;;
        *)
            return 1
            ;;
    esac
}

# 安装软件包
install_package() {
    local pkg="$1"
    
    detect_package_manager
    
    case "$PKG_MANAGER" in
        apk)
            # apk-tools 3.x 没有 --force-reinstall（旧版 GPL apk 才有），
            # 本地包用 --force-overwrite 覆盖同版本文件；远端包名走普通 add。
            if [ -f "$pkg" ]; then
                apk add --allow-untrusted --force-overwrite "$pkg" 2>/dev/null
            else
                apk add "$pkg" 2>/dev/null
            fi
            ;;
        opkg)
            opkg install "$pkg" 2>/dev/null
            ;;
        *)
            return 1
            ;;
    esac
}

# 一次性安装一组本地包。离线全量备份里既有插件本身，也有它依赖的库；
# 逐个 apk add 时，排在后面的依赖还没装，apk 又无法从本地目录解析依赖，
# 会先失败。整组交给 apk 一个事务处理，依赖顺序由 apk 自己解。
install_package_files() {
    detect_package_manager

    case "$PKG_MANAGER" in
        apk)
            apk add --allow-untrusted --force-overwrite "$@" 2>/dev/null
            ;;
        opkg)
            opkg install "$@" 2>/dev/null
            ;;
        *)
            return 1
            ;;
    esac
}

# 检查软件包是否已安装
is_package_installed() {
    local pkg="$1"
    
    detect_package_manager
    
    case "$PKG_MANAGER" in
        apk)
            if [ -r /lib/apk/db/installed ]; then
                awk -v p="$pkg" '
                    /^P:/ { if (substr($0, 3) == p) found = 1 }
                    END { if (found) exit 0; exit 1 }
                ' /lib/apk/db/installed
            else
                apk_installed_names | awk -v p="$pkg" '
                    $1 == p { found = 1 }
                    END { if (found) exit 0; exit 1 }
                '
            fi
            ;;
        opkg)
            opkg list-installed 2>/dev/null | grep -q "^${pkg} "
            ;;
        *)
            return 1
            ;;
    esac
}

# 计算文件校验和
calculate_checksum() {
    local file="$1"
    local type="${2:-md5}"
    
    if [ ! -f "$file" ]; then
        echo ""
        return 1
    fi
    
    case "$type" in
        md5)
            md5sum "$file" 2>/dev/null | awk '{print $1}'
            ;;
        sha256)
            sha256sum "$file" 2>/dev/null | awk '{print $1}'
            ;;
        *)
            md5sum "$file" 2>/dev/null | awk '{print $1}'
            ;;
    esac
}

# 验证文件校验和
verify_checksum() {
    local file="$1"
    local expected="$2"
    local type="${3:-md5}"
    
    if [ ! -f "$file" ]; then
        return 1
    fi
    
    local actual=$(calculate_checksum "$file" "$type")
    if [ -z "$actual" ]; then
        return 1
    fi
    
    if [ "$actual" = "$expected" ]; then
        return 0
    else
        return 1
    fi
}

# 生成 tar -X 的排除清单：/etc 下的所有符号链接。
# 符号链接在恢复侧会被 validate_tar_safe 拒绝；备份时就排除，避免
# 标准 OpenWrt 的 /etc/resolv.conf、/etc/mtab 等运行时链接把恢复卡死。
create_symlink_exclude_file() {
    local out="$1"
    local raw="${out}.raw"

    [ -d /etc ] && [ -r /etc ] || return 1
    : > "$out" || return 1
    # find 遇到不可读子目录会返回 1，但已经输出的链接仍然有效；
    # 只有“返回失败且一个链接都没找到”才中止，避免静默漏排除。
    local find_rc=0
    find /etc -type l -print 2>/dev/null > "$raw" || find_rc=$?
    if [ "$find_rc" -ne 0 ] && [ ! -s "$raw" ]; then
        rm -f "$raw"
        return 1
    fi
    if ! sed 's|^/||' "$raw" > "$out"; then
        rm -f "$raw"
        return 1
    fi
    rm -f "$raw"
    return 0
}

# 已复制到备份目录的插件数据里也可能带符号链接；统一删掉，保证外层
# 备份包能通过 validate_tar_safe。
remove_backup_symlinks() {
    # 不用 find -delete，兼容老版本 BusyBox find。find 遇到不可读目录
    # 返回非零时不能因为 set -e 让整个备份中断。
    find "$BACKUP_DIR/plugin_data" -type l -print 2>/dev/null |
        while IFS= read -r link; do
            rm -f "$link" 2>/dev/null || true
        done || true
    return 0
}

# ==================== 磁盘空间检查 ====================

# 检查磁盘空间是否足够
check_disk_space() {
    local target_dir="$1"
    local estimated_size="$2"  # 预估需要的空间（字节）
    
    if [ ! -d "$target_dir" ]; then
        mkdir -p "$target_dir" 2>/dev/null || {
            log_error "无法创建目录: $target_dir"
            return 1
        }
    fi
    
    # 获取目标目录所在文件系统的剩余空间
    local available_space=$(df -k "$target_dir" 2>/dev/null | tail -n1 | awk '{print $4}')
    
    if [ -z "$available_space" ] || [ "$available_space" -eq 0 ]; then
        log_error "无法获取磁盘剩余空间信息"
        return 1
    fi
    
    # 转换为字节（df -k 返回的是 KB）
    local available_bytes=$((available_space * 1024))
    
    # 添加 20% 的安全余量
    local required_bytes=$((estimated_size * (100 + DISK_SPACE_MARGIN) / 100))
    
    log_info "磁盘剩余空间: $((available_space / 1024)) MB，预估需要: $((required_bytes / 1024 / 1024)) MB"
    
    if [ "$available_bytes" -lt "$required_bytes" ]; then
        log_error "磁盘空间不足！剩余: $((available_space / 1024)) MB，需要: $((required_bytes / 1024 / 1024)) MB"
        log_error "建议：清理 /tmp 目录或删除旧的备份文件释放空间"
        return 1
    fi
    
    return 0
}

# 预估备份大小
estimate_backup_size() {
    local type="$1"
    local estimated_size=0
    
    # 统计 /etc 目录大小（系统配置 + 所有插件配置）
    if [ -d /etc ]; then
        local etc_size=$(du -sk /etc 2>/dev/null | awk '{print $1}')
        estimated_size=$((estimated_size + etc_size * 1024))
    fi
    
    # 如果是全量备份，加上本次实际要打包的软件包预估大小
    if [ "$type" = "full" ]; then
        detect_package_manager || true
        local pkg_count
        pkg_count=$(list_backup_packages 2>/dev/null | wc -l)
        
        if [ "$pkg_count" -gt 0 ]; then
            estimated_size=$((estimated_size + pkg_count * ESTIMATE_PKG_SIZE_KB * 1024))
        else
            estimated_size=$((estimated_size + ESTIMATE_DEFAULT_PKG_COUNT * ESTIMATE_PKG_SIZE_KB * 1024))
        fi
    fi
    
    # 压缩后大约是原始大小的 50%
    estimated_size=$((estimated_size / ESTIMATE_COMPRESS_RATIO))
    
    echo "$estimated_size"
}

# ==================== 锁文件与清理机制 ====================

# 只有真正持有锁的进程才允许清理备份工作目录和锁。
# status/log/list/test 等只读命令不会再误删正在运行的任务。
LOCK_HELD=0

# 获取锁（防止并发执行）- 使用mkdir原子操作
acquire_lock() {
    # 尝试创建锁目录（原子操作），最多重试3次
    local max_retries=3
    local retry=0
    
    while [ $retry -lt $max_retries ]; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            # 获取锁成功，写入PID
            echo $$ > "$LOCK_DIR/pid"
            LOCK_HELD=1
            return 0
        fi
        
        # 获取锁失败，检查是否是过期的锁
        local pid=""
        if [ -f "$LOCK_DIR/pid" ]; then
            pid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        fi
        
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            log_error "另一个备份/恢复进程正在运行 (PID: $pid)，请稍后再试"
            return 1
        else
            # 锁已过期，清理后重新尝试
            log_info "清理过期的锁文件 (重试 $((retry + 1))/$max_retries)"
            rm -rf "$LOCK_DIR"
            retry=$((retry + 1))
            sleep 1
        fi
    done
    
    log_error "获取锁失败，已重试 $max_retries 次"
    return 1
}

# 释放锁。状态文件保留，供界面显示最近一次结果。
release_lock() {
    if [ "${LOCK_HELD:-0}" = "1" ]; then
        rm -rf "$LOCK_DIR"
        LOCK_HELD=0
    fi
}

# 清理工作目录，但保留 LOCAL_BACKUP_DIR（它可能在 BACKUP_DIR 内）。
cleanup_work_dirs() {
    rm -rf "$BACKUP_DIR/system_config" "$BACKUP_DIR/plugin_data" "$BACKUP_DIR/plugin_bin"
    rm -rf "$RESTORE_DIR"
    rm -rf "$SNAPSHOT_DIR"
}

# 清理临时文件（异常退出时也会执行）
cleanup_temp_files() {
    local rc="${1:-$?}"

    rm -f "/tmp/.webdav_test_$$"
    rm -f "$CURL_AUTH_FILE" 2>/dev/null || true

    if [ "${LOCK_HELD:-0}" = "1" ]; then
        # 只有写操作才需要 sync；status 轮询每 5 秒调用一次，不能每次
        # 都触发全盘 sync 拖慢路由器。
        sync 2>/dev/null || true
        cleanup_work_dirs
        if [ "$rc" -ne 0 ]; then
            # 具体失败原因通常已经由业务函数写入；不要用通用的
            # “任务异常退出”把“磁盘空间不足”“上传失败”等消息覆盖掉。
            if ! { [ -f "$STATUS_FILE" ] && grep -q '^status=failed' "$STATUS_FILE"; }; then
                update_status "failed" "100" "任务异常退出（代码 ${rc}）" 2>/dev/null || true
            fi
        fi
        release_lock
    fi
}

# 设置 trap，确保异常退出时清理；只读命令不会触发全局清理。
trap 'cleanup_temp_files $?' EXIT
trap 'cleanup_temp_files 130' INT
trap 'cleanup_temp_files 143' TERM
trap 'cleanup_temp_files 129' HUP

# ==================== 日志函数 ====================

# 日志写入计数器，每写10条检查一次轮转
LOG_WRITE_COUNT=0
log() {
    local level="$1"
    local message="$2"
    local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    # 日志目录可能还没建（首次安装、setup_cron 早于 prepare_temp_dir），
    # 日志写失败不能让 set -e 直接把整个脚本杀掉。
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    echo "[$timestamp] [$level] $message" >> "$LOG_FILE" 2>/dev/null || true
    # 限制日志大小（按行数和大小双重限制）
    # 每写10条日志才检查一次轮转，减少频繁文件操作
    LOG_WRITE_COUNT=$((LOG_WRITE_COUNT + 1))
    if [ "$LOG_WRITE_COUNT" -lt "$LOG_ROTATE_CHECK_INTERVAL" ]; then
        return 0
    fi
    LOG_WRITE_COUNT=0
    
    if [ -f "$LOG_FILE" ]; then
        local log_size=$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
        local lines=$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)
        
        if [ "$log_size" -gt "$MAX_LOG_SIZE" ] || [ "$lines" -gt "$MAX_LOG_LINES" ]; then
            tail -n "$MAX_LOG_LINES" "$LOG_FILE" > "${LOG_FILE}.tmp"
            mv "${LOG_FILE}.tmp" "$LOG_FILE"
        fi
    fi
}

log_info() {
    log "INFO" "$1"
}

log_error() {
    log "ERROR" "$1"
}

log_success() {
    log "SUCCESS" "$1"
}

log_warning() {
    log "WARNING" "$1"
}

# ==================== 配置读取 ====================

# 把 WebDAV 凭据写入 600 的 curl 配置文件。
# 这样密码不会出现在进程参数里；写入失败时调用方回退到 --user。
write_curl_auth_file() {
    local user_esc pass_esc
    if [ -z "$WEBDAV_USER" ] && [ -z "$WEBDAV_PASS" ]; then
        rm -f "$CURL_AUTH_FILE" 2>/dev/null || true
        return 1
    fi
    case "$WEBDAV_USER$WEBDAV_PASS" in
        *'
'*) rm -f "$CURL_AUTH_FILE" 2>/dev/null || true; return 1 ;;
    esac
    user_esc=$(printf '%s' "$WEBDAV_USER" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    pass_esc=$(printf '%s' "$WEBDAV_PASS" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    if ! (umask 077; printf 'user = "%s:%s"\n' "$user_esc" "$pass_esc" > "$CURL_AUTH_FILE") 2>/dev/null; then
        rm -f "$CURL_AUTH_FILE" 2>/dev/null || true
        return 1
    fi
    chmod 600 "$CURL_AUTH_FILE" 2>/dev/null || true
    return 0
}

# 读取UCI配置。所有读取都走 uci_get，避免 set -e 因缺项直接退出。
uci_get() {
    uci -q get "$1" 2>/dev/null || true
}

read_config() {
    WEBDAV_URL=$(uci_get jianguoyun-backup.global.webdav_url)
    WEBDAV_USER=$(uci_get jianguoyun-backup.global.username)
    WEBDAV_PASS_ENC=$(uci_get jianguoyun-backup.global.password)
    REMOTE_ROOT=$(uci_get jianguoyun-backup.global.remote_root)
    MAX_REMOTE_BACKUPS=$(uci_get jianguoyun-backup.global.max_remote_backups)
    MAX_LOCAL_BACKUPS=$(uci_get jianguoyun-backup.global.max_local_backups)
    BACKUP_STORAGE=$(uci_get jianguoyun-backup.global.backup_storage)
    KEEP_LOCAL=$(uci_get jianguoyun-backup.global.keep_local_backup)
    TLS_INSECURE=$(uci_get jianguoyun-backup.global.tls_insecure)
    FULL_BACKUP_SCOPE=$(uci_get jianguoyun-backup.global.full_backup_scope)

    # 读取配置版本号。非数字版本号按旧配置处理，不再参与 [ -lt ] 比较。
    local config_ver
    config_ver=$(uci_get jianguoyun-backup.global.config_version)
    case "$config_ver" in
        ''|*[!0-9]*)
            uci set jianguoyun-backup.global.config_version="$CONFIG_VERSION" 2>/dev/null || true
            uci commit jianguoyun-backup 2>/dev/null || true
            ;;
        *)
            if [ "$config_ver" -lt "$CONFIG_VERSION" ]; then
                log_info "检测到旧版本配置 ($config_ver)，正在迁移到版本 $CONFIG_VERSION..."
                uci set jianguoyun-backup.global.config_version="$CONFIG_VERSION" 2>/dev/null || true
                uci commit jianguoyun-backup 2>/dev/null || true
            fi
            ;;
    esac

    # 解密密码
    WEBDAV_PASS=$(decrypt_password "$WEBDAV_PASS_ENC")
    write_curl_auth_file || true

    # 默认值和合法性校验
    [ -z "$WEBDAV_URL" ] && WEBDAV_URL="https://dav.jianguoyun.com/dav/"
    [ -z "$REMOTE_ROOT" ] && REMOTE_ROOT="OpenWrt_Backup"
    [ -z "$MAX_REMOTE_BACKUPS" ] && MAX_REMOTE_BACKUPS="$DEFAULT_MAX_REMOTE_BACKUPS"
    [ -z "$MAX_LOCAL_BACKUPS" ] && MAX_LOCAL_BACKUPS="$DEFAULT_MAX_LOCAL_BACKUPS"
    [ -z "$BACKUP_STORAGE" ] && BACKUP_STORAGE="tmp"
    [ -z "$KEEP_LOCAL" ] && KEEP_LOCAL="0"
    [ -z "$TLS_INSECURE" ] && TLS_INSECURE="$DEFAULT_TLS_INSECURE"
    [ -z "$FULL_BACKUP_SCOPE" ] && FULL_BACKUP_SCOPE="$DEFAULT_FULL_BACKUP_SCOPE"

    case "$BACKUP_STORAGE" in
        permanent|tmp) ;;
        *)
            log_warning "本地备份存储位置无效，回退到 tmp"
            BACKUP_STORAGE="tmp"
            ;;
    esac
    case "$KEEP_LOCAL" in
        0|1) ;;
        *)
            log_warning "keep_local_backup 无效，回退到 0"
            KEEP_LOCAL="0"
            ;;
    esac
    case "$TLS_INSECURE" in
        0|1) ;;
        *)
            log_warning "tls_insecure 无效，回退到 0"
            TLS_INSECURE="$DEFAULT_TLS_INSECURE"
            ;;
    esac
    if ! validate_backup_scope "$FULL_BACKUP_SCOPE"; then
        log_warning "full_backup_scope 无效，回退到 $DEFAULT_FULL_BACKUP_SCOPE"
        FULL_BACKUP_SCOPE="$DEFAULT_FULL_BACKUP_SCOPE"
    fi
    if ! validate_uint_range "$MAX_REMOTE_BACKUPS" 1 100; then
        log_warning "云端保留数量无效，回退到 $DEFAULT_MAX_REMOTE_BACKUPS"
        MAX_REMOTE_BACKUPS="$DEFAULT_MAX_REMOTE_BACKUPS"
    fi
    if ! validate_uint_range "$MAX_LOCAL_BACKUPS" 1 100; then
        log_warning "本地保留数量无效，回退到 $DEFAULT_MAX_LOCAL_BACKUPS"
        MAX_LOCAL_BACKUPS="$DEFAULT_MAX_LOCAL_BACKUPS"
    fi

    # 验证远程根目录，去掉首尾斜杠并拒绝路径穿越。
    REMOTE_ROOT="${REMOTE_ROOT#/}"
    REMOTE_ROOT="${REMOTE_ROOT%/}"
    local remote_root_invalid=0
    if [ -z "$REMOTE_ROOT" ]; then
        remote_root_invalid=1
    fi
    case "$REMOTE_ROOT" in
        *..*) remote_root_invalid=1 ;;
    esac
    if contains_glob_chars "$REMOTE_ROOT"; then
        remote_root_invalid=1
    fi
    if [ "$remote_root_invalid" -eq 1 ]; then
        log_warning "远程根目录包含非法字符，使用默认值"
        REMOTE_ROOT="OpenWrt_Backup"
    fi

    # 根据配置设置本地备份目录；恢复流程也依赖这里创建目录。
    case "$BACKUP_STORAGE" in
        permanent) LOCAL_BACKUP_DIR="$PERMANENT_BACKUP_DIR" ;;
        *)         LOCAL_BACKUP_DIR="$TEMP_BACKUP_DIR" ;;
    esac
    mkdir -p "$LOCAL_BACKUP_DIR" 2>/dev/null || true
    chmod 700 "$LOCAL_BACKUP_DIR" 2>/dev/null || true

    # TLS 默认严格校验；用户显式选择兼容模式时才跳过证书校验。
    if [ "$TLS_INSECURE" = "1" ]; then
        CURL_SSL_OPT="-k"
    else
        CURL_SSL_OPT=""
    fi

    # 检测包管理器；轻量备份不依赖包管理器，失败不阻断配置读取。
    detect_package_manager || true

    # 轻量备份定时配置
    LIGHT_ENABLED=$(uci_get jianguoyun-backup.light_backup.enabled)
    LIGHT_SCHEDULE=$(uci_get jianguoyun-backup.light_backup.schedule)
    LIGHT_TIME=$(uci_get jianguoyun-backup.light_backup.time)
    LIGHT_DAY=$(uci_get jianguoyun-backup.light_backup.day)
    LIGHT_DAY_MONTH=$(uci_get jianguoyun-backup.light_backup.day_month)

    # 全量备份定时配置
    FULL_ENABLED=$(uci_get jianguoyun-backup.full_backup.enabled)
    FULL_SCHEDULE=$(uci_get jianguoyun-backup.full_backup.schedule)
    FULL_TIME=$(uci_get jianguoyun-backup.full_backup.time)
    FULL_DAY=$(uci_get jianguoyun-backup.full_backup.day)
    FULL_DAY_MONTH=$(uci_get jianguoyun-backup.full_backup.day_month)

    [ -z "$LIGHT_ENABLED" ] && LIGHT_ENABLED="0"
    [ -z "$LIGHT_SCHEDULE" ] && LIGHT_SCHEDULE="daily"
    [ -z "$LIGHT_TIME" ] && LIGHT_TIME="03:00"
    [ -z "$LIGHT_DAY" ] && LIGHT_DAY="0"
    [ -z "$LIGHT_DAY_MONTH" ] && LIGHT_DAY_MONTH="1"
    [ -z "$FULL_ENABLED" ] && FULL_ENABLED="0"
    [ -z "$FULL_SCHEDULE" ] && FULL_SCHEDULE="weekly"
    [ -z "$FULL_TIME" ] && FULL_TIME="04:00"
    [ -z "$FULL_DAY" ] && FULL_DAY="0"
    [ -z "$FULL_DAY_MONTH" ] && FULL_DAY_MONTH="1"

    case "$LIGHT_ENABLED" in 0|1) ;; *) LIGHT_ENABLED="0" ;; esac
    case "$FULL_ENABLED" in 0|1) ;; *) FULL_ENABLED="0" ;; esac
    case "$LIGHT_SCHEDULE" in daily|weekly|monthly) ;; *) LIGHT_SCHEDULE="daily" ;; esac
    case "$FULL_SCHEDULE" in daily|weekly|monthly) ;; *) FULL_SCHEDULE="weekly" ;; esac
    validate_time_format "$LIGHT_TIME" || LIGHT_TIME="03:00"
    validate_time_format "$FULL_TIME" || FULL_TIME="04:00"
    validate_uint_range "$LIGHT_DAY" 0 6 || LIGHT_DAY="0"
    validate_uint_range "$FULL_DAY" 0 6 || FULL_DAY="0"
    validate_uint_range "$LIGHT_DAY_MONTH" 1 31 || LIGHT_DAY_MONTH="1"
    validate_uint_range "$FULL_DAY_MONTH" 1 31 || FULL_DAY_MONTH="1"

    log_info "配置读取完成，本地备份存储位置: $BACKUP_STORAGE"
}

# 获取主机名和机型信息
get_device_info() {
    HOSTNAME=$(uci -q get system.@system[0].hostname || echo "OpenWrt")
    # 主机名会拼进备份文件名和远端路径，过滤成文件名安全字符。
    HOSTNAME=$(printf '%s' "$HOSTNAME" | sed 's/[^a-zA-Z0-9_-]//g')
    [ -n "$HOSTNAME" ] || HOSTNAME="OpenWrt"
    MODEL=$(cat /tmp/sysinfo/model 2>/dev/null || echo "Unknown")
    # 清理机型名称中的特殊字符
    MODEL=$(echo "$MODEL" | sed 's/[ /]/_/g' | sed 's/[^a-zA-Z0-9_-]//g')
    TIMESTAMP=$(date "+%Y%m%d_%H%M%S")
}

# 创建临时目录。只清理工作子目录，保留 LOCAL_BACKUP_DIR（可能在 BACKUP_DIR 内）。
prepare_temp_dir() {
    cleanup_work_dirs
    # BusyBox ash 默认不做大括号展开，写成 {a,b,c} 只会建一个字面量目录。
    mkdir -p "$BACKUP_DIR/system_config" "$BACKUP_DIR/plugin_data" "$BACKUP_DIR/plugin_bin"
    mkdir -p "$LOCAL_BACKUP_DIR" "$PERMANENT_BACKUP_DIR" "$(dirname "$LOG_FILE")"
    chmod 700 "$PERMANENT_BACKUP_DIR" "$(dirname "$LOG_FILE")" 2>/dev/null || true
    chmod 700 "$LOCAL_BACKUP_DIR" 2>/dev/null || true
}

# 清理临时工作目录，不删除本地保留的备份文件。
cleanup_temp() {
    cleanup_work_dirs
}

# ==================== WebDAV 操作函数 ====================

# WebDAV公共curl请求函数
# 参数: $1=HTTP方法 $2=URL $3=输出文件(/dev/null表示丢弃) $4=最大耗时倍数
#       $5...=额外 curl 参数（按参数传递，不再拼成一个字符串）
# 返回: 通过全局变量 WEBDAV_HTTP_CODE 返回状态码
# 返回值: 0=成功(2xx), 1=失败, 2=HTTP 404
webdav_curl_request() {
    local method="$1"
    local url="$2"
    local output_file="$3"
    local max_time_mult="${4:-2}"
    shift 4

    local retry=0
    local curl_exit=0
    local tmp_output

    tmp_output=$(mktemp /tmp/webdav_curl.XXXXXX 2>/dev/null) || {
        log_error "无法创建 curl 临时文件"
        return 1
    }
    chmod 600 "$tmp_output" 2>/dev/null || true

    while [ "$retry" -le "$CURL_RETRY" ]; do
        curl_exit=0
        local http_code

        if [ -s "$CURL_AUTH_FILE" ]; then
            http_code=$(curl -s $CURL_SSL_OPT $CURL_STALL_OPT \
                -o "$tmp_output" \
                -w "%{http_code}" \
                --config "$CURL_AUTH_FILE" \
                --request "$method" \
                --connect-timeout "$CURL_TIMEOUT" \
                --max-time "$((CURL_TIMEOUT * max_time_mult))" \
                "$@" "$url" 2>/dev/null) || curl_exit=$?
        else
            http_code=$(curl -s $CURL_SSL_OPT $CURL_STALL_OPT \
                -o "$tmp_output" \
                -w "%{http_code}" \
                --user "${WEBDAV_USER}:${WEBDAV_PASS}" \
                --request "$method" \
                --connect-timeout "$CURL_TIMEOUT" \
                --max-time "$((CURL_TIMEOUT * max_time_mult))" \
                "$@" "$url" 2>/dev/null) || curl_exit=$?
        fi

        # 网络错误处理
        if [ "$curl_exit" -ne 0 ]; then
            local err_msg
            err_msg=$(curl_error_msg "$curl_exit")
            log_warning "网络错误($curl_exit): $err_msg (重试 $((retry+1))/$CURL_RETRY)"
            retry=$((retry + 1))
            sleep "$CURL_RETRY_DELAY_NORMAL"
            continue
        fi

        # HTTP状态码处理
        case "$http_code" in
            200|201|204|207)
                if [ "$output_file" != "/dev/null" ]; then
                    if ! mv "$tmp_output" "$output_file" 2>/dev/null; then
                        if ! cp "$tmp_output" "$output_file" 2>/dev/null; then
                            log_error "写入输出文件失败: $output_file"
                            rm -f "$tmp_output"
                            WEBDAV_HTTP_CODE="$http_code"
                            return 1
                        fi
                    fi
                fi
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 0
                ;;
            401)
                log_error "认证失败（HTTP 401）"
                log_error "排查建议：1) 确认账号正确 2) 使用应用独立密码（非登录密码） 3) 检查应用密码是否过期"
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 1
                ;;
            403)
                log_error "权限不足（HTTP 403）"
                log_error "排查建议：检查账号是否有对应目录的读写权限"
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 1
                ;;
            404)
                # 404 由调用方决定是否创建目录/文件，不能当成“已存在”。
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 2
                ;;
            409)
                # PUT 到不存在的父目录时，部分 WebDAV 服务返回 409 而不是 404。
                # 保留状态码交给上传逻辑决定是否建目录后重试。
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 2
                ;;
            405)
                # 405 只对 MKCOL 表示“目录已存在”；其他方法由调用方按失败处理。
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 3
                ;;
            413)
                log_error "文件过大（HTTP 413），超出服务器限制"
                rm -f "$tmp_output"
                WEBDAV_HTTP_CODE="$http_code"
                return 1
                ;;
            500|502|503|504)
                log_warning "服务器错误（HTTP $http_code），稍后重试 (重试 $((retry+1))/$CURL_RETRY)"
                retry=$((retry + 1))
                sleep "$CURL_RETRY_DELAY_LONG"
                ;;
            *)
                log_warning "HTTP请求失败，状态码: $http_code (重试 $((retry+1))/$CURL_RETRY)"
                retry=$((retry + 1))
                sleep "$CURL_RETRY_DELAY_NORMAL"
                ;;
        esac
    done

    rm -f "$tmp_output"
    log_error "请求失败，已达最大重试次数 ($CURL_RETRY 次)"
    WEBDAV_HTTP_CODE="000"
    return 1
}

# WebDAV 创建目录（逐级创建，支持 backup/openwrt 这类多级 remote_root）。
webdav_mkdir() {
    local remote_path="$1"

    if [ -z "$remote_path" ]; then
        log_error "webdav_mkdir: 远程路径不能为空"
        return 1
    fi
    if echo "$remote_path" | grep -q '\.\.'; then
        log_error "webdav_mkdir: 路径包含非法字符: $remote_path"
        return 1
    fi

    remote_path="${remote_path#/}"
    remote_path="${remote_path%/}"
    [ -z "$remote_path" ] && return 0

    local rest="$remote_path"
    local part current=""
    # 用参数展开逐段切分，不依赖 IFS/单词展开，目录名里的空格和通配符
    # 不会被 shell 再解释。
    while [ -n "$rest" ]; do
        case "$rest" in
            */*)
                part="${rest%%/*}"
                rest="${rest#*/}"
                ;;
            *)
                part="$rest"
                rest=""
                ;;
        esac
        [ -n "$part" ] || continue

        if [ -z "$current" ]; then
            current="$part"
        else
            current="$current/$part"
        fi

        local url="${WEBDAV_URL%/}/${current}"
        local ret=0
        webdav_curl_request "MKCOL" "$url" "/dev/null" 2 || ret=$?

        if [ "$ret" -eq 0 ] || [ "$ret" -eq 3 ] || [ "$WEBDAV_HTTP_CODE" = "405" ]; then
            continue
        fi

        log_error "创建远端目录失败: $current（HTTP ${WEBDAV_HTTP_CODE:-000}）"
        return 1
    done

    log_info "远端目录已就绪: $remote_path"
    return 0
}

# WebDAV上传文件
webdav_upload() {
    local local_file="$1"
    local remote_path="$2"

    if [ -z "$local_file" ] || [ -z "$remote_path" ]; then
        log_error "webdav_upload: 参数不能为空"
        return 1
    fi
    if echo "$remote_path" | grep -q '\.\.'; then
        log_error "webdav_upload: 远程路径包含非法字符: $remote_path"
        return 1
    fi
    if echo "$local_file" | grep -q '\.\.'; then
        log_error "webdav_upload: 本地路径包含非法字符: $local_file"
        return 1
    fi
    if [ ! -f "$local_file" ]; then
        log_error "本地文件不存在: $local_file"
        return 1
    fi

    local url="${WEBDAV_URL%/}/${remote_path}"
    local file_size
    file_size=$(du -h "$local_file" | awk '{print $1}')
    log_info "上传文件: $local_file -> $remote_path ($file_size)"

    local ret=0
    webdav_curl_request "PUT" "$url" "/dev/null" "$CURL_TRANSFER_TIMEOUT_MULT" \
        --upload-file "$local_file" || ret=$?

    if [ "$ret" -eq 0 ]; then
        log_success "文件上传成功: $remote_path ($file_size)"
        return 0
    fi

    # 404 表示目标目录不存在；递归创建后只重试一次。
    if [ "$ret" -eq 2 ]; then
        local dir_path
        dir_path=$(dirname "$remote_path")
        log_info "远端目录不存在，尝试创建: $dir_path"
        if ! webdav_mkdir "$dir_path"; then
            log_error "远端目录创建失败，无法上传: $remote_path"
            return 1
        fi
        ret=0
        webdav_curl_request "PUT" "$url" "/dev/null" "$CURL_TRANSFER_TIMEOUT_MULT" \
            --upload-file "$local_file" || ret=$?
        if [ "$ret" -eq 0 ]; then
            log_success "文件上传成功: $remote_path ($file_size)"
            return 0
        fi
    fi

    log_error "文件上传失败: $remote_path（HTTP ${WEBDAV_HTTP_CODE:-000}）"
    return 1
}

# WebDAV下载文件
webdav_download() {
    local remote_path="$1"
    local local_file="$2"

    if [ -z "$remote_path" ] || [ -z "$local_file" ]; then
        log_error "webdav_download: 参数不能为空"
        return 1
    fi
    if echo "$remote_path" | grep -q '\.\.'; then
        log_error "webdav_download: 远程路径包含非法字符: $remote_path"
        return 1
    fi
    if echo "$local_file" | grep -q '\.\.'; then
        log_error "webdav_download: 本地路径包含非法字符: $local_file"
        return 1
    fi

    # 恢复流程可能在任何一次备份之前执行，下载目录必须自己创建。
    mkdir -p "$(dirname "$local_file")" 2>/dev/null || {
        log_error "无法创建下载目录: $(dirname "$local_file")"
        return 1
    }

    local url="${WEBDAV_URL%/}/${remote_path}"
    log_info "下载文件: $remote_path -> $local_file"

    local ret=0
    webdav_curl_request "GET" "$url" "$local_file" "$CURL_TRANSFER_TIMEOUT_MULT" || ret=$?

    if [ "$ret" -eq 0 ] && [ -s "$local_file" ]; then
        log_success "文件下载成功: $remote_path"
        return 0
    fi

    if [ "$ret" -eq 2 ] && [ "$WEBDAV_HTTP_CODE" = "404" ]; then
        log_error "文件不存在: $remote_path"
    elif [ "$ret" -eq 0 ]; then
        log_error "下载的文件为空: $remote_path"
    else
        log_error "文件下载失败: $remote_path（HTTP ${WEBDAV_HTTP_CODE:-000}）"
    fi
    # 同名文件可能是上一次成功下载留下的。这次失败了如果还留着，
    # 恢复流程会拿旧包当新包校验（md5 也一起失败才发现），
    # 手动下载则看起来像下载成功。失败就删干净。
    rm -f "$local_file"
    return 1
}

# WebDAV列出目录
webdav_list() {
    local remote_path="$1"

    if [ -z "$remote_path" ]; then
        log_error "webdav_list: 远程路径不能为空"
        return 1
    fi
    if echo "$remote_path" | grep -q '\.\.'; then
        log_error "webdav_list: 路径包含非法字符: $remote_path"
        return 1
    fi

    local url="${WEBDAV_URL%/}/${remote_path}"
    local tmp_body
    tmp_body=$(mktemp /tmp/webdav_list.XXXXXX 2>/dev/null) || {
        log_error "无法创建目录列表临时文件"
        return 1
    }
    chmod 600 "$tmp_body" 2>/dev/null || true

    log_info "列出远端目录: $remote_path"

    local ret=0
    webdav_curl_request "PROPFIND" "$url" "$tmp_body" 2 \
        --header "Depth: 1" || ret=$?

    if [ "$ret" -ne 0 ]; then
        if [ "$ret" -eq 2 ] && [ "$WEBDAV_HTTP_CODE" = "404" ]; then
            # 目录尚未创建不是错误；对调用方返回空列表，避免“轻量/全量
            # 任一目录不存在”把整个云端列表页判成失败。
            log_info "目录不存在，按空列表处理: $remote_path"
            rm -f "$tmp_body" "${tmp_body}.flat"
            return 0
        fi
        log_error "目录列表请求失败: $remote_path（HTTP ${WEBDAV_HTTP_CODE:-000}）"
        rm -f "$tmp_body" "${tmp_body}.flat"
        return 1
    fi

    # WebDAV 服务器可能使用 D: 或 d: 前缀。这里只取 href 的 basename，
    # 避免把 remote_path 直接拼进 sed 正则。
    #
    # 有些服务/反代会把响应排版成「<D:href> 换行 路径 换行 </D:href>」，
    # grep -o 不能跨行匹配，会得到空列表——那会让界面误报「云端没有备份」。
    # 先把整个 XML 压成一行再取，紧凑和美化两种排版都能处理。
    local flat_body="${tmp_body}.flat"
    if tr -d '\r\n' < "$tmp_body" > "$flat_body" 2>/dev/null; then
        :
    else
        cp "$tmp_body" "$flat_body" 2>/dev/null || flat_body="$tmp_body"
    fi

    if grep -qiE '<[A-Za-z0-9]+:href>' "$flat_body" 2>/dev/null; then
        grep -oE '<[A-Za-z0-9]+:href>[^<]*</[A-Za-z0-9]+:href>' "$flat_body" |
            sed -e 's|^<[A-Za-z0-9]*:href>||' \
                -e 's|</[A-Za-z0-9]*:href>$||' \
                -e 's|^[[:space:]]*||' \
                -e 's|[[:space:]]*$||' |
            grep -v '/$' |
            sed 's|.*/||' |
            grep -v '^$' || true
        rm -f "$tmp_body" "$flat_body"
        return 0
    fi

    log_error "目录列表解析失败，响应格式异常"
    log_warning "排查建议：服务器返回格式可能不是标准 WebDAV XML"
    rm -f "$tmp_body" "$flat_body"
    return 1
}

# WebDAV删除文件
webdav_delete() {
    local remote_path="$1"

    if [ -z "$remote_path" ]; then
        log_error "webdav_delete: 远程路径不能为空"
        return 1
    fi
    if echo "$remote_path" | grep -q '\.\.'; then
        log_error "webdav_delete: 路径包含非法字符: $remote_path"
        return 1
    fi

    local file_name
    file_name=$(basename "$remote_path")
    if [ -z "$file_name" ] || [ "$file_name" = "." ] || [ "$file_name" = ".." ]; then
        log_error "webdav_delete: 文件名为空或非法"
        return 1
    fi
    if ! validate_filename "$file_name" 2>/dev/null; then
        log_error "webdav_delete: 文件名包含非法字符: $file_name"
        return 1
    fi

    local url="${WEBDAV_URL%/}/${remote_path}"
    log_info "删除远端文件: $remote_path"

    local ret=0
    webdav_curl_request "DELETE" "$url" "/dev/null" 2 || ret=$?

    if [ "$ret" -eq 0 ]; then
        log_info "文件删除成功: $remote_path"
        return 0
    fi
    if [ "$ret" -eq 2 ] && [ "$WEBDAV_HTTP_CODE" = "404" ]; then
        log_warning "文件不存在，删除跳过: $remote_path"
        return 0
    fi

    log_error "文件删除失败: $remote_path（HTTP ${WEBDAV_HTTP_CODE:-000}）"
    return 1
}


# ==================== 连接测试 ====================

test_connection() {
    read_config

    if [ -z "$WEBDAV_URL" ] || [ -z "$WEBDAV_USER" ] || [ -z "$WEBDAV_PASS" ]; then
        echo "ERROR: 请先配置WebDAV地址、账号和密码"
        return 1
    fi

    echo "正在测试WebDAV连接..."
    [ "$TLS_INSECURE" = "1" ] && echo "WARNING: 当前已关闭 TLS 证书校验（兼容模式）"

    local test_url="${WEBDAV_URL%/}/${REMOTE_ROOT}"
    local http_code
    if [ -s "$CURL_AUTH_FILE" ]; then
        http_code=$(curl -s $CURL_SSL_OPT -o /dev/null -w "%{http_code}" \
            --config "$CURL_AUTH_FILE" \
            --request PROPFIND \
            --header "Depth: 0" \
            --connect-timeout "$CURL_TIMEOUT" \
            --max-time "$((CURL_TIMEOUT * 2))" \
            "$test_url" 2>/dev/null) || http_code="000"
    else
        http_code=$(curl -s $CURL_SSL_OPT -o /dev/null -w "%{http_code}" \
            --user "${WEBDAV_USER}:${WEBDAV_PASS}" \
            --request PROPFIND \
            --header "Depth: 0" \
            --connect-timeout "$CURL_TIMEOUT" \
            --max-time "$((CURL_TIMEOUT * 2))" \
            "$test_url" 2>/dev/null) || http_code="000"
    fi

    case "$http_code" in
        207)
            echo "SUCCESS: 连接成功，认证通过"
            ;;
        401)
            echo "ERROR: 认证失败，请检查账号和应用密码"
            log_audit "test_connection" "failed" "认证失败"
            return 1
            ;;
        404)
            echo "INFO: 根目录不存在，尝试创建..."
            if ! webdav_mkdir "$REMOTE_ROOT"; then
                echo "ERROR: 根目录创建失败"
                log_audit "test_connection" "failed" "目录创建失败"
                return 1
            fi
            echo "SUCCESS: 根目录创建成功"
            ;;
        403)
            echo "ERROR: 权限不足（HTTP 403），检查账号对该远程目录是否有读写权限"
            log_audit "test_connection" "failed" "权限不足"
            return 1
            ;;
        000)
            echo "ERROR: 网络连接失败，请检查网络设置"
            log_audit "test_connection" "failed" "网络连接失败"
            return 1
            ;;
        500|502|503|504)
            # 这里不做重试：测连接是给用户即时反馈的，慢比错误更让人困惑。
            echo "ERROR: 服务器错误（HTTP $http_code），隔一会儿再试或换个时间"
            log_audit "test_connection" "failed" "服务器错误 $http_code"
            return 1
            ;;
        *)
            echo "ERROR: 连接失败，HTTP状态码: $http_code"
            log_audit "test_connection" "failed" "HTTP错误: $http_code"
            return 1
            ;;
    esac

    # 确保 light/full 目录存在；任何一个失败都不能再报“目录结构已就绪”。
    if ! webdav_mkdir "${REMOTE_ROOT}/light"; then
        echo "ERROR: light 目录创建失败"
        log_audit "test_connection" "failed" "light 目录创建失败"
        return 1
    fi
    if ! webdav_mkdir "${REMOTE_ROOT}/full"; then
        echo "ERROR: full 目录创建失败"
        log_audit "test_connection" "failed" "full 目录创建失败"
        return 1
    fi
    echo "SUCCESS: 目录结构已就绪"

    # 写入权限测试
    local test_file="${REMOTE_ROOT}/.write_test_$$"
    echo "test" > /tmp/.webdav_test_$$
    if ! webdav_upload "/tmp/.webdav_test_$$" "$test_file"; then
        # 上传可能半途失败（例如 403），远端留着空探测文件很难看，失败也清一次。
        webdav_delete "$test_file" || true
        rm -f /tmp/.webdav_test_$$
        echo "ERROR: 写入权限测试失败"
        log_audit "test_connection" "failed" "写入权限测试失败"
        return 1
    fi
    webdav_delete "$test_file" || true
    rm -f /tmp/.webdav_test_$$

    echo "SUCCESS: 写入权限正常"
    log_audit "test_connection" "success" "连接测试成功"
    return 0
}

# ==================== 备份功能 ====================

# 生成插件清单
generate_plugin_list() {
    log_info "生成已安装插件清单"

    if list_backup_packages > "$BACKUP_DIR/plugin_data/plugin_list.txt" 2>/dev/null; then
        local plugin_count
        plugin_count=$(wc -l < "$BACKUP_DIR/plugin_data/plugin_list.txt")
        if [ "$plugin_count" -eq 0 ]; then
            log_warning "未检测到需要备份的插件，插件清单为空"
        else
            log_info "插件清单生成成功，共 $plugin_count 个插件"
        fi
        return 0
    fi

    log_error "插件清单生成失败"
    : > "$BACKUP_DIR/plugin_data/plugin_list.txt"
    return 1
}

# 备份系统配置
backup_system_config() {
    log_info "备份系统配置 (/etc目录)"
    
    # 复制/etc目录，排除一些不需要的内容
    mkdir -p "$BACKUP_DIR/system_config"

    local symlink_list="/tmp/jianguoyun-system-symlinks.$$"
    if ! create_symlink_exclude_file "$symlink_list"; then
        log_error "无法生成 /etc 符号链接排除清单"
        rm -f "$symlink_list"
        return 1
    fi
    
    # 使用 tar 打包 /etc。这里必须用 -C / 和相对路径（etc/...）：
    # tar 自己会去掉绝对路径开头的 /，原来的 --exclude='/etc/init.d/*'
    # 因此永远匹配不到 etc/init.d/*，结果把 init.d、rc.d、luci 配置
    # 一起打进系统配置包，跨版本恢复时很容易把旧启动脚本盖回来。
    if tar czf "$BACKUP_DIR/system_config/etc_backup.tar.gz" \
        -C / \
        -X "$symlink_list" \
        --exclude='etc/rc.d/*' \
        --exclude='etc/uci-defaults/*' \
        --exclude='etc/apk/*' \
        --exclude='etc/opkg/*' \
        --exclude='etc/modules-boot.d/*' \
        --exclude='etc/modules.d/*' \
        --exclude='etc/init.d/*' \
        --exclude='etc/hotplug.d/*' \
        --exclude='etc/config/luci*' \
        --exclude='etc/config/jianguoyun-backup' \
        --exclude='etc/passwd' \
        --exclude='etc/passwd-*' \
        --exclude='etc/shadow' \
        --exclude='etc/shadow-*' \
        --exclude='etc/group' \
        --exclude='etc/group-*' \
        --exclude='etc/gshadow' \
        --exclude='etc/gshadow-*' \
        --exclude='etc/dropbear/*' \
        --exclude='etc/ssh/*' \
        --exclude='etc/jianguoyun-backup/local/*' \
        --exclude='etc/jianguoyun-backup/snapshots/*' \
        --exclude='etc/jianguoyun-backup/config_backup_*.tar.gz' \
        --exclude='etc/jianguoyun-backup/*.log' \
        etc 2>/dev/null; then
        rm -f "$symlink_list"
        log_info "系统配置备份成功"
        return 0
    else
        rm -f "$symlink_list"
        log_error "系统配置备份失败"
        return 1
    fi
}

# 备份插件配置
backup_plugin_config() {
    log_info "备份插件配置数据"
    
    mkdir -p "$BACKUP_DIR/plugin_data/configs"
    local failed=0
    local cfg_name
    
    # 只备份插件 UCI 配置；核心配置由系统配置包负责，当前 WebDAV 配置不入云。
    if [ -d /etc/config ]; then
        for cfg in /etc/config/*; do
            [ -f "$cfg" ] || continue
            if [ -L "$cfg" ]; then
                log_warning "跳过符号链接配置文件: $cfg"
                continue
            fi
            cfg_name=$(basename "$cfg")
            if is_core_config_name "$cfg_name"; then
                continue
            fi
            if ! cp -a "$cfg" "$BACKUP_DIR/plugin_data/configs/" 2>/dev/null; then
                log_error "备份配置文件失败: $cfg"
                failed=1
            fi
        done
        log_info "UCI配置文件备份完成"
    fi
    
    # 备份常见插件数据目录
    local dir
    for dir in $PLUGIN_DATA_DIRS; do
        if [ -L "$dir" ]; then
            log_warning "跳过符号链接插件数据目录: $dir"
            continue
        fi
        if [ -d "$dir" ]; then
            local dir_name
            dir_name=$(basename "$dir")
            mkdir -p "$BACKUP_DIR/plugin_data/app_data/$dir_name"
            if ! cp -a "$dir"/. "$BACKUP_DIR/plugin_data/app_data/$dir_name/" 2>/dev/null; then
                log_error "备份插件数据失败: $dir"
                failed=1
            fi
            log_info "备份插件数据: $dir"
        fi
    done

    # 插件数据里可能含符号链接，外层备份包的 tar 校验不接受它们。
    remove_backup_symlinks
    return "$failed"
}

# 备份插件本体（全量备份）
backup_plugin_binaries() {
    log_info "备份插件本体文件（全量备份，范围: ${FULL_BACKUP_SCOPE:-plugins}）"

    mkdir -p "$BACKUP_DIR/plugin_bin/packages"
    detect_package_manager || true
    if [ "$PKG_MANAGER" = "unknown" ]; then
        log_error "未识别包管理器，无法备份插件安装包"
        return 1
    fi

    # 先更新索引，避免新装插件/依赖在源索引里不存在而下载失败。
    if ! update_package_index; then
        log_warning "软件源索引更新失败，继续尝试用现有索引下载"
    fi

    local pkg_list
    if ! pkg_list=$(list_backup_packages); then
        log_error "获取需要备份的软件包列表失败"
        return 1
    fi

    local count=0
    local total=0
    local pkg
    for pkg in $pkg_list; do
        [ -n "$pkg" ] || continue
        total=$((total + 1))
        if download_package "$pkg" "$BACKUP_DIR/plugin_bin/packages" 2>/dev/null; then
            count=$((count + 1))
        else
            log_warning "软件包下载失败，已跳过: $pkg"
        fi
    done

    # 保存本次实际尝试的包列表，恢复时只按这份清单安装。
    printf '%s\n' "$pkg_list" > "$BACKUP_DIR/plugin_bin/package_list.txt"
    log_info "插件安装包下载完成，成功 $count/$total 个"

    if [ "$total" -gt 0 ] && [ "$count" -lt "$total" ]; then
        log_error "有 $((total - count)) 个软件包未能下载，全量备份不完整"
        return 1
    fi
    if [ "$total" -eq 0 ]; then
        log_warning "没有需要备份的软件包（可能全部被核心包过滤规则排除）"
    fi

    return 0
}

# 清理云端旧备份
cleanup_remote_backups() {
    local type="$1"
    local max_count="${2:-10}"

    case "$max_count" in
        ''|*[!0-9]*) max_count=10 ;;
    esac
    [ "$max_count" -ge 1 ] || max_count=1

    log_info "清理云端${type}旧备份，保留最近 $max_count 个"

    local tmp_all tmp_list
    tmp_all=$(mktemp /tmp/jgy_cleanup_all.XXXXXX 2>/dev/null) || return 1
    tmp_list=$(mktemp /tmp/jgy_cleanup.XXXXXX 2>/dev/null) || {
        rm -f "$tmp_all"
        return 1
    }

    if ! webdav_list "${REMOTE_ROOT}/${type}" > "$tmp_all" 2>/dev/null; then
        log_warning "无法列出云端${type}目录，跳过清理"
        rm -f "$tmp_all" "$tmp_list"
        return 1
    fi

    # 只把 .tar.gz 当备份计数，.md5 是附属文件，不能单独占一个保留名额。
    grep '\.tar\.gz$' "$tmp_all" | sort -r > "$tmp_list" || true

    local deleted=0
    local total=0
    local count=0
    local file
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        total=$((total + 1))
        count=$((count + 1))
        if [ "$count" -gt "$max_count" ]; then
            webdav_delete "${REMOTE_ROOT}/${type}/${file}" || true
            webdav_delete "${REMOTE_ROOT}/${type}/${file}.md5" || true
            log_info "删除云端旧备份: $file"
            deleted=$((deleted + 1))
        fi
    done < "$tmp_list"

    # 清理没有对应 .tar.gz 的孤立 .md5，避免目录越积越多。
    local md5
    while IFS= read -r md5; do
        case "$md5" in
            *.tar.gz.md5) ;;
            *) continue ;;
        esac
        local base="${md5%.md5}"
        if ! grep -Fqx "$base" "$tmp_list"; then
            webdav_delete "${REMOTE_ROOT}/${type}/${md5}" || true
            log_info "删除孤立校验文件: $md5"
        fi
    done < "$tmp_all"

    rm -f "$tmp_all" "$tmp_list"
    log_info "云端${type}备份清理完成：共 $total 个，删除 $deleted 个，保留 $((total - deleted)) 个"
    return 0
}

# 执行轻量备份
do_light_backup() {
    log_info "========== 开始轻量备份 =========="
    log_audit "light_backup" "running" "开始轻量备份"
    update_status "running" "10" "准备备份..."
    
    # 记录开始时间
    BACKUP_START_TIME=$(date +%s)
    BACKUP_FILE_COUNT=0
    BACKUP_TOTAL_SIZE=0
    
    read_config
    get_device_info
    prepare_temp_dir
    
    # 磁盘空间检查
    update_status "running" "15" "检查磁盘空间..."
    local estimated_size=$(estimate_backup_size "light")
    if ! check_disk_space "$LOCAL_BACKUP_DIR" "$estimated_size"; then
        log_error "磁盘空间不足，无法进行备份"
        update_status "failed" "100" "磁盘空间不足"
        log_audit "light_backup" "failed" "磁盘空间不足"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "20" "备份系统配置..."
    
    # 备份内容；任何一步失败都必须终止，不能在包不完整时继续上传。
    if ! backup_system_config; then
        log_error "系统配置备份失败，终止轻量备份"
        update_status "failed" "100" "系统配置备份失败"
        log_audit "light_backup" "failed" "系统配置备份失败"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "40" "备份插件配置..."
    if ! backup_plugin_config; then
        log_error "插件配置备份失败，终止轻量备份"
        update_status "failed" "100" "插件配置备份失败"
        log_audit "light_backup" "failed" "插件配置备份失败"
        cleanup_temp
        return 1
    fi
    if ! generate_plugin_list; then
        log_error "插件清单生成失败，终止轻量备份"
        update_status "failed" "100" "插件清单生成失败"
        log_audit "light_backup" "failed" "插件清单生成失败"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "60" "生成备份包..."
    
    # 生成备份包
    local filename="${HOSTNAME}_${MODEL}_${TIMESTAMP}.tar.gz"
    local local_file="$LOCAL_BACKUP_DIR/light_$filename"
    local remote_path="${REMOTE_ROOT}/light/$filename"
    
    log_info "生成轻量备份包: $filename"
    
    cd "$BACKUP_DIR" || {
        log_error "无法进入备份目录: $BACKUP_DIR"
        return 1
    }
    
    
    # 统计备份文件数量和原始大小
    BACKUP_FILE_COUNT=$(find "$BACKUP_DIR" -type f 2>/dev/null | wc -l)
    BACKUP_TOTAL_SIZE=$(du -sk "$BACKUP_DIR" 2>/dev/null | awk '{print $1 * 1024}')
    log_info "备份统计：共 $BACKUP_FILE_COUNT 个文件，原始大小 $((BACKUP_TOTAL_SIZE / 1024)) KB"
    if tar czf "$local_file" system_config plugin_data 2>/dev/null && [ -s "$local_file" ]; then
        local size=$(du -h "$local_file" | awk '{print $1}')
        log_success "轻量备份包生成成功，大小: $size"
        
        # 生成校验和
        update_status "running" "70" "生成校验和..."
        local checksum
        checksum=$(calculate_checksum "$local_file" "md5") || true
        if [ -z "$checksum" ]; then
            log_error "MD5 校验和生成失败，终止轻量备份"
            update_status "failed" "100" "校验和生成失败"
            log_audit "light_backup" "failed" "校验和生成失败"
            rm -f "$local_file"
            cleanup_temp
            return 1
        fi
        printf '%s  %s\n' "$checksum" "$(basename "$local_file")" > "${local_file}.md5"
        chmod 600 "${local_file}.md5" 2>/dev/null || true
        log_info "MD5校验和: $checksum"
        
        update_status "running" "80" "上传到坚果云..."
        
        # 上传到坚果云
        if webdav_upload "$local_file" "$remote_path"; then
            # 上传校验和文件
            if ! webdav_upload "${local_file}.md5" "${remote_path}.md5" 2>/dev/null; then
                log_warning "校验和文件上传失败，不影响备份文件本身"
            fi
            log_success "轻量备份上传成功"
            
            # 根据配置决定是否保留本地备份
            if [ "$KEEP_LOCAL" = "0" ]; then
                log_info "上传成功，删除本地备份文件"
                rm -f "$local_file"
                rm -f "${local_file}.md5"
            fi
            
            # 清理云端旧备份
            update_status "running" "90" "清理旧备份..."
            cleanup_remote_backups "light" "$MAX_REMOTE_BACKUPS" || log_warning "云端旧备份清理失败，不影响本次备份"
            
            # 清理本地旧备份
            cleanup_local_backups "light" || log_warning "本地旧备份清理失败，不影响本次备份"
            
            cleanup_temp
            
            # 计算耗时
            BACKUP_END_TIME=$(date +%s)
            local duration=$((BACKUP_END_TIME - BACKUP_START_TIME))
            local duration_str=""
            if [ "$duration" -ge 60 ]; then
                duration_str="$((duration / 60))分$((duration % 60))秒"
            else
                duration_str="${duration}秒"
            fi
            
            # 统计信息
            log_info "========== 轻量备份完成 =========="
            log_success "备份统计："
            log_success "  • 备份文件: $filename"
            log_success "  • 备份大小: $size"
            log_success "  • 文件数量: $BACKUP_FILE_COUNT 个"
            log_success "  • 原始大小: $((BACKUP_TOTAL_SIZE / 1024)) KB"
            log_success "  • 备份类型: 轻量备份"
            log_success "  • 耗时: $duration_str"
            log_success "  • 云端保留: $MAX_REMOTE_BACKUPS 个"
            
            update_status "success" "100" "轻量备份完成（耗时 $duration_str）"
            log_audit "light_backup" "success" "备份完成，大小: $size，耗时: $duration_str"
            return 0
        else
            log_error "轻量备份上传失败，本地文件已保留: $local_file"
            update_status "failed" "100" "上传失败"
            log_audit "light_backup" "failed" "上传失败"
            cleanup_temp
            return 1
        fi
    else
        log_error "轻量备份包生成失败"
        update_status "failed" "100" "备份包生成失败"
        log_audit "light_backup" "failed" "备份包生成失败"
        cleanup_temp
        return 1
    fi
}

# 执行全量备份
do_full_backup() {
    log_info "========== 开始全量备份 =========="
    log_audit "full_backup" "running" "开始全量备份"
    update_status "running" "5" "准备备份..."
    
    # 记录开始时间
    BACKUP_START_TIME=$(date +%s)
    BACKUP_FILE_COUNT=0
    BACKUP_TOTAL_SIZE=0
    
    read_config
    get_device_info
    prepare_temp_dir
    
    # 磁盘空间检查
    update_status "running" "10" "检查磁盘空间..."
    local estimated_size=$(estimate_backup_size "full")
    if ! check_disk_space "$LOCAL_BACKUP_DIR" "$estimated_size"; then
        log_error "磁盘空间不足，无法进行备份"
        update_status "failed" "100" "磁盘空间不足"
        log_audit "full_backup" "failed" "磁盘空间不足"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "15" "备份系统配置..."
    
    # 备份内容；任何一步失败都必须终止，不能在包不完整时继续上传。
    if ! backup_system_config; then
        log_error "系统配置备份失败，终止全量备份"
        update_status "failed" "100" "系统配置备份失败"
        log_audit "full_backup" "failed" "系统配置备份失败"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "30" "备份插件配置..."
    if ! backup_plugin_config; then
        log_error "插件配置备份失败，终止全量备份"
        update_status "failed" "100" "插件配置备份失败"
        log_audit "full_backup" "failed" "插件配置备份失败"
        cleanup_temp
        return 1
    fi
    if ! generate_plugin_list; then
        log_error "插件清单生成失败，终止全量备份"
        update_status "failed" "100" "插件清单生成失败"
        log_audit "full_backup" "failed" "插件清单生成失败"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "50" "备份插件本体..."
    if ! backup_plugin_binaries; then
        log_error "插件本体备份失败，终止全量备份"
        update_status "failed" "100" "插件本体备份失败（可能有软件包下载失败）"
        log_audit "full_backup" "failed" "插件本体备份失败"
        cleanup_temp
        return 1
    fi
    
    update_status "running" "70" "生成备份包..."
    
    # 生成备份包
    local filename="${HOSTNAME}_${MODEL}_${TIMESTAMP}.tar.gz"
    local local_file="$LOCAL_BACKUP_DIR/full_$filename"
    local remote_path="${REMOTE_ROOT}/full/$filename"
    
    log_info "生成全量备份包: $filename"
    
    cd "$BACKUP_DIR" || {
        log_error "无法进入备份目录: $BACKUP_DIR"
        return 1
    }
    
    
    # 统计备份文件数量和原始大小
    BACKUP_FILE_COUNT=$(find "$BACKUP_DIR" -type f 2>/dev/null | wc -l)
    BACKUP_TOTAL_SIZE=$(du -sk "$BACKUP_DIR" 2>/dev/null | awk '{print $1 * 1024}')
    log_info "备份统计：共 $BACKUP_FILE_COUNT 个文件，原始大小 $((BACKUP_TOTAL_SIZE / 1024)) KB"
    if tar czf "$local_file" system_config plugin_data plugin_bin 2>/dev/null && [ -s "$local_file" ]; then
        local size=$(du -h "$local_file" | awk '{print $1}')
        log_success "全量备份包生成成功，大小: $size"
        
        # 生成校验和
        update_status "running" "80" "生成校验和..."
        local checksum
        checksum=$(calculate_checksum "$local_file" "md5") || true
        if [ -z "$checksum" ]; then
            log_error "MD5 校验和生成失败，终止全量备份"
            update_status "failed" "100" "校验和生成失败"
            log_audit "full_backup" "failed" "校验和生成失败"
            rm -f "$local_file"
            cleanup_temp
            return 1
        fi
        printf '%s  %s\n' "$checksum" "$(basename "$local_file")" > "${local_file}.md5"
        chmod 600 "${local_file}.md5" 2>/dev/null || true
        log_info "MD5校验和: $checksum"
        
        update_status "running" "85" "上传到坚果云..."
        
        # 上传到坚果云
        if webdav_upload "$local_file" "$remote_path"; then
            # 上传校验和文件
            if ! webdav_upload "${local_file}.md5" "${remote_path}.md5" 2>/dev/null; then
                log_warning "校验和文件上传失败，不影响备份文件本身"
            fi
            log_success "全量备份上传成功"
            
            # 根据配置决定是否保留本地备份
            if [ "$KEEP_LOCAL" = "0" ]; then
                log_info "上传成功，删除本地备份文件"
                rm -f "$local_file"
                rm -f "${local_file}.md5"
            fi
            
            # 清理云端旧备份
            update_status "running" "95" "清理旧备份..."
            cleanup_remote_backups "full" "$MAX_REMOTE_BACKUPS" || log_warning "云端旧备份清理失败，不影响本次备份"
            
            # 清理本地旧备份
            cleanup_local_backups "full" || log_warning "本地旧备份清理失败，不影响本次备份"
            
            cleanup_temp
            
            # 计算耗时
            BACKUP_END_TIME=$(date +%s)
            local duration=$((BACKUP_END_TIME - BACKUP_START_TIME))
            local duration_str=""
            if [ "$duration" -ge 60 ]; then
                duration_str="$((duration / 60))分$((duration % 60))秒"
            else
                duration_str="${duration}秒"
            fi
            
            # 统计信息
            log_info "========== 全量备份完成 =========="
            log_success "备份统计："
            log_success "  • 备份文件: $filename"
            log_success "  • 备份大小: $size"
            log_success "  • 文件数量: $BACKUP_FILE_COUNT 个"
            log_success "  • 原始大小: $((BACKUP_TOTAL_SIZE / 1024)) KB"
            log_success "  • 备份类型: 全量备份"
            log_success "  • 耗时: $duration_str"
            log_success "  • 云端保留: $MAX_REMOTE_BACKUPS 个"
            
            update_status "success" "100" "全量备份完成（耗时 $duration_str）"
            log_audit "full_backup" "success" "备份完成，大小: $size，耗时: $duration_str"
            return 0
        else
            log_error "全量备份上传失败，本地文件已保留: $local_file"
            update_status "failed" "100" "上传失败"
            log_audit "full_backup" "failed" "上传失败"
            cleanup_temp
            return 1
        fi
    else
        log_error "全量备份包生成失败"
        update_status "failed" "100" "备份包生成失败"
        log_audit "full_backup" "failed" "备份包生成失败"
        cleanup_temp
        return 1
    fi
}

# 清理本地旧备份
cleanup_local_backups() {
    local type="$1"
    local max_count="${MAX_LOCAL_BACKUPS:-0}"

    case "$max_count" in
        ''|*[!0-9]*) max_count=0 ;;
    esac

    log_info "清理本地${type}旧备份，保留最近 $max_count 个"

    local count=0
    local tmp_list
    tmp_list=$(mktemp /tmp/jgy_local_cleanup.XXXXXX 2>/dev/null) || return 1

    # 空目录时 ls 会返回 2；在 set -e 下会直接杀掉备份流程。
    # find 无匹配时返回 0，且按文件名倒序即可对应时间戳倒序。
    find "$LOCAL_BACKUP_DIR" -maxdepth 1 -type f -name "${type}_*.tar.gz" -print 2>/dev/null |
        sort -r > "$tmp_list" || true

    local file
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        count=$((count + 1))
        if [ "$count" -gt "$max_count" ]; then
            rm -f "$file"
            rm -f "${file}.md5"
            log_info "删除旧备份: $(basename "$file")"
        fi
    done < "$tmp_list"
    rm -f "$tmp_list"
    return 0
}

# ==================== 恢复功能 ====================

# 解压前检查 tar 成员，拒绝绝对路径和 ..，避免从云端备份里恢复出
# 能写到 /etc 之外的文件（WebDAV 文件被替换或旧备份被污染时尤其重要）。
validate_tar_safe() {
    local archive="$1"
    local list filtered

    [ -f "$archive" ] || return 1
    list=$(mktemp /tmp/jgy-tar-list.XXXXXX 2>/dev/null) || return 1
    filtered=$(mktemp /tmp/jgy-tar-filtered.XXXXXX 2>/dev/null) || {
        rm -f "$list"
        return 1
    }

    if ! tar tvzf "$archive" > "$list" 2>/dev/null; then
        rm -f "$list" "$filtered"
        return 1
    fi

    # 兼容旧版本备份：标准 OpenWrt 的 /etc/resolv.conf 等运行时文件是
    # 符号链接，旧备份会原样打包。恢复侧会显式排除这些路径，因此在校验
    # 清单里先把它们过滤掉；其他符号链接仍然拒绝。
    grep -vE '(^| )(\./)?etc/(resolv\.conf|mtab|localtime)( |$)' "$list" > "$filtered" 2>/dev/null || true

    # 拒绝绝对路径和 ..
    if grep -qE '(^| )/|(^|/)\.\.(/|$)' "$filtered"; then
        rm -f "$list" "$filtered"
        return 1
    fi

    # 只允许普通文件和目录。符号链接、硬链接、块/字符设备、FIFO、socket
    # 都可能在解压时写到目标目录之外或产生设备节点。
    if awk 'NF { t = substr($1, 1, 1); if (t != "-" && t != "d") exit 1 }' "$filtered"; then
        rm -f "$list" "$filtered"
        return 0
    fi

    rm -f "$list" "$filtered"
    return 1
}

# 创建当前配置快照
create_snapshot() {
    log_info "创建当前配置快照（恢复前保护）"
    
    get_device_info
    local snapshot_file="$SNAPSHOT_STORAGE_DIR/snapshot_${TIMESTAMP}.tar.gz"
    local symlink_list="/tmp/jianguoyun-snapshot-symlinks.$$"
    
    mkdir -p "$SNAPSHOT_DIR"
    mkdir -p "$SNAPSHOT_STORAGE_DIR"
    chmod 700 "$SNAPSHOT_STORAGE_DIR" 2>/dev/null || true

    if ! create_symlink_exclude_file "$symlink_list"; then
        log_error "无法生成 /etc 符号链接排除清单"
        rm -f "$symlink_list"
        return 1
    fi
    
    # 备份整个 /etc 目录（排除运行时生成的文件）。
    # 和 backup_system_config 一样使用 -C / + 相对路径，否则 exclude 不生效。
    log_info "备份整个 /etc 目录到快照..."
    cd /
    if tar czf "$snapshot_file" \
        -C / \
        -X "$symlink_list" \
        --exclude='etc/rc.d/*' \
        --exclude='etc/uci-defaults/*' \
        --exclude='etc/apk/*' \
        --exclude='etc/opkg/*' \
        --exclude='etc/modules-boot.d/*' \
        --exclude='etc/modules.d/*' \
        --exclude='etc/init.d/*' \
        --exclude='etc/hotplug.d/*' \
        --exclude='etc/config/luci*' \
        --exclude='etc/config/jianguoyun-backup' \
        --exclude='etc/passwd' \
        --exclude='etc/passwd-*' \
        --exclude='etc/shadow' \
        --exclude='etc/shadow-*' \
        --exclude='etc/group' \
        --exclude='etc/group-*' \
        --exclude='etc/gshadow' \
        --exclude='etc/gshadow-*' \
        --exclude='etc/dropbear/*' \
        --exclude='etc/ssh/*' \
        --exclude='etc/jianguoyun-backup/local/*' \
        --exclude='etc/jianguoyun-backup/snapshots/*' \
        --exclude='etc/jianguoyun-backup/config_backup_*.tar.gz' \
        --exclude='etc/jianguoyun-backup/*.log' \
        etc 2>/dev/null; then
        cd /
        rm -f "$symlink_list"
        rm -rf "$SNAPSHOT_DIR"
        
        if [ -s "$snapshot_file" ]; then
            local size=$(du -h "$snapshot_file" | awk '{print $1}')
            log_success "配置快照已保存: $snapshot_file (大小: $size)"
            # 清理旧快照；清理失败不能让已经成功的快照变成恢复失败
            cleanup_snapshots || log_warning "旧快照清理失败，不影响本次快照"
            log_info "提示：快照不包含登录账号和当前 WebDAV 配置，避免泄露凭据"
            return 0
        else
            cd /
            rm -rf "$SNAPSHOT_DIR"
            log_error "配置快照创建失败：文件为空"
            rm -f "$snapshot_file"
            return 1
        fi
    else
        cd /
        rm -f "$symlink_list"
        rm -rf "$SNAPSHOT_DIR"
        log_error "配置快照创建失败：tar命令执行失败"
        rm -f "$snapshot_file"
        return 1
    fi
}

# 列出云端备份文件

# 清理旧快照（保留最近 MAX_SNAPSHOTS 个）
cleanup_snapshots() {
    if [ ! -d "$SNAPSHOT_STORAGE_DIR" ]; then
        return 0
    fi

    local max_count="${MAX_SNAPSHOTS:-5}"
    case "$max_count" in
        ''|*[!0-9]*) max_count=5 ;;
    esac

    log_info "清理旧快照，保留最近 $max_count 个"

    local count=0
    local tmp_list
    tmp_list=$(mktemp /tmp/jgy_snap_cleanup.XXXXXX 2>/dev/null) || return 1

    find "$SNAPSHOT_STORAGE_DIR" -maxdepth 1 -type f -name 'snapshot_*.tar.gz' -print 2>/dev/null |
        sort -r > "$tmp_list" || true

    local file
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        count=$((count + 1))
        if [ "$count" -gt "$max_count" ]; then
            rm -f "$file"
            log_info "删除旧快照: $(basename "$file")"
        fi
    done < "$tmp_list"
    rm -f "$tmp_list"

    return 0
}
list_remote_backups() {
    read_config

    local rc=0
    local out

    echo "=== 轻量备份 ==="
    if out=$(webdav_list "${REMOTE_ROOT}/light" 2>/dev/null); then
        printf '%s\n' "$out" | grep '\.tar\.gz$' || true
    else
        echo "无法获取轻量备份列表"
        rc=1
    fi

    echo ""
    echo "=== 全量备份 ==="
    if out=$(webdav_list "${REMOTE_ROOT}/full" 2>/dev/null); then
        printf '%s\n' "$out" | grep '\.tar\.gz$' || true
    else
        echo "无法获取全量备份列表"
        rc=1
    fi

    return "$rc"
}

# 下载备份文件
download_backup() {
    local type="$1"
    local filename="$2"
    
    # 参数验证 - 防止路径遍历和注入
    case "$type" in
        light|full) ;;
        *)
            echo "错误：无效的备份类型"
            return 1
            ;;
    esac
    
    # 验证文件名，只允许安全字符，防止路径遍历
    if ! validate_filename "$filename"; then
        echo "错误：文件名包含非法字符"
        return 1
    fi
    
    read_config

    mkdir -p "$LOCAL_BACKUP_DIR" 2>/dev/null || {
        echo "错误：无法创建本地下载目录"
        return 1
    }
    chmod 700 "$LOCAL_BACKUP_DIR" 2>/dev/null || true

    local remote_path="${REMOTE_ROOT}/${type}/${filename}"
    local local_file="$LOCAL_BACKUP_DIR/download_${filename}"
    
    if webdav_download "$remote_path" "$local_file"; then
        echo "文件已下载到: $local_file"
        log_audit "download" "success" "下载 $type/$filename"
        return 0
    else
        echo "下载失败"
        log_audit "download" "failed" "下载 $type/$filename 失败"
        return 1
    fi
}

# 恢复系统配置
restore_system_config() {
    local backup_dir="$1"
    
    log_info "恢复系统配置"
    
    if [ -f "$backup_dir/system_config/etc_backup.tar.gz" ]; then
        if ! validate_tar_safe "$backup_dir/system_config/etc_backup.tar.gz"; then
            log_error "系统配置包包含非法路径，拒绝解压"
            return 1
        fi

        # 恢复配置（快照已在 do_restore 开头创建）
        cd / || {
            log_error "无法进入根目录"
            return 1
        }
        
        # 对旧版本插件生成的备份也做同样的过滤：那时备份里可能已经
        # 打进了 init.d/rc.d、apk/opkg 状态和 luci 配置，直接解压会盖掉
        # 新固件的启动脚本和包管理器状态。--exclude 只影响本次解压，
        # 不会改动备份文件本身。
        if tar --exclude='etc/init.d/*' \
            --exclude='./etc/init.d/*' \
            --exclude='etc/rc.d/*' \
            --exclude='./etc/rc.d/*' \
            --exclude='etc/uci-defaults/*' \
            --exclude='./etc/uci-defaults/*' \
            --exclude='etc/apk/*' \
            --exclude='./etc/apk/*' \
            --exclude='etc/opkg/*' \
            --exclude='./etc/opkg/*' \
            --exclude='etc/modules-boot.d/*' \
            --exclude='./etc/modules-boot.d/*' \
            --exclude='etc/modules.d/*' \
            --exclude='./etc/modules.d/*' \
            --exclude='etc/hotplug.d/*' \
            --exclude='./etc/hotplug.d/*' \
            --exclude='etc/config/luci*' \
            --exclude='./etc/config/luci*' \
            --exclude='etc/resolv.conf' \
            --exclude='./etc/resolv.conf' \
            --exclude='etc/mtab' \
            --exclude='./etc/mtab' \
            --exclude='etc/localtime' \
            --exclude='./etc/localtime' \
            --exclude='etc/passwd' \
            --exclude='./etc/passwd' \
            --exclude='etc/passwd-*' \
            --exclude='./etc/passwd-*' \
            --exclude='etc/shadow' \
            --exclude='./etc/shadow' \
            --exclude='etc/shadow-*' \
            --exclude='./etc/shadow-*' \
            --exclude='etc/group' \
            --exclude='./etc/group' \
            --exclude='etc/group-*' \
            --exclude='./etc/group-*' \
            --exclude='etc/gshadow' \
            --exclude='./etc/gshadow' \
            --exclude='etc/gshadow-*' \
            --exclude='./etc/gshadow-*' \
            --exclude='etc/dropbear/*' \
            --exclude='./etc/dropbear/*' \
            --exclude='etc/ssh/*' \
            --exclude='./etc/ssh/*' \
            --exclude='etc/config/jianguoyun-backup' \
            --exclude='./etc/config/jianguoyun-backup' \
            --exclude='etc/config/jianguoyun-backup/*' \
            --exclude='./etc/config/jianguoyun-backup/*' \
            --exclude='etc/jianguoyun-backup/local/*' \
            --exclude='./etc/jianguoyun-backup/local/*' \
            --exclude='etc/jianguoyun-backup/snapshots/*' \
            --exclude='./etc/jianguoyun-backup/snapshots/*' \
            --exclude='etc/jianguoyun-backup/config_backup_*.tar.gz' \
            --exclude='./etc/jianguoyun-backup/config_backup_*.tar.gz' \
            --exclude='etc/jianguoyun-backup/*.log' \
            --exclude='./etc/jianguoyun-backup/*.log' \
            -xzf "$backup_dir/system_config/etc_backup.tar.gz" 2>/dev/null; then
            # 提交 UCI 变更；commit 失败不能假装恢复成功。
            if ! uci commit 2>/dev/null; then
                log_error "系统配置已解压，但 uci commit 失败"
                return 1
            fi
            log_success "系统配置恢复成功"
            log_warning "已跳过登录/SSH/当前 WebDAV 配置，避免跨设备恢复后锁死登录"
            return 0
        else
            log_error "系统配置恢复失败"
            return 1
        fi
    else
        log_error "备份包中没有系统配置"
        return 1
    fi
}

# 恢复插件配置
restore_plugin_config() {
    local backup_dir="$1"
    
    log_info "恢复插件配置"
    
    # 配置恢复失败时不再继续覆盖插件数据，保持 fail-fast。
    if ! restore_plugin_config_all "$backup_dir"; then
        log_error "插件 UCI 配置恢复失败"
        return 1
    fi
    if ! restore_plugin_appdata_all "$backup_dir"; then
        log_error "插件数据恢复失败"
        return 1
    fi

    log_success "插件配置恢复完成"
    return 0
}

# 恢复所有插件的UCI配置
restore_plugin_config_all() {
    local backup_dir="$1"

    log_info "恢复所有插件UCI配置"

    if [ -d "$backup_dir/plugin_data/configs" ]; then
        local failed=0
        local cfg
        for cfg in "$backup_dir/plugin_data/configs"/*; do
            [ -f "$cfg" ] || continue
            if is_core_config_name "$(basename "$cfg")"; then
                continue
            fi
            if ! cp -a "$cfg" /etc/config/ 2>/dev/null; then
                log_error "恢复 UCI 配置失败: $(basename "$cfg")"
                failed=1
            fi
        done
        if ! uci commit 2>/dev/null; then
            log_error "恢复 UCI 配置后 uci commit 失败"
            failed=1
        fi
        if [ "$failed" -eq 0 ]; then
            log_info "UCI配置恢复完成"
            return 0
        fi
        return 1
    else
        # 没有插件配置是正常的（备份时就没有装这些插件），不算恢复失败。
        log_info "备份包中没有插件配置，跳过"
        return 0
    fi
}

# 恢复单个插件的UCI配置
restore_single_plugin_config() {
    local backup_dir="$1"
    local plugin_name="$2"

    if ! validate_filename "$plugin_name"; then
        log_error "无效的插件名: $plugin_name"
        return 1
    fi

    # 当前 WebDAV 配置和核心 UCI 配置都不能由“插件配置”入口覆盖；
    # 核心配置只通过 system_only/full_offline 的系统配置包恢复。
    if is_core_config_name "$plugin_name"; then
        log_warning "跳过核心/当前配置: $plugin_name"
        return 0
    fi

    log_info "恢复插件配置: $plugin_name"

    local config_file="$backup_dir/plugin_data/configs/$plugin_name"
    if [ -f "$config_file" ]; then
        if ! cp -a "$config_file" /etc/config/ 2>/dev/null; then
            log_error "恢复插件配置失败: $plugin_name"
            return 1
        fi
        if ! uci commit "$plugin_name" 2>/dev/null; then
            log_error "提交插件配置失败: $plugin_name"
            return 1
        fi
        log_info "插件配置恢复完成: $plugin_name"
        return 0
    else
        log_error "备份包中没有插件配置: $plugin_name"
        return 1
    fi
}

# 恢复所有插件的数据目录
restore_plugin_appdata_all() {
    local backup_dir="$1"

    log_info "恢复所有插件数据目录"

    if [ -d "$backup_dir/plugin_data/app_data" ]; then
        local count=0
        local failed=0
        local app_dir app_name target_dir
        for app_dir in "$backup_dir/plugin_data/app_data"/*; do
            [ -d "$app_dir" ] || continue
            app_name=$(basename "$app_dir")
            if ! is_allowed_appdata_name "$app_name"; then
                log_warning "跳过未在允许列表中的插件数据目录: $app_name"
                continue
            fi
            target_dir="/etc/$app_name"
            if [ -L "$target_dir" ]; then
                log_error "目标目录是符号链接，拒绝恢复: $target_dir"
                failed=1
                continue
            fi
            if ! mkdir -p "$target_dir" 2>/dev/null; then
                log_error "创建插件数据目录失败: $target_dir"
                failed=1
                continue
            fi
            # 用 dir/. 复制，包含隐藏文件；cp -a dir/* 会漏掉 . 开头的文件。
            if ! cp -a "$app_dir"/. "$target_dir/" 2>/dev/null; then
                log_error "恢复插件数据失败: $app_name"
                failed=1
                continue
            fi
            log_info "恢复插件数据: $app_name"
            count=$((count + 1))
        done
        log_info "插件数据恢复完成，成功 $count 个"
        [ "$failed" -eq 0 ] && return 0
        return 1
    else
        # 备份包里没有插件数据目录是正常情况（没有安装这些插件），
        # 不应让整个恢复被判定为失败。
        log_info "备份包中没有插件数据目录，跳过"
        return 0
    fi
}

# 恢复单个插件的数据目录
restore_single_plugin_appdata() {
    local backup_dir="$1"
    local plugin_name="$2"

    if ! validate_filename "$plugin_name"; then
        log_error "无效的插件名: $plugin_name"
        return 1
    fi
    if ! is_allowed_appdata_name "$plugin_name"; then
        log_error "不允许恢复到该目录: /etc/$plugin_name"
        return 1
    fi

    log_info "恢复插件数据: $plugin_name"

    local app_dir="$backup_dir/plugin_data/app_data/$plugin_name"
    if [ -d "$app_dir" ]; then
        local target_dir="/etc/$plugin_name"
        if [ -L "$target_dir" ]; then
            log_error "目标目录是符号链接，拒绝恢复: $target_dir"
            return 1
        fi
        if ! mkdir -p "$target_dir" 2>/dev/null; then
            log_error "创建插件数据目录失败: $target_dir"
            return 1
        fi
        if ! cp -a "$app_dir"/. "$target_dir/" 2>/dev/null; then
            log_error "恢复插件数据失败: $plugin_name"
            return 1
        fi
        log_info "插件数据恢复完成: $plugin_name"
        return 0
    else
        log_warning "备份包中没有插件数据: $plugin_name"
        return 1
    fi
}

# 仅重装插件（不恢复配置）
reinstall_plugins_only() {
    local backup_dir="$1"
    
    log_info "仅重装插件，不恢复配置"
    
    if [ ! -f "$backup_dir/plugin_data/plugin_list.txt" ]; then
        # 轻量备份本来就没有插件清单，不应把“没有可装插件”当成恢复失败。
        log_warning "备份包中没有插件清单，跳过插件重装"
        return 0
    fi
    
    if ! reinstall_plugins "$backup_dir"; then
        return 1
    fi
    return 0
}

# 列出备份包中可恢复的插件
list_backup_plugins() {
    local backup_dir="$1"
    local output_type="${2:-all}"  # configs, appdata, all
    
    log_info "列出备份包中的插件"
    
    local configs_dir="$backup_dir/plugin_data/configs"
    local appdata_dir="$backup_dir/plugin_data/app_data"
    
    case "$output_type" in
        configs)
            if [ -d "$configs_dir" ]; then
                ls -1 "$configs_dir" 2>/dev/null
            fi
            ;;
        appdata)
            if [ -d "$appdata_dir" ]; then
                ls -1 "$appdata_dir" 2>/dev/null
            fi
            ;;
        all)
            echo "=== 插件配置列表 ==="
            if [ -d "$configs_dir" ]; then
                ls -1 "$configs_dir" 2>/dev/null
            else
                echo "(无)"
            fi
            echo ""
            echo "=== 插件数据列表 ==="
            if [ -d "$appdata_dir" ]; then
                ls -1 "$appdata_dir" 2>/dev/null
            else
                echo "(无)"
            fi
            ;;
    esac
    
    return 0
}

# 自定义恢复入口
do_restore_custom() {
    local backup_dir="$1"
    local options="$2"  # 格式：system=1,config=all,appdata=none,reinstall=1
                        # 或者：system=1,config=plugin1:plugin2,appdata=plugin1,reinstall=0
    
    log_info "执行自定义恢复"
    
    local success_count=0
    local fail_count=0
    local total_count=0
    
    # 解析选项（用 grep/cut 方式，避免子 shell 问题）
    local opt_system=0
    local opt_config="none"  # none, all, 或插件列表
    local opt_appdata="none"  # none, all, 或插件列表
    local opt_reinstall=0
    
    # 提取每个选项的值。缺项时 grep 返回 1，不能让它触发 set -e。
    local val_system val_config val_appdata val_reinstall
    val_system=$(echo "$options" | tr ',' '\n' | grep "^system=" | cut -d'=' -f2 || true)
    val_config=$(echo "$options" | tr ',' '\n' | grep "^config=" | cut -d'=' -f2 || true)
    val_appdata=$(echo "$options" | tr ',' '\n' | grep "^appdata=" | cut -d'=' -f2 || true)
    val_reinstall=$(echo "$options" | tr ',' '\n' | grep "^reinstall=" | cut -d'=' -f2 || true)
    
    [ "$val_system" = "1" ] && opt_system=1
    [ -n "$val_config" ] && opt_config="$val_config"
    [ -n "$val_appdata" ] && opt_appdata="$val_appdata"
    [ "$val_reinstall" = "1" ] && opt_reinstall=1
    
    log_info "恢复选项: system=$opt_system, config=$opt_config, appdata=$opt_appdata, reinstall=$opt_reinstall"
    
    # 1. 恢复系统配置
    local system_failed=0
    if [ "$opt_system" -eq 1 ]; then
        total_count=$((total_count + 1))
        if restore_system_config "$backup_dir"; then
            success_count=$((success_count + 1))
        else
            system_failed=1
            fail_count=$((fail_count + 1))
        fi
    fi

    # 系统配置失败时继续覆盖插件配置/重装没有意义，直接停止。
    if [ "$system_failed" -eq 1 ]; then
        log_error "系统配置恢复失败，跳过后续插件配置/重装"
        return 1
    fi
    
    # 2. 恢复插件配置
    if [ "$opt_config" != "none" ]; then
        total_count=$((total_count + 1))
        if [ "$opt_config" = "all" ]; then
            if restore_plugin_config_all "$backup_dir"; then
                success_count=$((success_count + 1))
            else
                fail_count=$((fail_count + 1))
            fi
        else
            # 自定义插件列表（冒号分隔）
            local plugins="$opt_config"
            local plugins_success=0
            local plugins_fail=0
            local plugin_name
            
            # 用 for 循环遍历（插件名不含空格，安全）
            local old_ifs="$IFS"
            IFS=':'
            for plugin_name in $plugins; do
                IFS="$old_ifs"
                [ -z "$plugin_name" ] && continue
                # 验证插件名
                if ! validate_filename "$plugin_name"; then
                    log_error "跳过无效插件名: $plugin_name"
                    plugins_fail=$((plugins_fail + 1))
                    continue
                fi
                if restore_single_plugin_config "$backup_dir" "$plugin_name"; then
                    plugins_success=$((plugins_success + 1))
                else
                    plugins_fail=$((plugins_fail + 1))
                fi
            done
            IFS="$old_ifs"
            
            if [ "$plugins_success" -gt 0 ]; then
                success_count=$((success_count + 1))
            fi
            if [ "$plugins_fail" -gt 0 ]; then
                fail_count=$((fail_count + 1))
            fi
            log_info "插件配置恢复: 成功 $plugins_success，失败 $plugins_fail"
        fi
    fi
    
    # 3. 恢复插件数据
    if [ "$opt_appdata" != "none" ]; then
        total_count=$((total_count + 1))
        if [ "$opt_appdata" = "all" ]; then
            if restore_plugin_appdata_all "$backup_dir"; then
                success_count=$((success_count + 1))
            else
                fail_count=$((fail_count + 1))
            fi
        else
            # 自定义插件列表（冒号分隔）
            local plugins="$opt_appdata"
            local plugins_success=0
            local plugins_fail=0
            local plugin_name
            
            # 用 for 循环遍历（插件名不含空格，安全）
            local old_ifs="$IFS"
            IFS=':'
            for plugin_name in $plugins; do
                IFS="$old_ifs"
                [ -z "$plugin_name" ] && continue
                if ! validate_filename "$plugin_name"; then
                    log_error "跳过无效插件名: $plugin_name"
                    plugins_fail=$((plugins_fail + 1))
                    continue
                fi
                if restore_single_plugin_appdata "$backup_dir" "$plugin_name"; then
                    plugins_success=$((plugins_success + 1))
                else
                    plugins_fail=$((plugins_fail + 1))
                fi
            done
            IFS="$old_ifs"
            
            if [ "$plugins_success" -gt 0 ]; then
                success_count=$((success_count + 1))
            fi
            if [ "$plugins_fail" -gt 0 ]; then
                fail_count=$((fail_count + 1))
            fi
            log_info "插件数据恢复: 成功 $plugins_success，失败 $plugins_fail"
        fi
    fi
    
    # 4. 重装插件
    if [ "$opt_reinstall" -eq 1 ]; then
        total_count=$((total_count + 1))
        if reinstall_plugins "$backup_dir"; then
            success_count=$((success_count + 1))
        else
            fail_count=$((fail_count + 1))
        fi
    fi
    
    log_info "自定义恢复完成: 总计 $total_count 项，成功 $success_count，失败 $fail_count"
    
    if [ "$fail_count" -eq 0 ]; then
        return 0
    else
        return 1
    fi
}

# 根据插件清单重装插件
reinstall_plugins() {
    local backup_dir="$1"
    
    log_info "根据插件清单批量重装插件"
    
    if [ ! -f "$backup_dir/plugin_data/plugin_list.txt" ]; then
        log_error "插件清单文件不存在"
        return 1
    fi
    
    # 更新软件包列表
    log_info "更新软件包列表..."
    if ! update_package_index; then
        log_warning "软件包索引更新失败，继续尝试用现有索引安装"
    fi
    
    local success=0
    local failed=0
    local total=0
    
    while IFS= read -r line; do
        local pkg
        pkg=$(echo "$line" | awk '{print $1}')
        [ -z "$pkg" ] && continue

        # 旧备份的 plugin_list.txt 可能包含核心包，不能在这里重装内核/基础包。
        if is_core_package "$pkg"; then
            log_warning "跳过核心包: $pkg"
            continue
        fi

        # 检查是否已安装
        if is_package_installed "$pkg"; then
            continue
        fi
        
        total=$((total + 1))
        
        if install_package "$pkg"; then
            success=$((success + 1))
            log_info "安装成功: $pkg"
        else
            failed=$((failed + 1))
            log_error "安装失败: $pkg"
        fi
    done < "$backup_dir/plugin_data/plugin_list.txt"
    
    log_info "插件重装完成: 总计 $total，成功 $success，失败 $failed"
    if [ "$failed" -gt 0 ]; then
        return 1
    fi
    return 0
}

# 离线安装插件（全量备份）
offline_install_plugins() {
    local backup_dir="$1"
    
    log_info "离线安装插件（全量恢复）"
    
    if [ ! -d "$backup_dir/plugin_bin/packages" ]; then
        log_warning "备份包中没有插件安装包目录，跳过离线安装"
        return 0
    fi
    
    if ! detect_package_manager; then
        log_error "未识别包管理器，无法离线安装插件"
        return 1
    fi
    
    local success=0
    local failed=0
    
    # 根据包管理器确定文件扩展名
    local pkg_ext="ipk"
    local other_ext="apk"
    if [ "$PKG_MANAGER" = "apk" ]; then
        pkg_ext="apk"
        other_ext="ipk"
    fi

    # 24.10 的 .ipk 备份不能直接在 25.12 上离线安装，反过来也一样。
    # 如果只按当前扩展名 glob，目录里全是另一种格式时会静默安装 0 个包，
    # 最后还报“恢复完成”。这里显式识别并给出可读错误。
    local has_current=0
    local has_other=0
    for pkg_file in "$backup_dir/plugin_bin/packages"/*; do
        [ -f "$pkg_file" ] || continue
        case "$pkg_file" in
            *."$pkg_ext") has_current=1 ;;
            *."$other_ext") has_other=1 ;;
        esac
    done

    if [ "$has_current" -eq 0 ]; then
        if [ "$has_other" -eq 1 ]; then
            log_error "备份包是 .${other_ext} 格式，与当前 ${pkg_ext} 包管理器不兼容，请用对应固件版本的备份恢复"
            return 1
        fi
        # 没有插件包（例如系统只有核心包）是正常情况，配置恢复成功即可。
        log_warning "备份包中没有离线安装包，跳过插件安装"
        return 0
    fi

    if [ "$PKG_MANAGER" = "apk" ]; then
        # apk 必须整组安装：只装单个包时，依赖包即使就在同一目录，
        # apk 也不会自动从本地文件解析依赖，会报 unsatisfied dependency。
        set -- "$backup_dir/plugin_bin/packages"/*.${pkg_ext}
        if install_package_files "$@"; then
            success=$#
        else
            log_warning "整组安装失败，改为逐个重试以尽量恢复"
            for pkg_file in "$@"; do
                if install_package "$pkg_file"; then
                    success=$((success + 1))
                else
                    failed=$((failed + 1))
                fi
            done
        fi
    else
        for pkg_file in "$backup_dir/plugin_bin/packages"/*.${pkg_ext}; do
            if [ -f "$pkg_file" ]; then
                if install_package "$pkg_file"; then
                    success=$((success + 1))
                else
                    failed=$((failed + 1))
                fi
            fi
        done
    fi
    
    log_info "离线插件安装完成: 成功 $success，失败 $failed"
    if [ "$failed" -gt 0 ]; then
        return 1
    fi
    return 0
}

# 执行恢复操作
# 列出备份包中的插件（命令入口）
list_plugins_cmd() {
    read_config
    local type="$1"
    local filename="$2"
    local list_type="${3:-all}"
    
    # 验证文件名
    if ! validate_filename "$filename"; then
        echo "错误：无效的文件名"
        exit 1
    fi
    
    # 验证类型
    case "$type" in
        light|full) ;;
        *)
            echo "错误：无效的备份类型"
            exit 1
            ;;
    esac
    
    # 创建临时目录
    local tmp_dir="/tmp/jianguoyun_list_$$"
    rm -rf "$tmp_dir"
    mkdir -p "$tmp_dir"
    chmod 700 "$tmp_dir" 2>/dev/null || true
    
    # 远程路径
    local remote_path
    if [ "$type" = "light" ]; then
        remote_path="$REMOTE_ROOT/light/$filename"
    else
        remote_path="$REMOTE_ROOT/full/$filename"
    fi
    
    # 下载备份文件
    log_info "下载备份文件: $remote_path"
    if ! webdav_download "$remote_path" "$tmp_dir/$filename"; then
        log_error "下载备份文件失败"
        rm -rf "$tmp_dir"
        exit 1
    fi
    
    # 解压前同样校验 tar 成员，避免“只列出插件”的入口被恶意备份包穿越路径。
    if ! validate_tar_safe "$tmp_dir/$filename"; then
        log_error "备份包包含非法路径，拒绝解压"
        rm -rf "$tmp_dir"
        exit 1
    fi

    # 只解压插件数据，避免“看内容”把 system_config 也解出来。备份包
    # 的根目录是 tar 直接打包的 plugin_data/system_config，不是额外子目录。
    log_info "解压备份文件（仅插件数据）"
    if ! tar -xzf "$tmp_dir/$filename" -C "$tmp_dir" plugin_data 2>/dev/null; then
        # 旧包可能用 ./plugin_data 形式；再试一次，仍失败就按无插件处理。
        if ! tar -xzf "$tmp_dir/$filename" -C "$tmp_dir" ./plugin_data 2>/dev/null; then
            log_warning "备份包中没有可读取的 plugin_data"
        fi
    fi

    # 列出插件
    list_backup_plugins "$tmp_dir" "$list_type"
    
    # 清理
    rm -rf "$tmp_dir"
    
    return 0
}

do_restore() {
    local type="$1"
    local filename="$2"
    local mode="$3"
    local custom_options="${4:-}"
    
    # 参数验证 - 防止路径遍历和注入
    case "$type" in
        light|full) ;;
        *)
            log_error "无效的备份类型: $type"
            echo "错误：无效的备份类型"
            return 1
            ;;
    esac
    
    # 验证文件名，只允许安全字符，防止路径遍历
    if ! validate_filename "$filename"; then
        log_error "文件名包含非法字符: $filename"
        echo "错误：文件名包含非法字符"
        return 1
    fi
    
    # 验证恢复模式
    case "$mode" in
        system_only|system_plugins|full_offline|plugin_config_only|reinstall_only|custom) ;;
        *)
            log_error "无效的恢复模式: $mode"
            return 1
            ;;
    esac
    
    log_info "========== 开始恢复 =========="
    log_info "备份类型: $type, 文件: $filename, 模式: $mode"
    log_audit "restore" "running" "开始恢复 $type/$filename ($mode)"
    update_status "running" "5" "准备恢复..."
    
    read_config
    local restore_failed=0
    local archive_kb=0
    local space_multiplier=2
    
    # 恢复前创建快照（无论什么模式都创建）。快照失败时不继续做破坏性恢复。
    update_status "running" "10" "创建配置快照..."
    if ! create_snapshot; then
        log_error "配置快照创建失败，终止恢复以避免无法回滚"
        update_status "failed" "100" "配置快照创建失败"
        log_audit "restore" "failed" "配置快照创建失败"
        echo "错误：配置快照创建失败，已中止恢复（没有做任何改动）"
        return 1
    fi
    
    # 下载备份文件
    local remote_path="${REMOTE_ROOT}/${type}/${filename}"
    local local_file="$LOCAL_BACKUP_DIR/restore_${filename}"
    
    update_status "running" "20" "下载备份文件..."
    
    if ! webdav_download "$remote_path" "$local_file"; then
        log_error "备份文件下载失败"
        update_status "failed" "100" "下载失败"
        log_audit "restore" "failed" "下载失败"
        echo "错误：备份文件下载失败（检查网络或云端文件是否还在）"
        return 1
    fi
    
    # 验证校验和（如果有）
    update_status "running" "30" "验证文件完整性..."
    local checksum_file="${local_file}.md5"
    local remote_checksum="${remote_path}.md5"
    if ! webdav_download "$remote_checksum" "$checksum_file" 2>/dev/null; then
        log_warning "校验和文件下载失败，将跳过完整性验证"
    fi
    
    if [ -f "$checksum_file" ] && [ -s "$checksum_file" ]; then
        local expected=$(awk '{print $1}' "$checksum_file")
        if verify_checksum "$local_file" "$expected" "md5"; then
            log_success "文件完整性校验通过"
        else
            log_error "文件完整性校验失败，文件可能已损坏"
            rm -f "$local_file" "$checksum_file"
            update_status "failed" "100" "校验失败"
            log_audit "restore" "failed" "校验和验证失败"
            echo "错误：备份文件校验和不匹配，文件可能损坏，已中止"
            return 1
        fi
    else
        log_info "无校验和文件，跳过完整性验证"
    fi
    
    # 解压前检查 tar 成员，拒绝绝对路径和 ..，避免备份包写到 RESTORE_DIR 之外
    if ! validate_tar_safe "$local_file"; then
        log_error "备份包包含非法路径，拒绝解压"
        rm -f "$local_file" "$checksum_file"
        update_status "failed" "100" "备份包路径非法"
        log_audit "restore" "failed" "备份包包含非法路径"
        echo "错误：备份包含非法路径，已拒绝解压"
        return 1
    fi

    # 解压前做磁盘空间预检。备份包是压缩的，解压后通常是 2~4 倍；
    # 空间不足时提前失败，避免解压到一半把 /tmp 撑满。
    archive_kb=$(du -sk "$local_file" 2>/dev/null | awk '{print $1}')
    case "$archive_kb" in
        ''|*[!0-9]*) archive_kb=0 ;;
    esac
    if [ "$type" = "full" ]; then
        space_multiplier=4
    fi
    if [ "$archive_kb" -le 0 ] || ! check_disk_space "$RESTORE_DIR" "$((archive_kb * space_multiplier * 1024))"; then
        log_error "恢复所需磁盘空间不足或无法估算"
        rm -f "$local_file" "$checksum_file"
        update_status "failed" "100" "磁盘空间不足"
        log_audit "restore" "failed" "恢复前磁盘空间预检失败"
        echo "错误：磁盘空间不足，已中止恢复"
        return 1
    fi

    # 解压备份包
    rm -rf "$RESTORE_DIR"
    mkdir -p "$RESTORE_DIR"
    
    update_status "running" "40" "解压备份文件..."
    log_info "解压备份文件..."
    if ! tar xzf "$local_file" -C "$RESTORE_DIR" 2>/dev/null; then
        log_error "备份文件解压失败"
        rm -rf "$RESTORE_DIR"
        rm -f "$local_file" "$checksum_file"
        update_status "failed" "100" "解压失败"
        log_audit "restore" "failed" "解压失败"
        echo "错误：备份文件解压失败"
        return 1
    fi
    
    update_status "running" "50" "执行恢复..."
    
    # 根据模式执行恢复
    case "$mode" in
        system_only)
            # 仅恢复系统配置
            restore_system_config "$RESTORE_DIR" || restore_failed=1
            ;;
        plugin_config_only)
            # 仅恢复插件配置
            update_status "running" "60" "恢复插件配置..."
            restore_plugin_config "$RESTORE_DIR" || restore_failed=1
            ;;
        reinstall_only)
            # 仅重装插件，不恢复配置
            update_status "running" "60" "重装插件..."
            reinstall_plugins_only "$RESTORE_DIR" || restore_failed=1
            ;;
        system_plugins)
            # 恢复系统+插件配置，并重装插件。系统配置失败时不再继续
            # 覆盖插件/重装，避免网络没恢复又触发更多变更（fail-fast）。
            update_status "running" "60" "恢复系统配置..."
            if ! restore_system_config "$RESTORE_DIR"; then
                restore_failed=1
            else
                update_status "running" "70" "恢复插件配置..."
                if ! restore_plugin_config "$RESTORE_DIR"; then
                    restore_failed=1
                else
                    update_status "running" "85" "重装插件..."
                    reinstall_plugins "$RESTORE_DIR" || restore_failed=1
                fi
            fi
            ;;
        full_offline)
            # 全量离线恢复，同样 fail-fast。
            update_status "running" "60" "恢复系统配置..."
            if ! restore_system_config "$RESTORE_DIR"; then
                restore_failed=1
            else
                update_status "running" "70" "恢复插件配置..."
                if ! restore_plugin_config "$RESTORE_DIR"; then
                    restore_failed=1
                else
                    update_status "running" "85" "离线安装插件..."
                    offline_install_plugins "$RESTORE_DIR" || restore_failed=1
                fi
            fi
            ;;
        custom)
            # 自定义恢复（options 已作为第4个参数传入）
            if [ -z "$custom_options" ]; then
                custom_options="system=1,config=all,appdata=all,reinstall=0"
            fi
            update_status "running" "60" "执行自定义恢复..."
            do_restore_custom "$RESTORE_DIR" "$custom_options" || restore_failed=1
            ;;
        *)
            log_error "未知的恢复模式: $mode"
            rm -rf "$RESTORE_DIR"
            rm -f "$local_file" "$checksum_file"
            update_status "failed" "100" "未知模式"
            log_audit "restore" "failed" "未知恢复模式"
            echo "错误：未知的恢复模式"
            return 1
            ;;
    esac
    
    # 清理
    rm -rf "$RESTORE_DIR"
    rm -f "$local_file" "$checksum_file"

    if [ "$restore_failed" -ne 0 ]; then
        update_status "failed" "100" "恢复未完全成功"
        log_error "恢复未完全成功，请查看日志"
        log_audit "restore" "failed" "恢复未完全成功"
        echo "恢复未完全成功，具体哪一步失败见「日志」页。"
        return 1
    fi
    
    update_status "success" "100" "恢复完成"
    log_success "========== 恢复操作完成 =========="
    log_warning "注意：配置已恢复，但部分服务可能需要重启才能生效"
    log_warning "建议重启路由器以确保所有配置完全生效"
    log_info "提示：网络、防火墙、服务类配置通常需要重启后生效"
    log_audit "restore" "success" "恢复完成"
    # 界面用 stdout 展示结果，这里补一段人类可读的汇总。
    echo "恢复完成：$type/$filename（模式：$mode）"
    echo "网络、防火墙、服务类配置需要重启路由器后才会完全生效。"
    return 0
}

# ==================== 定时任务管理 ====================

# 设置定时任务

# 验证时间格式（HH:MM）
validate_time_format() {
    local time_str="$1"
    
    # 检查是否匹配 HH:MM 格式
    if echo "$time_str" | grep -qE '^([01]?[0-9]|2[0-3]):[0-5][0-9]$'; then
        return 0
    else
        return 1
    fi
}
setup_cron() {
    read_config
    
    log_info "设置定时任务"
    
    # 读取当前 crontab，移除旧的定时任务
    local current_cron=$(crontab -l 2>/dev/null | grep -v 'jianguoyun-backup' || true)
    local new_cron="$current_cron"
    
    # 轻量备份定时任务
    if [ "$LIGHT_ENABLED" = "1" ]; then
        # 验证时间格式
        if ! validate_time_format "$LIGHT_TIME"; then
            log_warning "轻量备份时间格式错误: $LIGHT_TIME，使用默认值 03:00"
            LIGHT_TIME="03:00"
        fi
        local hour minute
        hour=$(echo "$LIGHT_TIME" | cut -d: -f1)
        minute=$(echo "$LIGHT_TIME" | cut -d: -f2)
        
        case "$LIGHT_SCHEDULE" in
            daily)
                new_cron="$new_cron
$minute $hour * * * /usr/bin/jianguoyun-backup.sh light_backup"
                log_info "轻量备份：每日 $LIGHT_TIME 执行"
                ;;
            weekly)
                new_cron="$new_cron
$minute $hour * * $LIGHT_DAY /usr/bin/jianguoyun-backup.sh light_backup"
                log_info "轻量备份：每周第 $LIGHT_DAY 天 $LIGHT_TIME 执行"
                ;;
            monthly)
                new_cron="$new_cron
$minute $hour $LIGHT_DAY_MONTH * * /usr/bin/jianguoyun-backup.sh light_backup"
                log_info "轻量备份：每月第 $LIGHT_DAY_MONTH 日 $LIGHT_TIME 执行"
                ;;
        esac
    fi
    
    # 全量备份定时任务
    if [ "$FULL_ENABLED" = "1" ]; then
        # 验证时间格式
        if ! validate_time_format "$FULL_TIME"; then
            log_warning "全量备份时间格式错误: $FULL_TIME，使用默认值 04:00"
            FULL_TIME="04:00"
        fi
        local hour minute
        hour=$(echo "$FULL_TIME" | cut -d: -f1)
        minute=$(echo "$FULL_TIME" | cut -d: -f2)
        
        case "$FULL_SCHEDULE" in
            daily)
                new_cron="$new_cron
$minute $hour * * * /usr/bin/jianguoyun-backup.sh full_backup"
                log_info "全量备份：每日 $FULL_TIME 执行"
                ;;
            weekly)
                new_cron="$new_cron
$minute $hour * * $FULL_DAY /usr/bin/jianguoyun-backup.sh full_backup"
                log_info "全量备份：每周第 $FULL_DAY 天 $FULL_TIME 执行"
                ;;
            monthly)
                new_cron="$new_cron
$minute $hour $FULL_DAY_MONTH * * /usr/bin/jianguoyun-backup.sh full_backup"
                log_info "全量备份：每月第 $FULL_DAY_MONTH 日 $FULL_TIME 执行"
                ;;
        esac
    fi
    
    # 去除空行，写回 crontab
    if echo "$new_cron" | grep -v '^$' | crontab - 2>/dev/null; then
        log_info "定时任务写入成功"
    else
        log_error "定时任务写入失败，请检查crontab权限"
        return 1
    fi

    # 重启cron服务
    # 只把结果写日志；rc.common 的启动/停止提示会打到 stdout，
    # 页面拿 stdout 当结果展示，不能让它混进去。
    /etc/init.d/cron restart >/dev/null 2>&1 || log_warning "cron服务重启失败，定时任务可能不立即生效"

    # 界面要看到“到底写进去了什么”，只写日志文件是不够的。
    local now_cron
    now_cron=$(crontab -l 2>/dev/null | grep 'jianguoyun-backup' || true)
    if [ -n "$now_cron" ]; then
        echo "当前生效的定时任务："
        printf '%s\n' "$now_cron"
    else
        echo "两个定时都没启用，已清掉 crontab 里 jianguoyun 相关条目"
    fi

    log_info "定时任务设置完成"
    return 0
}

# ==================== 配置导入导出 ====================

# 导出 JSON 前转义字符串，避免 URL/路径里出现引号或反斜杠时生成坏 JSON。
json_escape() {
    # 用 SOH 作为 awk 记录分隔符，避免默认按行读取时丢掉字符串末尾的换行。
    printf '%s\001' "$1" | awk '
        BEGIN { RS = "\001"; ORS = "" }
        {
            gsub(/\\/, "\\\\\\\\")
            gsub(/"/, "\\\"")
            gsub(/\t/, "\\t")
            gsub(/\r/, "\\r")
            gsub(/\n/, "\\n")
            print
        }'
}

# 导出配置为JSON
export_config() {
    read_config

    local e_url e_user e_pass e_root e_storage
    e_url=$(json_escape "$WEBDAV_URL")
    e_user=$(json_escape "$WEBDAV_USER")
    e_pass=$(json_escape "$WEBDAV_PASS_ENC")
    e_root=$(json_escape "$REMOTE_ROOT")
    e_storage=$(json_escape "$BACKUP_STORAGE")

    cat << EOF
{
  "webdav_url": "$e_url",
  "username": "$e_user",
  "password": "$e_pass",
  "remote_root": "$e_root",
  "max_remote_backups": "$MAX_REMOTE_BACKUPS",
  "max_local_backups": "$MAX_LOCAL_BACKUPS",
  "backup_storage": "$e_storage",
  "keep_local_backup": "$KEEP_LOCAL",
  "tls_insecure": "$TLS_INSECURE",
  "full_backup_scope": "$FULL_BACKUP_SCOPE",
  "light_backup": {
    "enabled": "$LIGHT_ENABLED",
    "schedule": "$LIGHT_SCHEDULE",
    "time": "$LIGHT_TIME",
    "day": "$LIGHT_DAY",
    "day_month": "$LIGHT_DAY_MONTH"
  },
  "full_backup": {
    "enabled": "$FULL_ENABLED",
    "schedule": "$FULL_SCHEDULE",
    "time": "$FULL_TIME",
    "day": "$FULL_DAY",
    "day_month": "$FULL_DAY_MONTH"
  },
  "export_time": "$(date '+%Y-%m-%d %H:%M:%S')"
}
EOF

    log_audit "export_config" "success" "配置已导出"
    return 0
}

# 验证导入文件的基本合法性
_validate_import_file() {
    local config_file="$1"
    
    # 文件存在性
    if [ ! -f "$config_file" ]; then
        echo "错误：配置文件不存在"
        log_error "配置导入失败：文件不存在"
        return 1
    fi
    
    # 文件名安全性
    local file_basename=$(basename "$config_file")
    if ! validate_filename "$file_basename"; then
        echo "错误：配置文件名包含非法字符"
        log_error "配置导入失败：文件名包含非法字符"
        return 1
    fi
    
    # JSON 格式：开头 {
    if ! head -1 "$config_file" | grep -q '^{'; then
        echo "错误：配置文件格式不正确（缺少开头 {）"
        log_error "配置导入失败：文件格式不是有效的JSON"
        return 1
    fi
    
    # JSON 格式：结尾 }
    if ! tail -1 "$config_file" | grep -q '}$'; then
        echo "错误：配置文件格式不正确（缺少结尾 }）"
        log_error "配置导入失败：文件格式不是有效的JSON"
        return 1
    fi
    
    # 文件大小检查（10字节 - 100KB）
    local file_size=$(wc -c < "$config_file")
    if [ "$file_size" -lt "$MIN_IMPORT_SIZE" ]; then
        echo "错误：配置文件内容过少"
        log_error "配置导入失败：文件内容过少（${file_size}字节）"
        return 1
    fi
    if [ "$file_size" -gt "$MAX_IMPORT_SIZE" ]; then
        echo "错误：配置文件过大"
        log_error "配置导入失败：文件过大（${file_size}字节）"
        return 1
    fi
    
    # 关键配置项检查
    if ! grep -q '"webdav_url"' "$config_file"; then
        echo "错误：配置文件缺少 webdav_url 配置项"
        log_error "配置导入失败：缺少 webdav_url 配置项"
        return 1
    fi
    
    return 0
}

# 验证解析后的配置值（通过全局变量传递）
_validate_import_values() {
    local has_warning=0
    
    # WebDAV地址格式
    if [ -n "$_imp_webdav_url" ]; then
        if ! echo "$_imp_webdav_url" | grep -qE '^https?://'; then
            echo "警告：WebDAV地址格式不正确，已跳过"
            log_warning "配置导入：WebDAV地址格式不正确，已跳过"
            _imp_webdav_url=""
            has_warning=1
        fi
    fi
    
    # 远程根目录：拒绝路径穿越
    if [ -n "$_imp_remote_root" ]; then
        local import_root_invalid=0
        case "$_imp_remote_root" in
            *..*) import_root_invalid=1 ;;
        esac
        if contains_glob_chars "$_imp_remote_root"; then
            import_root_invalid=1
        fi
        if [ "$import_root_invalid" -eq 1 ]; then
            echo "警告：远程目录包含非法字符，已跳过"
            log_warning "配置导入：远程目录包含非法字符，已跳过"
            _imp_remote_root=""
            has_warning=1
        fi
    fi

    # 数字范围：云端保留数量
    if [ -n "$_imp_max_remote" ]; then
        if ! echo "$_imp_max_remote" | grep -qE '^[0-9]+$' \
           || [ "$_imp_max_remote" -lt 1 ] \
           || [ "$_imp_max_remote" -gt 100 ]; then
            echo "警告：云端备份保留数量无效，已跳过"
            log_warning "配置导入：云端备份保留数量无效，已跳过"
            _imp_max_remote=""
            has_warning=1
        fi
    fi
    
    # 数字范围：本地保留数量
    if [ -n "$_imp_max_local" ]; then
        if ! echo "$_imp_max_local" | grep -qE '^[0-9]+$' \
           || [ "$_imp_max_local" -lt 1 ] \
           || [ "$_imp_max_local" -gt 100 ]; then
            echo "警告：本地备份保留数量无效，已跳过"
            log_warning "配置导入：本地备份保留数量无效，已跳过"
            _imp_max_local=""
            has_warning=1
        fi
    fi
    
    # 备份存储位置
    if [ -n "$_imp_backup_storage" ]; then
        case "$_imp_backup_storage" in
            tmp|permanent) ;;
            *)
                echo "警告：备份存储位置无效，已跳过"
                log_warning "配置导入：备份存储位置无效，已跳过"
                _imp_backup_storage=""
                has_warning=1
                ;;
        esac
    fi
    
    # 布尔开关
    if [ -n "$_imp_keep_local" ]; then
        case "$_imp_keep_local" in
            0|1) ;;
            *)
                echo "警告：keep_local_backup 无效，已跳过"
                log_warning "配置导入：keep_local_backup 无效，已跳过"
                _imp_keep_local=""
                has_warning=1
                ;;
        esac
    fi
    if [ -n "$_imp_tls_insecure" ]; then
        case "$_imp_tls_insecure" in
            0|1) ;;
            *)
                echo "警告：tls_insecure 无效，已跳过"
                log_warning "配置导入：tls_insecure 无效，已跳过"
                _imp_tls_insecure=""
                has_warning=1
                ;;
        esac
    fi
    if [ -n "$_imp_full_scope" ]; then
        if ! validate_backup_scope "$_imp_full_scope"; then
            echo "警告：full_backup_scope 无效，已跳过"
            log_warning "配置导入：full_backup_scope 无效，已跳过"
            _imp_full_scope=""
            has_warning=1
        fi
    fi

    # 时间格式验证
    if [ -n "$_imp_light_time" ]; then
        if ! validate_time_format "$_imp_light_time"; then
            echo "警告：轻量备份时间格式无效，已跳过"
            log_warning "配置导入：轻量备份时间格式无效，已跳过"
            _imp_light_time=""
            has_warning=1
        fi
    fi
    if [ -n "$_imp_full_time" ]; then
        if ! validate_time_format "$_imp_full_time"; then
            echo "警告：全量备份时间格式无效，已跳过"
            log_warning "配置导入：全量备份时间格式无效，已跳过"
            _imp_full_time=""
            has_warning=1
        fi
    fi

    # 周/月日期范围
    if [ -n "$_imp_light_day" ] && ! validate_uint_range "$_imp_light_day" 0 6; then
        echo "警告：轻量备份周几无效，已跳过"
        log_warning "配置导入：轻量备份周几无效，已跳过"
        _imp_light_day=""
        has_warning=1
    fi
    if [ -n "$_imp_full_day" ] && ! validate_uint_range "$_imp_full_day" 0 6; then
        echo "警告：全量备份周几无效，已跳过"
        log_warning "配置导入：全量备份周几无效，已跳过"
        _imp_full_day=""
        has_warning=1
    fi
    if [ -n "$_imp_light_day_month" ] && ! validate_uint_range "$_imp_light_day_month" 1 31; then
        echo "警告：轻量备份日期无效，已跳过"
        log_warning "配置导入：轻量备份日期无效，已跳过"
        _imp_light_day_month=""
        has_warning=1
    fi
    if [ -n "$_imp_full_day_month" ] && ! validate_uint_range "$_imp_full_day_month" 1 31; then
        echo "警告：全量备份日期无效，已跳过"
        log_warning "配置导入：全量备份日期无效，已跳过"
        _imp_full_day_month=""
        has_warning=1
    fi

    # 备份启用开关
    if [ -n "$_imp_light_enabled" ]; then
        case "$_imp_light_enabled" in
            0|1) ;;
            *)
                echo "警告：轻量备份启用值无效，已跳过"
                log_warning "配置导入：轻量备份启用值无效，已跳过"
                _imp_light_enabled=""
                has_warning=1
                ;;
        esac
    fi
    if [ -n "$_imp_full_enabled" ]; then
        case "$_imp_full_enabled" in
            0|1) ;;
            *)
                echo "警告：全量备份启用值无效，已跳过"
                log_warning "配置导入：全量备份启用值无效，已跳过"
                _imp_full_enabled=""
                has_warning=1
                ;;
        esac
    fi

    # 备份周期验证
    if [ -n "$_imp_light_schedule" ]; then
        case "$_imp_light_schedule" in
            daily|weekly|monthly) ;;
            *)
                echo "警告：轻量备份周期无效，已跳过"
                log_warning "配置导入：轻量备份周期无效，已跳过"
                _imp_light_schedule=""
                has_warning=1
                ;;
        esac
    fi
    if [ -n "$_imp_full_schedule" ]; then
        case "$_imp_full_schedule" in
            daily|weekly|monthly) ;;
            *)
                echo "警告：全量备份周期无效，已跳过"
                log_warning "配置导入：全量备份周期无效，已跳过"
                _imp_full_schedule=""
                has_warning=1
                ;;
        esac
    fi
    
    return $has_warning
}

# 应用验证后的配置到 UCI（通过全局变量传递）
_apply_imported_config() {
    # 凭据：密码字段是 encrypt_password 后的值，导入时原样写回，
    # 不再像旧版那样完全忽略 password。
    [ -n "$_imp_webdav_url" ] && uci set jianguoyun-backup.global.webdav_url="$_imp_webdav_url" || true
    [ -n "$_imp_username" ] && uci set jianguoyun-backup.global.username="$_imp_username" || true
    [ -n "$_imp_password" ] && uci set jianguoyun-backup.global.password="$_imp_password" || true
    [ -n "$_imp_remote_root" ] && uci set jianguoyun-backup.global.remote_root="$_imp_remote_root" || true
    [ -n "$_imp_max_remote" ] && uci set jianguoyun-backup.global.max_remote_backups="$_imp_max_remote" || true
    [ -n "$_imp_max_local" ] && uci set jianguoyun-backup.global.max_local_backups="$_imp_max_local" || true
    [ -n "$_imp_backup_storage" ] && uci set jianguoyun-backup.global.backup_storage="$_imp_backup_storage" || true
    [ -n "$_imp_keep_local" ] && uci set jianguoyun-backup.global.keep_local_backup="$_imp_keep_local" || true
    [ -n "$_imp_tls_insecure" ] && uci set jianguoyun-backup.global.tls_insecure="$_imp_tls_insecure" || true
    [ -n "$_imp_full_scope" ] && uci set jianguoyun-backup.global.full_backup_scope="$_imp_full_scope" || true

    # 轻量备份配置
    [ -n "$_imp_light_enabled" ] && uci set jianguoyun-backup.light_backup.enabled="$_imp_light_enabled" || true
    [ -n "$_imp_light_schedule" ] && uci set jianguoyun-backup.light_backup.schedule="$_imp_light_schedule" || true
    [ -n "$_imp_light_time" ] && uci set jianguoyun-backup.light_backup.time="$_imp_light_time" || true
    [ -n "$_imp_light_day" ] && uci set jianguoyun-backup.light_backup.day="$_imp_light_day" || true
    [ -n "$_imp_light_day_month" ] && uci set jianguoyun-backup.light_backup.day_month="$_imp_light_day_month" || true

    # 全量备份配置
    [ -n "$_imp_full_enabled" ] && uci set jianguoyun-backup.full_backup.enabled="$_imp_full_enabled" || true
    [ -n "$_imp_full_schedule" ] && uci set jianguoyun-backup.full_backup.schedule="$_imp_full_schedule" || true
    [ -n "$_imp_full_time" ] && uci set jianguoyun-backup.full_backup.time="$_imp_full_time" || true
    [ -n "$_imp_full_day" ] && uci set jianguoyun-backup.full_backup.day="$_imp_full_day" || true
    [ -n "$_imp_full_day_month" ] && uci set jianguoyun-backup.full_backup.day_month="$_imp_full_day_month" || true

    if ! uci commit jianguoyun-backup 2>/dev/null; then
        log_error "配置应用到 UCI 后提交失败"
        return 1
    fi
    return 0
}

# 导入配置
import_config() {
    local config_file="$1"
    
    log_info "导入配置文件: $config_file"
    
    # 步骤1：验证文件基本合法性
    _validate_import_file "$config_file" || return 1
    
    # 步骤2：备份当前配置（导入失败可恢复）
    mkdir -p /etc/jianguoyun-backup 2>/dev/null || true
    chmod 700 /etc/jianguoyun-backup 2>/dev/null || true
    local backup_file="/etc/jianguoyun-backup/config_backup_$(date +%Y%m%d_%H%M%S).tar.gz"
    if [ -f "$CONFIG_FILE" ]; then
        if tar -czf "$backup_file" -C /etc/config jianguoyun-backup 2>/dev/null; then
            chmod 600 "$backup_file" 2>/dev/null || true
            log_info "已备份当前配置到: $(basename "$backup_file")"
        else
            log_warning "配置备份失败，继续导入"
            rm -f "$backup_file"
        fi
    fi

    # 配置文件备份保留最近 5 个，避免反复导入把 /etc 塞满。
    local old_backup
    local backup_count=0
    while IFS= read -r old_backup; do
        [ -n "$old_backup" ] || continue
        backup_count=$((backup_count + 1))
        if [ "$backup_count" -gt 5 ]; then
            rm -f "$old_backup"
        fi
    done << EOF
$(find /etc/jianguoyun-backup -maxdepth 1 -type f -name 'config_backup_*.tar.gz' -print 2>/dev/null | sort -r)
EOF
    
    # 步骤3：解析 JSON 配置
    # 优先用 jsonfilter（OpenWrt 自带，能正确处理转义引号/反斜杠）；
    # 没有 jsonfilter 时回退到旧的 grep/sed 解析。
    if command -v jsonfilter >/dev/null 2>&1; then
        _imp_webdav_url=$(jsonfilter -i "$config_file" -e '@.webdav_url' 2>/dev/null || true)
        _imp_username=$(jsonfilter -i "$config_file" -e '@.username' 2>/dev/null || true)
        _imp_password=$(jsonfilter -i "$config_file" -e '@.password' 2>/dev/null || true)
        _imp_remote_root=$(jsonfilter -i "$config_file" -e '@.remote_root' 2>/dev/null || true)
        _imp_max_remote=$(jsonfilter -i "$config_file" -e '@.max_remote_backups' 2>/dev/null || true)
        _imp_max_local=$(jsonfilter -i "$config_file" -e '@.max_local_backups' 2>/dev/null || true)
        _imp_backup_storage=$(jsonfilter -i "$config_file" -e '@.backup_storage' 2>/dev/null || true)
        _imp_keep_local=$(jsonfilter -i "$config_file" -e '@.keep_local_backup' 2>/dev/null || true)
        _imp_tls_insecure=$(jsonfilter -i "$config_file" -e '@.tls_insecure' 2>/dev/null || true)
        _imp_full_scope=$(jsonfilter -i "$config_file" -e '@.full_backup_scope' 2>/dev/null || true)

        _imp_light_enabled=$(jsonfilter -i "$config_file" -e '@.light_backup.enabled' 2>/dev/null || true)
        _imp_light_schedule=$(jsonfilter -i "$config_file" -e '@.light_backup.schedule' 2>/dev/null || true)
        _imp_light_time=$(jsonfilter -i "$config_file" -e '@.light_backup.time' 2>/dev/null || true)
        _imp_light_day=$(jsonfilter -i "$config_file" -e '@.light_backup.day' 2>/dev/null || true)
        _imp_light_day_month=$(jsonfilter -i "$config_file" -e '@.light_backup.day_month' 2>/dev/null || true)

        _imp_full_enabled=$(jsonfilter -i "$config_file" -e '@.full_backup.enabled' 2>/dev/null || true)
        _imp_full_schedule=$(jsonfilter -i "$config_file" -e '@.full_backup.schedule' 2>/dev/null || true)
        _imp_full_time=$(jsonfilter -i "$config_file" -e '@.full_backup.time' 2>/dev/null || true)
        _imp_full_day=$(jsonfilter -i "$config_file" -e '@.full_backup.day' 2>/dev/null || true)
        _imp_full_day_month=$(jsonfilter -i "$config_file" -e '@.full_backup.day_month' 2>/dev/null || true)
    else
        # 没有 jsonfilter 时，旧的 grep/sed 解析只对 export_config 生成的多行
        # JSON 可靠；单行 JSON 会被贪婪匹配取错值，宁可明确拒绝也不静默导入错误配置。
        if [ "$(wc -l < "$config_file" 2>/dev/null || echo 0)" -le 1 ]; then
            echo "错误：系统缺少 jsonfilter，无法安全解析单行 JSON；请使用本插件导出的多行配置"
            log_error "缺少 jsonfilter，拒绝解析单行 JSON 配置"
            return 1
        fi

        # 基础配置
        _imp_webdav_url=$(grep '"webdav_url"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_username=$(grep '"username"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_password=$(grep '"password"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_remote_root=$(grep '"remote_root"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_max_remote=$(grep '"max_remote_backups"' "$config_file" | sed 's/.*: *"?\([0-9]*\)"?.*/\1/') || true
        _imp_max_local=$(grep '"max_local_backups"' "$config_file" | sed 's/.*: *"?\([0-9]*\)"?.*/\1/') || true
        _imp_backup_storage=$(grep '"backup_storage"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_keep_local=$(grep '"keep_local_backup"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_tls_insecure=$(grep '"tls_insecure"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true
        _imp_full_scope=$(grep '"full_backup_scope"' "$config_file" | sed 's/.*: *"\([^"]*\)".*/\1/') || true

        # 提取嵌套对象内容
        local light_section
        local full_section
        light_section=$(sed -n '/"light_backup": {/,/},/p' "$config_file" | sed '1d;$d')
        full_section=$(sed -n '/"full_backup": {/,/},/p' "$config_file" | sed '1d;$d')
        [ -z "$light_section" ] && light_section=$(grep -A20 '"light_backup"' "$config_file") || true
        [ -z "$full_section" ] && full_section=$(grep -A20 '"full_backup"' "$config_file") || true

        _imp_light_enabled=$(echo "$light_section" | grep '"enabled"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_light_schedule=$(echo "$light_section" | grep '"schedule"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_light_time=$(echo "$light_section" | grep '"time"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_light_day=$(echo "$light_section" | grep '"day"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_light_day_month=$(echo "$light_section" | grep '"day_month"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)

        _imp_full_enabled=$(echo "$full_section" | grep '"enabled"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_full_schedule=$(echo "$full_section" | grep '"schedule"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_full_time=$(echo "$full_section" | grep '"time"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_full_day=$(echo "$full_section" | grep '"day"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
        _imp_full_day_month=$(echo "$full_section" | grep '"day_month"' | sed 's/.*: *"\([^"]*\)".*/\1/' || true)
    fi
    
    # 步骤4：验证配置值
    _validate_import_values || true  # 有警告不中断
    
    # 步骤5：应用配置
    if ! _apply_imported_config; then
        echo "错误：配置写入失败"
        log_audit "import_config" "failed" "配置写入 UCI 失败"
        return 1
    fi

    # 步骤6：重新设置定时任务；crontab 写失败时不能假装导入成功。
    if ! setup_cron; then
        echo "错误：配置已写入，但定时任务设置失败"
        log_audit "import_config" "failed" "配置已导入但定时任务设置失败"
        return 1
    fi

    # 清理全局变量
    unset _imp_webdav_url _imp_username _imp_password _imp_remote_root _imp_max_remote _imp_max_local
    unset _imp_backup_storage _imp_keep_local _imp_tls_insecure _imp_full_scope
    unset _imp_light_enabled _imp_light_schedule _imp_light_time _imp_light_day _imp_light_day_month
    unset _imp_full_enabled _imp_full_schedule _imp_full_time _imp_full_day _imp_full_day_month

    echo "配置导入成功"
    log_audit "import_config" "success" "配置已导入"
    return 0
}
# ==================== 日志管理 ====================

# 清空日志
clear_log() {
    # 日志目录可能被手动删过；直接 ``> 文件`` 在目录不存在时会失败，
    # set -e 下还会让“清空”这个只读操作变成整个脚本报错退出。
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    if ! : > "$LOG_FILE" 2>/dev/null; then
        echo "错误：无法写入日志文件 $LOG_FILE"
        return 1
    fi
    echo "日志已清空"
    log_audit "clear_log" "success" "日志已清空"
    return 0
}

# 查看日志
show_log() {
    if [ -f "$LOG_FILE" ]; then
        # 日志上限 1MB，整份塞给 ubus/浏览器既慢又可能被截断；
        # 界面只看最近的，完整内容留在设备上。
        local total
        total=$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)
        case "$total" in ''|*[!0-9]*) total=0 ;; esac
        if [ "$total" -gt 200 ]; then
            echo "（只显示最近 200 行，共 $total 行；完整日志：$LOG_FILE）"
            tail -n 200 "$LOG_FILE"
        else
            cat "$LOG_FILE"
        fi
    else
        echo "暂无日志记录"
    fi
}

# 查看审计日志
show_audit_log() {
    if [ -f "$AUDIT_LOG" ]; then
        local total
        total=$(wc -l < "$AUDIT_LOG" 2>/dev/null || echo 0)
        case "$total" in ''|*[!0-9]*) total=0 ;; esac
        if [ "$total" -gt 100 ]; then
            echo "（只显示最近 100 条，共 $total 条）"
            tail -n 100 "$AUDIT_LOG"
        else
            cat "$AUDIT_LOG"
        fi
    else
        echo "暂无审计记录"
    fi
}

# 查看状态
show_status() {
    if [ -f "$STATUS_FILE" ]; then
        cat "$STATUS_FILE"
    else
        echo "status=idle"
        echo "progress=0"
        echo "message=空闲"
        echo "timestamp=$(date '+%Y-%m-%d %H:%M:%S')"
    fi
}

# ==================== 主程序 ====================

# 确保日志目录存在
mkdir -p "$(dirname "$LOG_FILE")"
# LOCAL_BACKUP_DIR 将在 read_config 后由 prepare_temp_dir 创建
mkdir -p "$(dirname "$STATUS_FILE")"

case "${1:-}" in
    test)
        test_connection
        ;;
    light_backup)
        acquire_lock || exit 1
        do_light_backup
        ;;
    full_backup)
        acquire_lock || exit 1
        do_full_backup
        ;;
    list)
        list_remote_backups
        ;;
    download)
        if [ $# -lt 3 ]; then
            echo "用法: $0 download <light|full> <filename>"
            exit 1
        fi
        download_backup "$2" "$3"
        ;;
    list_plugins)
        if [ $# -lt 3 ]; then
            echo "用法: $0 list_plugins <type> <filename> [list_type]"
            exit 1
        fi
        list_plugins_cmd "$2" "$3" "${4:-all}"
        ;;
    restore)
        if [ $# -lt 4 ]; then
            echo "用法: $0 restore <light|full> <filename> <mode> [options]"
            exit 1
        fi
        acquire_lock || exit 1
        do_restore "$2" "$3" "$4" "${5:-}"
        ;;
    setup_cron)
        setup_cron
        ;;
    log)
        show_log
        ;;
    clear_log)
        clear_log
        ;;
    audit_log)
        show_audit_log
        ;;
    status)
        show_status
        ;;
    export_config)
        export_config
        ;;
    import_config)
        if [ $# -lt 2 ]; then
            echo "用法: $0 import_config <config_file>"
            exit 1
        fi
        import_config "$2"
        ;;
    *)
        echo "用法: $0 {test|light_backup|full_backup|list|download|restore|setup_cron|log|clear_log|audit_log|status|export_config|import_config}"
        echo ""
        echo "命令说明:"
        echo "  test              - 测试WebDAV连接"
        echo "  light_backup      - 执行轻量备份"
        echo "  full_backup       - 执行全量备份"
        echo "  list              - 列出云端备份文件"
        echo "  download          - 下载备份文件 (type filename)"
        echo "  list_plugins      - 列出备份包中的插件 (type filename [list_type])"
        echo "  restore           - 恢复备份 (type filename mode [options])"
        echo "                     mode: system_only | system_plugins | full_offline"
        echo "  setup_cron        - 设置定时任务"
        echo "  log               - 查看运行日志"
        echo "  clear_log         - 清空日志"
        echo "  audit_log         - 查看审计日志"
        echo "  status            - 查看当前状态"
        echo "  export_config     - 导出配置为JSON"
        echo "  import_config     - 导入配置 (config_file)"
        exit 1
        ;;
esac

exit $?
