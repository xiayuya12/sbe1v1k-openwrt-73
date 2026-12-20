# SBE1V1K 7.3.9 source-level runtime review (static only)

No hardware claim is made here. This is a source/artifact review.

## Reset -> MDIO -> PHY -> PPE dependency

- Upstream SBE DTS puts `qca8075_reset_hog` under `&tlmm` (GPIO60,
  output-high). Its own comment states that if the reset is not honored,
  PHY18/19 are seen as missing and PPE port3 fails `-ENODEV`, wedging the
  entire Ethernet driver.
- 7.3.9 `drivers/gpio/gpiolib.c`: GPIO hogging in `gpiochip_hog_lines()` runs inside
  `gpiochip_add_data_with_key()` and requests hog pins before registering
  the chip. There is no independent `CONFIG_GPIO_HOG` symbol in 7.3.9.
  Thus the hog takes effect when pinctrl-msm registers its GPIO chip.
- `mdio@90000` has `pinctrl-0`/clock/driver dependencies; the PHY devices
  are children of this MDIO bus. `qcom_ppe` is a separate platform driver
  (`CONFIG_QCOM_PPE=m`) and selects `PCS_QCOM_IPQ9574` (`=m`). It probes
  clocks/resets/icc via devm APIs. An unresolved provider gives
  `-EPROBE_DEFER`, not a hard failure.
- The race/suspicion window is therefore not "missing driver" but whether
  pinctrl-msm + GPIO60 hog complete before MDIO/PPE probe, and whether
  nsscc/reset/icc/pinctrl/pcs providers resolve without a dependency loop.
  Static build success cannot establish runtime probe order.

## Relevant kernel config from diag artifact

`PINCTRL_MSM=y`, `PINCTRL_IPQ9574=y`, `QCA808X_PHY=y`, `QCA807X_PHY=y`,
`PHYLIB=y`, `PHYLINK=y`, `PCS_QCOM_IPQ9574=m`, `QCOM_PPE=m`,
`REALTEK_PHY=m`, `PWM_IPQ=y`, `SENSORS_PWM_FAN=m`, `LEDS_PWM=m`,
`LEDS_TRIGGER_TIMER=y`, `LEDS_TRIGGER_HEARTBEAT=y`, `DEBUG_FS=y`.
The diag kernel `.config` SHA256 is identical to A probe-min
(`41381c24f3fedd4d66176c0be82b1e80950c4b90db4d4ec6c7b264f51e98be0a`);
the diagnostic variant adds no kernel config changes.

## Third-party DTS read-only diff summary

Our build repo contains no third-party DTS. Public SBE1V1K DTS candidates
were fetched without merging:

- `coolsnowwolf/lede` master: only difference vs upstream is an extra
  `mp5496_l5` 1.8V always-on regulator on the PMIC; no GPIO60,
  reserved-memory, MDIO or PCS node differences.
- `fwerkor/CapOS` master: no GPIO60/reserved-memory/MDIO/PCS changes;
  differs in LED/fan/pwm representation (GPIO LEDs, removed fan tach,
  PWM pins only GPIO53) and adds the same `mp5496_l5` regulator.
- `lyq1996/rtl9617c-openwrt` master: byte-identical to fetched upstream.

None provides an alternate GPIO60/MDIO/PCS topology for 7.3.9. Do not
overlay any third-party DTS blindly.

## Preinit chain in actual B rootfs

`/lib/preinit/82_config_generate` exists and calls `board_detect` then
`config_generate`; `/etc/board.json` -> `/tmp/sysinfo/board.json`;
`/bin/board_detect` reads `/sys/firmware/devicetree/base/compatible` via
`board_name` and `/etc/board.d/*`; `/etc/board.d/02_network` maps
`askey,sbe1v1k` to `lan1 lan2 lan3` + `wan`; `/bin/config_generate` writes
`br-$1`, static `192.168.1.1/24`. Embedded DTB root compatible is
`askey,sbe1v1k\0qcom,ipq9574`, so the board branch matches. Static chain is
complete; if it never runs, suspect preinit/rootfs mount/userspace crash,
not filename/path mismatch.

## Diag hook offline review

`S00sbe-diag` only reads sysfs/proc and writes LED brightness plus logs;
it does not configure network, load modules, change firewall or write
persistent storage. It waits for the PWM LED device and retries if it is
not loaded yet. The earlier version cached a pattern before the LED
existed; fixed so it retries. Pattern meanings: 1/2/3/4 short flashes for
no-lan1 / no-br-lan / empty-br-lan / no-192.168.1.1, solid for LAN ready;
no known pattern means hook did not run.
