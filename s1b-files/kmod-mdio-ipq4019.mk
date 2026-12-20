# SBE1V1K S1b: package the MDIO driver as a separately autoloaded kmod.
# Installed only for VARIANT=s1b-mdio-kmod.
define KernelPackage/mdio-ipq4019
  SUBMENU:=$(NETWORK_DEVICES_MENU)
  TITLE:=Qualcomm IPQ4019 MDIO interface support (SBE1V1K S1b)
  DEPENDS:=@TARGET_qualcommbe
  KCONFIG:=CONFIG_MDIO_IPQ4019
  FILES:=$(LINUX_DIR)/drivers/net/mdio/mdio-ipq4019.ko
  AUTOLOAD:=$(call AutoLoad,15,mdio-ipq4019)
endef

define KernelPackage/mdio-ipq4019/description
  Qualcomm IPQ4019 MDIO interface driver, packaged for the SBE1V1K
  single-variable probe-order experiment.
endef

$(eval $(call KernelPackage,mdio-ipq4019))
