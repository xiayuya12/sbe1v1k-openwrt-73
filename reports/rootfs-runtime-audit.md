# SBE1V1K A/B rootfs physical audit

Artifacts actually unpacked:

- A `probe-min`: Run 50571901446, artifact 17344705868, squashfs root from
  `openwrt-qualcommbe-ipq95xx-askey_sbe1v1k-squashfs-sysupgrade.bin`.
- B `no-backports`: Run 50571903616, artifact 17344326690, same image path.

## .manifest package assertions

Both `.manifest` files contain these packages (same versions in A and B):
`netifd - 2026.12.12~9cc9a5aa-r1`,
`odhcpd-ipv6only - 2026.12.06~2ff11d6b-r1`,
`dnsmasq - 2.93-r23`, `dropbear - 2026.95-r2`,
`procd - 2026.12.14~e9c33ebe-r1`,
`firewall4 - 2026.11.08~3722eadc-r1`,
`ubus - 2026.11.23~faa929a7-r1`, `uci - 2026.03.12~74f6277a-r1`,
`base-files - 1~2d24f29`, `busybox - 1.38.0-r7`.
No difference exists between A and B for these runtime packages.

## Squashfs rootfs file-level assertions (A and B identical)

| path | actual A | actual B |
|---|---|---|
| `/sbin/netifd` | `-rwxr-xr-x` 261779 | same |
| `/usr/sbin/odhcpd` | `-rwxr-xr-x` 132569 | same |
| `/usr/sbin/dnsmasq` | `-rwxr-xr-x` 273401 | same |
| `/usr/sbin/dropbear` | `-rwxr-xr-x` 238867 | same |
| `/sbin/procd` | `-rwxr-xr-x` 118347 | same |
| `/sbin/ubusd` | `-rwxr-xr-x` 32962 | same |
| `/bin/ubus` | `-rwxr-xr-x` 16400 | same |
| `/sbin/uci` | `-rwxr-xr-x` 16395 | same |
| `/etc/init.d/network` | `-rwxr-xr-x` 2995 | same |
| `/etc/init.d/dnsmasq` | `-rwxr-xr-x` 41805 | same |
| `/etc/init.d/dropbear` | `-rwxr-xr-x` 13430 | same |
| `/etc/init.d/odhcpd` | `-rwxr-xr-x` 6117 | same |
| `/etc/init.d/boot` | `-rwxr-xr-x` 1508 | same |
| `/etc/config/dhcp` | `-rw-------` 1244 | same |
| `/etc/config/dropbear` | `-rw-------` 286 | same |
| `/etc/config/network` | **absent** | **absent** |
| `/etc/board.json` | symlink -> `/tmp/sysinfo/board.json` | same |
| `/lib/preinit/82_config_generate` | `-rw-r--r--` 484 | same |
| `/bin/config_generate` | `-rwxr-xr-x` 13134 | same |
| `/bin/board_detect` | `-rwxr-xr-x` 1077 | same |
| `/etc/board.d/02_network` | `-rw-r--r--` 1151 | same |

`/etc/config/network` is intentionally absent in the squashfs: OpenWrt's
`/lib/preinit/82_config_generate` calls `/bin/board_detect` and
`/bin/config_generate` during preinit; the latter writes `/etc/config/network`
and `/etc/config/system` if missing. A and B contain the complete chain.
So the static rootfs artifact does **not** explain B's failure by missing
netifd/odhcpd/dnsmasq/dropbear or their init/config files.

This proves files exist and are executable, not that `procd`/`netifd` ran or
that `lan1`/`br-lan` were created. Runtime serial console is still required.

## LED stage beacon (diagnostic variant `diag`)

`diag-files/sbe-diag.sh` is installed as executable `/etc/rc.d/S00sbe-diag`
only for `variant=diag`. It drives the blue PWM LED via manual `brightness`
(no LED trigger module dependency) and logs `SBE-DIAG` to `/dev/kmsg` and
`/tmp/sbe-diag.log`:

- no known stage pattern: userspace hook never ran (stuck before rc.d or LED
  driver missing);
- 1 short flash: userspace alive, `lan1` missing (EDMA/PPE/PHY path);
- 2 short flashes: `lan1` exists, `br-lan` missing;
- 3 short flashes: `br-lan` exists with no member ports;
- 4 short flashes: `br-lan` has a member, no `192.168.1.1/24`;
- solid on: `br-lan` has `192.168.1.1/24` (static LAN ready).

This is a diagnostic aid only; it is not a hardware-validated guarantee.
