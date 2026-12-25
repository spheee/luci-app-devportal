# luci-app-devportal — OpenWrt / iStoreOS package Makefile
#
# Self-contained package: it does NOT include luci.mk and needs no compilation.
# Drop this directory into an OpenWrt package tree or feed (see docs/BUILD.md).
#
# scripts/build-ipk.sh reads PKG_NAME / PKG_VERSION / PKG_RELEASE /
# PKG_MAINTAINER / DEPENDS, the description, conffiles, postinst and prerm
# blocks below so a local .ipk can be built without the SDK.  Keep the formats
# below parseable if you edit this file.

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-devportal
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_MAINTAINER:=spheee

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-devportal
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=LuCI app for exposing LAN devices through 10.10.10.x aliases
  DEPENDS:=+luci-base +luci-compat +luci-lib-jsonc +luci-lua-runtime +nftables-json +ip-full +kmod-nft-nat
  PKGARCH:=all
endef

define Package/luci-app-devportal/description
  LuCI page "Services -> LAN Device Exposure" for iStoreOS/OpenWrt.  Binds
  selected 192.168.1.x LAN devices to 10.10.10.128-251 aliases using an
  isolated nftables table (inet devportal), /32 addresses and return SNAT.
  Pure Lua, shell, JavaScript and CSS; no binary build is required.
endef

define Package/luci-app-devportal/conffiles
/etc/config/devportal
endef

# Nothing to download or compile: everything lives in ./root.
define Build/Prepare
endef

define Build/Configure
endef

define Build/Compile
endef

# Install the whole root/ tree.  New files added under root/ are picked up
# automatically; only their permissions need to match the rules below.
#   etc/config/*            -> INSTALL_CONF (0600)
#   etc/init.d/*, *.sh,
#   or any executable file -> INSTALL_BIN  (0755)
#   everything else         -> INSTALL_DATA (0644)
define Package/luci-app-devportal/install
	$(INSTALL_DIR) $(1)
	cd ./root || { echo "luci-app-devportal: missing ./root directory" >&2; exit 1; }; \
	find . -type f ! -name '.DS_Store' ! -name '._*' ! -name '.gitkeep' ! -name '*~' | LC_ALL=C sort | while IFS= read -r rel; do \
		rel="$${rel#./}"; \
		dst="$(1)/$$rel"; \
		$(INSTALL_DIR) "$${dst%/*}" || exit 1; \
		case "$$rel" in \
			etc/config/*) $(INSTALL_CONF) "$$rel" "$$dst" || exit 1 ;; \
			etc/init.d/*|*.sh) $(INSTALL_BIN) "$$rel" "$$dst" || exit 1 ;; \
			*) if [ -x "$$rel" ]; then $(INSTALL_BIN) "$$rel" "$$dst" || exit 1; else $(INSTALL_DATA) "$$rel" "$$dst" || exit 1; fi ;; \
		esac; \
	done
endef

# OpenWrt 24.10 stores this block as /usr/lib/opkg/info/<pkg>.postinst-pkg and
# sources it from its generated postinst, inside default_postinst().
# default_postinst then enables (fresh install) and starts every init script
# shipped by the package.  Do NOT call default_postinst from this body: it
# would source postinst-pkg again and recurse.  Calling `enable` and clearing
# the LuCI caches here keeps the package self-sufficient and makes the
# intent explicit; the generated wrapper still handles start/disable.
define Package/luci-app-devportal/postinst
#!/bin/sh
# Custom post-install body (sourced by OpenWrt's generated postinst).
if [ -n "$${IPKG_INSTROOT}" ]; then
	mkdir -p "$${IPKG_INSTROOT}/etc/devportal"
	chmod 0700 "$${IPKG_INSTROOT}/etc/devportal"
	exit 0
fi

# Runtime state directory; state.json itself is created by the backend (0600).
mkdir -p /etc/devportal
chmod 0700 /etc/devportal

if [ -x /etc/init.d/devportal ]; then
	/etc/init.d/devportal enable
fi

# Refresh LuCI's menu/module caches so the new page shows up without a reboot.
rm -f /tmp/luci-indexcache* 2>/dev/null
rm -rf /tmp/luci-modulecache 2>/dev/null
killall -HUP rpcd 2>/dev/null || true
exit 0
endef

# OpenWrt 24.10 stores this block as <pkg>.prerm-pkg and sources it from its
# generated prerm, inside default_prerm(), which also disables/stops init
# scripts.  Do NOT call default_prerm from this body (recursion).
define Package/luci-app-devportal/prerm
#!/bin/sh
# Custom pre-remove body: stop and detach the service before files go away.
if [ -n "$${IPKG_INSTROOT}" ]; then
	exit 0
fi

if [ -x /etc/init.d/devportal ]; then
	/etc/init.d/devportal stop 2>/dev/null || true
	/etc/init.d/devportal disable 2>/dev/null || true
fi
exit 0
endef

$(eval $(call BuildPackage,luci-app-devportal))
