include $(TOPDIR)/rules.mk

PKG_NAME:=fanpwm
PKG_VERSION:=1.0.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/fanpwm
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Temperature driven soft-PWM fan controller (ZyXEL NBG7815)
  DEPENDS:=@TARGET_qualcommax_ipq807x
endef

define Package/fanpwm/description
 Software PWM fan controller using the gpio-export "fan" line.
 Duty cycle follows the hottest thermal zone; leaves the fan at 100%
 on exit as a fail-safe.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Compile
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -o $(PKG_BUILD_DIR)/fanpwm $(PKG_BUILD_DIR)/fanpwm.c
endef

define Package/fanpwm/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/fanpwm $(1)/usr/sbin/fanpwm
endef

$(eval $(call BuildPackage,fanpwm))
