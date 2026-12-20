# SBE1V1K Linux 7.3.9 — ARP isolation A/B matrix

Baseline: `03ad22fb552dfb3f121a04c51ae64f9c91847fcd` (last known green package build).

## Static facts from the OpenWrt tree

- `target/linux/qualcommbe/dts/ipq9570-sbe1v1k.dts` is the **SBE1V1K** board DTS.
  It already describes the production Ethernet topology:
  - `port@5`, label `lan1`: USXGMII, QCA8081 PHY `qca8081_28`, PCS `pcs1_ch0` (2.5G)
  - `port@3`, label `lan2`: QSGMII, QCA8075 PHY `qca8075_18`, PCS `pcs0_ch2` (1G)
  - `port@4`, label `lan3`: QSGMII, QCA8075 PHY `qca8075_19`, PCS `pcs0_ch3` (1G)
  - `port@6`, label `wan`: USXGMII, RTL8261BE PHY `rtl8261be_0`, PCS `pcs2_ch0`
  - `&mdio` has PHY package@16 (PHY 18/19), QCA8081@28 (reset GPIO52),
    RTL8261BE (reset GPIO41), and the GPIO60 QCA8075 reset hog.
  - It also has PWM fan (PWM3, tach GPIO40, thermal cooling maps) and the
    PWM RGB LEDs (blue PWM2). Blue is the boot/running status LED.
- The OpenWrt board.d `02_network` for `askey,sbe1v1k` maps
  `lan1 lan2 lan3` to LAN/`br-lan` and `wan` to WAN. The base-files LAN
  default is static `192.168.1.1/24`, not DHCP client.
- **0349, 0350 and 0351 modify only `arch/arm64/boot/dts/qcom/ipq9574-rdp433.dts`.**
  They do not touch `ipq9570-sbe1v1k.dts`. Therefore arm A is a true control
  for whether the RDP433 port-node/label rework has any role in the SBE1V1K
  ARP/fan/LED symptom. `scripts/validate-sbe1v1k.py` asserts the SBE DTS is
  unchanged from the upstream clone and validates the compiled SBE DTB.

## Build variants (`workflow_dispatch.inputs.variant`)

| variant | Purpose | 0349–0351 | LuCI | mac80211/backports-7.2 |
|---|---|---|---|---|
| `full` | 03ad baseline reproducible build | refreshed overlay applied, not isolated | included | patched as baseline |
| `probe-min` (A) | minimal network probe | **all three isolated; overlay not installed** | **not selected** | patched as baseline |
| `no-backports` (B) | rollback-only comparison record | baseline (overlay applied) | not selected | **pending-731 and hex.h changes skipped; mac80211/wpad/ath packages disabled** |

`probe-min` keeps the DTSI platform patches 0343–0345 (PPE base, EDMA,
MDIO) and device-required `kmod-ath12k` + firmware. It does not stack the
optional LuCI/plugin packages. All baseline hardware workarounds needed to
build (910/911 uevent hacks, crypto/libphy kmod metadata, pending-731 only
when backports are enabled, mac80211 hex.h, dtc flag) stay in place except
for the deliberately reverted B items.

`no-backports` is intentionally a record/control: it skips the two
mac80211/backports-7.2 compatibility changes added for 03ad22fb and removes
mac80211/cfg80211/ath/wpad packages from `.config`. The Linux 7.3.9 tree
still contains native `drivers/net/wireless/ath/ath12k`; that source is
recorded, but no claim is made that a native ath12k kmod package is
produced by this control.

## CI post-package gate

`scripts/validate-sbe1v1k.py` runs immediately after `world` and before
artifact upload. It checks:

- `profiles.json` and `sha256sums` for `askey_sbe1v1k` images;
- DTS and compiled DTB port/PHY/MDIO/PPE/label mapping, plus no lan4/lan5;
- `br-lan` members `lan1 lan2 lan3`, WAN, static `192.168.1.1`, no DHCP LAN;
- `initramfs-uImage.itb` FDT header, kernel/fdt nodes, config references;
- eMMC mainline markers (`0:HLOS`/`rootfs`/`rootfs_data`), 64KiB factory
  padding, sysupgrade tar kernel/root/CONTROL nodes;
- dtc warnings/FATAL, module-missing/undefined/unknown-symbol/implicit
  declaration errors and eth/mdio/ppe/ath12k traces and packaged kmods.

The report is written to `logs/validation-summary.txt` and uploaded as
`sbe1v1k-<variant>-validation`; the image artifact also carries the summary.
Any FAIL makes the run fail even though the firmware artifact is still
uploaded for inspection.

## RAM boot guidance

Both A and B use the same mainline `Device/FitImage` + `Device/EmmcImage`
composition. The build exposes `*-initramfs-uImage.itb` (when the normal
OpenWrt initramfs image is generated) for RAM boot/TFTP without writing
eMMC. Validate DHCP/SSH from that image first, then decide whether to flash
`squashfs-factory.bin` or `squashfs-sysupgrade.bin`. This repository can
only statically verify the initramfs FIT and presence; actual U-Boot RAM
boot and DHCP/SSH require hardware.

## Patch change inventory

- `reports/0349-0351-rework.diff`: exact unified diff from upstream
  `patches-6.18/0349-*` and `0351-*` to `probe-patches/0349-*` and
  `probe-patches/0351-*` (0349 rebased to the split 7.3.9 RDP433 board file,
  0351 line numbers refreshed; 0350 remains upstream).
- `scripts/prepare-sbe1v1k.sh`: all 7.3.9 driver/build compatibility changes
  are explicit shell edits with comments and assertions (generic hack 910/911,
  pending 731, SHA3/GHASH/MICHAEL_MIC/libphy metadata, mac80211 hex.h,
  dtc flag, variant A/B switches).
- `scripts/validate-sbe1v1k.py`: post-package gate and machine-readable output.
