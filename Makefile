#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

NAME:=parentcontrol
PKG_NAME:=luci-app-$(NAME)
PKG_VERSION:=1.8.22
PKG_RELEASE:=20261229
PKG_LICENSE:=Apache-2.0

LUCI_TITLE:=LuCI support for Parent Control
LUCI_DEPENDS:=+iptables-mod-filter +kmod-ipt-filter
LUCI_PKGARCH:=all

# 打包范围：luci.mk 会把 ./root/* 整体安装到包根（递归），含 init.d/parentcontrol 与 accounting.sh。

define Package/$(PKG_NAME)/conffiles
/etc/config/parentcontrol
endef
include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature


