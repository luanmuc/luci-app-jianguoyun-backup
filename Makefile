#
# Copyright (C) 2024-2026 luanmuc
#
# This is free software, licensed under the GNU General Public License v3.
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=Jianguoyun (Nutstore) WebDAV Backup
LUCI_MAINTAINER:=luanmuc <luanmuc@users.noreply.github.com>
LUCI_URL:=https://github.com/luanmuc/luci-app-jianguoyun-backup
LUCI_DESCRIPTION:=Back up system config and installed plugins to Jianguoyun \
	WebDAV, with light / full backup, scheduled runs and one-click restore.
LUCI_DEPENDS:=+luci-base +curl
LUCI_PKGARCH:=all
LUCI_LICENSE:=GPL-3.0

PKG_NAME:=luci-app-jianguoyun-backup
PKG_VERSION:=2.1.0
PKG_RELEASE:=5
PKG_LICENSE:=GPL-3.0

include $(TOPDIR)/feeds/luci/luci.mk

# conffiles / postinst / prerm 放在 include 之后，这样 luci.mk 里那句
# "ifndef Package/.../postinst" 才会跳过它自己的默认实现。
#
# 末尾那次 BuildPackage 是必须的：构建系统扫包时只认这一次显式调用，
# 少了它 make 会报 "No rule to make target package/luci-app-jianguoyun-backup/compile"。

define Package/luci-app-jianguoyun-backup/conffiles
/etc/config/jianguoyun-backup
endef

define Package/luci-app-jianguoyun-backup/postinst
#!/bin/sh
if [ -z "$${IPKG_INSTROOT}" ]; then
	chmod 600 /etc/config/jianguoyun-backup 2>/dev/null || true
	chmod 700 /etc/jianguoyun-backup /etc/jianguoyun-backup/local /etc/jianguoyun-backup/snapshots 2>/dev/null || true
	if [ -x /etc/init.d/jianguoyun-backup ]; then
		/etc/init.d/jianguoyun-backup enable
		/etc/init.d/jianguoyun-backup start
	fi
	rm -f /tmp/luci-indexcache*
	rm -rf /tmp/luci-modulecache
	/etc/init.d/rpcd reload 2>/dev/null
fi
exit 0
endef

define Package/luci-app-jianguoyun-backup/prerm
#!/bin/sh
if [ -z "$${IPKG_INSTROOT}" ]; then
	if [ -x /etc/init.d/jianguoyun-backup ]; then
		/etc/init.d/jianguoyun-backup stop
		/etc/init.d/jianguoyun-backup disable
	fi
	crontab -l 2>/dev/null | grep -v "jianguoyun-backup" | crontab - 2>/dev/null || true
	rm -rf /var/run/jianguoyun-backup.lock 2>/dev/null || true
	rm -f /var/run/jianguoyun-backup.status 2>/dev/null || true
fi
exit 0
endef

$(eval $(call BuildPackage,luci-app-jianguoyun-backup))
