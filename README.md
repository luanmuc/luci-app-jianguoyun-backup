# luci-app-jianguoyun-backup

把 OpenWrt 的系统配置和已安装插件备份到坚果云 WebDAV，需要时一键恢复。

## 功能

- **两种备份**
  - 轻量：`/etc` 下的配置（`/etc/config`、`crontab` 等），几十 KB。备份和恢复都默认
    排除 `/etc/passwd`、`/etc/shadow`、`/etc/group`、`/etc/dropbear`、`/etc/ssh`
  - 全量：轻量内容 + 插件安装包。默认只打包非核心插件，恢复时不需要联网
- **定时**
  - 每天 / 每周 / 每月，时间可设；写入 crontab 由 `setup_cron` 完成
- **恢复**
  - 只恢复系统配置
  - 配置 + 插件（联网按包名重装）
  - 完整离线恢复（用备份里的安装包）
  - 恢复前自动快照到 `/etc/jianguoyun-backup/snapshots`（快照同样排除登录文件和当前 WebDAV 凭据）
  - 默认不恢复 `/etc/passwd`、`/etc/shadow`、`/etc/group`、`/etc/dropbear`、
    `/etc/ssh` 和当前 `jianguoyun-backup` 配置，避免跨设备恢复后锁死登录或覆盖 WebDAV 凭据
  - 备份时排除 `/etc` 下的符号链接（如 `/etc/resolv.conf`、`/etc/mtab`），
    旧备份里的这些运行时链接在恢复时也会跳过
  - 插件配置只备份/恢复非核心 UCI 配置；`plugin_config_only` 不会覆盖
    网络、防火墙、DHCP、无线、登录等核心配置
- **日志**
  - 运行日志（过程）与审计日志（每次操作一行结论）
- **插件更新**
  - 清单优先走 gh-proxy / ghproxy 的 raw 反代（无 CDN 长缓存），再退 gcore / fastly / cdn 三个 jsDelivr 域名，最后直连 raw，
    下载后强制 sha256 校验再安装，只换插件文件，WebDAV 帐号和备份计划都不动
  - 想换源可以设 `UPDATE_BASE` 指向自己的反代

## 目录结构

```
luci-app-jianguoyun-backup/
├── Makefile                      # luci.mk 构建
├── htdocs/luci-static/resources/
│   ├── jianguoyun/kit.js         # 界面组件（卡片/徽章/按钮/进度条）
│   └── view/jianguoyun-backup/
│       ├── settings.js           # 连接、保留策略、定时
│       ├── status.js             # 状态 + 手动备份
│       ├── restore.js            # 云端文件列表 + 恢复
│       ├── log.js                # 运行日志 / 审计日志
│       └── update.js             # 在线更新
├── root/
│   ├── usr/bin/jianguoyun-backup.sh   # 后端，命令行可直接用
│   ├── usr/share/luci/menu.d/
│   ├── usr/share/rpcd/acl.d/
│   ├── etc/config/jianguoyun-backup
│   ├── etc/init.d/jianguoyun-backup
│   └── etc/uci-defaults/99-jianguoyun-backup
```

## 命令行

后端所有能力都在 `/usr/bin/jianguoyun-backup.sh`，界面只是包装：

```
jianguoyun-backup.sh test             # 测试 WebDAV 连接
jianguoyun-backup.sh light_backup     # 轻量备份
jianguoyun-backup.sh full_backup      # 全量备份
jianguoyun-backup.sh list             # 列出云端备份
jianguoyun-backup.sh restore <light|full> <文件> <system_only|system_plugins|full_offline>
jianguoyun-backup.sh list_plugins <light|full> <文件>
jianguoyun-backup.sh setup_cron       # 按 UCI 配置写入 crontab
jianguoyun-backup.sh status           # 当前状态
jianguoyun-backup.sh log | audit_log | clear_log
jianguoyun-backup.sh export_config | import_config <文件>
```

## 依赖

`luci-base`、`curl`。只用 busybox 自带的 tar / uci / md5sum / base64，不需要额外工具。

## 说明

- 密码在 `/etc/config/jianguoyun-backup` 里以 `{v2}` 前缀的字符位移 + base64 形式存放。
  **这是混淆不是加密**，目的是让配置文件里不是明文；拿到 root 权限的人一样能还原。
- 轻量备份默认不保留本地副本，只上传云端；需要本地留一份可在设置页打开。
  本地副本位置可选 `/tmp/jianguoyun-backup/local`（默认，重启丢失）或
  `/etc/jianguoyun-backup/local`（永久，重启保留）。
- TLS 证书校验默认开启。只有固件 CA 证书不全、连接报证书错误时，才在设置页
  打开“跳过 TLS 证书校验”（对应 `tls_insecure=1`）。
- 全量备份范围默认 `plugins`（只打包非核心包）；选择 `all` 会把 base-files、
  busybox、内核模块等系统包也打包，体积可能几百 MB。
- 离线安装使用 `apk add --allow-untrusted --force-overwrite` / `opkg install`，
  只应对自己生成的备份使用；不要恢复来源不明的备份包。
- `list_plugins`（界面“看内容”）只解压备份包里的 `plugin_data`，不会把系统配置
  包展开到临时目录。
- “检查更新”区分“已是最新”“本地版本更新”“无法比较”三种状态，后两种不会
  自动降级安装。
- `dist/` 是在线更新源，只能放真实构建产物；CI 不再自动 commit/push `main`，
  发版前需在本地或 CI 手动确认后更新。
