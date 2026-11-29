#
# Copyright (C) 2024-2026 luanmuc
#
# This is free software, licensed under the GNU General Public License v3.
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=Jianguoyun (Nutstore) WebDAV Backup
LUCI_DESCRIPTION:=Back up system config and installed plugins to Jianguoyun \
	WebDAV, with light / full backup, scheduled runs and one-click restore.
LUCI_DEPENDS:=+luci-base +curl
LUCI_PKGARCH:=all
LUCI_LICENSE:=GPL-3.0

PKG_NAME:=luci-app-jianguoyun-backup
PKG_VERSION:=2.0.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0

include $(TOPDIR)/feeds/luci/luci.mk

# luci.mk 会把 htdocs/ root/ po/ 自动装到对应位置，
# 只剩 postinst / prerm 需要单独声明。

define Package/luci-app-jianguoyun-backup/conffiles
/etc/config/jianguoyun-backup
endef

define Package/luci-app-jianguoyun-backup/postinst
#!/bin/sh
if [ -z "$${IPKG_INSTROOT}" ]; then
	chmod 600 /etc/config/jianguoyun-backup 2>/dev/null || true
	if [ -x /etc/init.d/jianguoyun-backup ]; then
		/etc/init.d/jianguoyun-backup enable
		/etc/init.d/jianguoyun-backup start
	fi
	rm -f /tmp/luci-indexcache
	rm -rf /tmp/luci-modulecache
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
