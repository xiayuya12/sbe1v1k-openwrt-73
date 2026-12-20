# S1b `CONFIG_MDIO_IPQ4019=m` + autoload kmod static result

Commit: `8570a57c6740f852b4b940d24a7b6a4d4b397ef3`
Run: 50612728633 (build job success; compare-ab skipped)

Artifacts:

- images: `sbe1v1k-s1b-mdio-kmod-probe-7.3.9-images` id 17361975757
- validation: `sbe1v1k-s1b-mdio-kmod-validation` id 17360739739

Result: WARN (0 FAIL, 105 PASS, 1 WARN, 14 INFO). The only WARN is the
pre-existing seven-class dtc warning set; no new warning class.

## Config drift

Compared with the checked-in 4ea6c15 diag kernel .config:

```text
CONFIG_MDIO_IPQ4019: diag=y -> s1=m
```

It is the only symbol value change. No DTS, GPIO60 reset polarity/timing or
preinit change was made. The only packaging addition is:

- `s1b-files/kmod-mdio-ipq4019.mk` installed in the build tree only for
  `variant=s1b-mdio-kmod`;
- `KernelPackage/mdio-ipq4019` => package `kmod-mdio-ipq4019`,
  `FILES=$(LINUX_DIR)/drivers/net/mdio/mdio-ipq4019.ko`,
  `AUTOLOAD=$(call AutoLoad,15,mdio-ipq4019)`;
- `CONFIG_PACKAGE_kmod-mdio-ipq4019=y` selected only for S1b.

## Actual static assertions passed

- Built module exists in kernel build:
  `drivers/net/mdio/mdio-ipq4019.ko`.
- Installed module exists in staged rootfs:
  `lib/modules/7.3.9/mdio-ipq4019.ko`.
- Owner is `kmod-mdio-ipq4019`; manifest contains `kmod-mdio-ipq4019 7.3.9-r1`.
- Module `.modinfo` `depends=` is empty: no external kmod dependency.
- Autoload file is `etc/modules.d/15-mdio-ipq4019` and contains `mdio-ipq4019`.
- modules.d lexical order: `15-libphy`, **`15-mdio-ipq4019`**, `15-phylink`,
  `18-phy-realtek`, ..., alphabetic `pcs-qcom-ipq9574` and `qcom-ppe`.
  Therefore MDIO registration is queued before both PPE and PCS AutoProbe
  entries.
- pinctrl-msm/ipq9574 and GPIO hog remain built-in; the module loads after
  built-in pinctrl initialization.
- Required runtime packages/rootfs files and preinit config-generation chain
  still pass. LED-stage diagnostic hook remains executable.

This is a static validation result only. No hardware boot or runtime network
test was performed, and the user's current recovery firmware was not touched.
