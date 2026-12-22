#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-baseline}"               # baseline = 6.18 基线; probe = 7.3.9 探针
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"
SKIP_FEEDS_INSTALL="${SKIP_FEEDS_INSTALL:-0}"
INCLUDE_MIN_LUCI="${INCLUDE_MIN_LUCI:-1}"
VARIANT="${VARIANT:-full}"
EARLYCON_DIAG="${EARLYCON_DIAG:-0}"
NETCONSOLE_DIAG="${NETCONSOLE_DIAG:-0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$VARIANT" in
  full|probe-min|no-backports|diag|s1-mdio-module|s1b-mdio-kmod) ;;
  *) echo "FATAL: unknown VARIANT=$VARIANT (expected full, probe-min, no-backports, diag, s1-mdio-module, s1b-mdio-kmod)"; exit 1 ;;
esac

export TERM=dumb
export LC_ALL=C
cd "$WRT_DIR"

log() { echo "[$(date -u '+%H:%M:%S')] $*"; }

QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
GEN_DIR="target/linux/generic"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

resolve_linux_sha256() {
  local ver="$1"
  local major="${ver%%.*}"
  local tar_name="linux-${ver}.tar.xz"
  local tmp_file hash url
  local urls=(
    "https://cdn.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
    "https://mirrors.edge.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
  )
  tmp_file="$(mktemp)"
  trap 'rm -f "$tmp_file"' RETURN
  for url in "${urls[@]}"; do
    if curl -fsSL --retry 3 --connect-timeout 15 "$url" -o "$tmp_file" 2>/dev/null; then
      hash="$(awk -v f="$tar_name" '$2 == f {print tolower($1); exit}' "$tmp_file")"
      if [[ "$hash" =~ ^[0-9a-f]{64}$ ]]; then
        printf '%s' "$hash"
        return 0
      fi
    fi
  done
  return 1
}

upsert_mk_var() {
  local file="$1" key="$2" val="$3"
  if grep -q "^${key}:=" "$file" 2>/dev/null; then
    sed -i "s/^${key}:=.*/${key}:=${val}/" "$file"
  else
    printf '\n%s:=%s\n' "$key" "$val" >> "$file"
  fi
}

upsert_kconfig_val() {
  local file="$1" sym="$2" val="$3"
  if grep -q "^${sym}=" "$file" 2>/dev/null; then
    sed -i "s/^${sym}=.*/${sym}=${val}/" "$file"
  elif grep -q "^# ${sym} is not set" "$file" 2>/dev/null; then
    if [ "$val" = "n" ]; then
      :
    else
      sed -i "s/^# ${sym} is not set/${sym}=${val}/" "$file"
    fi
  else
    if [ "$val" = "n" ]; then
      printf '# %s is not set\n' "$sym" >> "$file"
    else
      printf '%s=%s\n' "$sym" "$val" >> "$file"
    fi
  fi
}

# 1. 还原探测期残留注入
git checkout -- "$QCB_MK" include/kernel-version.mk config/Config-kernel.in "${GEN_DIR}/kernel-${PATCHVER}" 2>/dev/null || true

# 2. Feeds（调试期可勾 skip_feeds_install=true 加速）
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
if [ "$SKIP_FEEDS_INSTALL" != "1" ]; then
  log "Updating & installing feeds..."
  ./scripts/feeds update -a
  ./scripts/feeds uninstall video >/dev/null 2>&1 || true
  ./scripts/feeds install -a
fi

# 3. probe 模式写入 7.3.9 槽位、哈希、generic/kernel-<PATCHVER> 与临时隔离已知冲突补丁
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    LINUX_SHA256="$(resolve_linux_sha256 "$LINUX_VER")"
  fi
  [[ "$LINUX_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "FATAL: bad sha256: $LINUX_SHA256"; exit 1; }

  suffix="${LINUX_VER#${PATCHVER}}"
  [ -n "$suffix" ] || suffix=".0"

  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"

  for d in "$QCB_DIR" "$GEN_DIR"; do
    [ -d "${d}/patches-${PATCHVER}" ] || [ ! -d "${d}/patches-6.18" ] || cp -R "${d}/patches-6.18" "${d}/patches-${PATCHVER}"
    [ -f "${d}/config-${PATCHVER}" ] || [ ! -f "${d}/config-6.18" ] || cp "${d}/config-6.18" "${d}/config-${PATCHVER}"
  done

  if [ "$EARLYCON_DIAG" = "1" ]; then
    [ "$VARIANT" = "probe-min" ] || {
      echo "FATAL: EARLYCON_DIAG is restricted to the probe-min baseline" >&2
      exit 1
    }
    EARLYCON_CFG="${QCB_DIR}/config-${PATCHVER}"
    # Single diagnostic variable: make early serial output active despite
    # U-Boot resetting /chosen/bootargs from its environment. ARM64 offers
    # FROM_BOOTLOADER or FORCE, so a built-in cmdline must be forced. Keep the
    # existing U-Boot console speed/device and add only earlycon. This is a
    # RAM-boot initramfs test; no root= or eMMC write logic is changed.
    sed -i \
      -e '/^CONFIG_CMDLINE=/d' \
      -e '/^CONFIG_CMDLINE_FROM_BOOTLOADER=/d' \
      -e '/^# CONFIG_CMDLINE_FROM_BOOTLOADER is not set/d' \
      -e '/^CONFIG_CMDLINE_FORCE=/d' \
      -e '/^# CONFIG_CMDLINE_FORCE is not set/d' \
      "$EARLYCON_CFG"
    printf '%s\n' \
      'CONFIG_CMDLINE="earlycon=msm_serial_dm,0x78b1000 console=ttyMSM0,115200n8"' \
      'CONFIG_CMDLINE_FORCE=y' >> "$EARLYCON_CFG"
    grep -qxF 'CONFIG_CMDLINE="earlycon=msm_serial_dm,0x78b1000 console=ttyMSM0,115200n8"' "$EARLYCON_CFG" || {
      echo "FATAL: earlycon diagnostic CMDLINE was not written to ${EARLYCON_CFG}" >&2
      exit 1
    }
    grep -qxF 'CONFIG_CMDLINE_FORCE=y' "$EARLYCON_CFG" || {
      echo "FATAL: CONFIG_CMDLINE_FORCE was not written to ${EARLYCON_CFG}" >&2
      exit 1
    }
    log "EARLYCON_DIAG=1: only built-in cmdline forced to earlycon=msm_serial_dm,0x78b1000 console=ttyMSM0,115200n8 in ${EARLYCON_CFG}."
  fi

  if [ "$NETCONSOLE_DIAG" = "1" ]; then
    [ "$VARIANT" = "probe-min" ] || {
      echo "FATAL: NETCONSOLE_DIAG is restricted to the probe-min baseline" >&2
      exit 1
    }
    [ "$EARLYCON_DIAG" != "1" ] || {
      echo "FATAL: choose only one diagnostic (EARLYCON_DIAG or NETCONSOLE_DIAG)" >&2
      exit 1
    }
    NETCONSOLE_CFG="${QCB_DIR}/config-${PATCHVER}"
    # Single diagnostic variable: classic built-in netconsole. NETPOLL and
    # NET_POLL_CONTROLLER are def_bool NETCONSOLE in Linux 7.3.9. Do not set
    # NETCONSOLE_DYNAMIC, EXTENDED_LOG or any transport/driver option here.
    upsert_kconfig_val "$NETCONSOLE_CFG" "CONFIG_NETCONSOLE" "y"
    grep -qxF 'CONFIG_NETCONSOLE=y' "$NETCONSOLE_CFG" || {
      echo "FATAL: CONFIG_NETCONSOLE=y was not written to ${NETCONSOLE_CFG}" >&2
      exit 1
    }
    # ARM64 only offers FROM_BOOTLOADER or FORCE; U-Boot always supplies
    # bootargs, so force a built-in cmdline to make netconsole take effect.
    # Source IP is the recovery-side 192.168.255.1. Destination is limited
    # broadcast with the default ff:ff:ff:ff:ff:ff target MAC, so no unknown
    # collector MAC/IP is needed. UDP source and target ports are 6666.
    # Keep the normal ttyMSM0 console; no earlycon token is included.
    sed -i \
      -e '/^CONFIG_CMDLINE=/d' \
      -e '/^CONFIG_CMDLINE_FROM_BOOTLOADER=/d' \
      -e '/^# CONFIG_CMDLINE_FROM_BOOTLOADER is not set/d' \
      -e '/^CONFIG_CMDLINE_FORCE=/d' \
      -e '/^# CONFIG_CMDLINE_FORCE is not set/d' \
      "$NETCONSOLE_CFG"
    printf '%s\n' \
      'CONFIG_CMDLINE="netconsole=6666@192.168.255.1/lan1,6666@255.255.255.255/ console=ttyMSM0,115200n8"' \
      'CONFIG_CMDLINE_FORCE=y' >> "$NETCONSOLE_CFG"
    grep -qxF 'CONFIG_CMDLINE="netconsole=6666@192.168.255.1/lan1,6666@255.255.255.255/ console=ttyMSM0,115200n8"' "$NETCONSOLE_CFG" || {
      echo "FATAL: netconsole diagnostic CMDLINE was not written to ${NETCONSOLE_CFG}" >&2
      exit 1
    }
    grep -qxF 'CONFIG_CMDLINE_FORCE=y' "$NETCONSOLE_CFG" || {
      echo "FATAL: CONFIG_CMDLINE_FORCE was not written to ${NETCONSOLE_CFG}" >&2
      exit 1
    }
    log "NETCONSOLE_DIAG=1: CONFIG_NETCONSOLE=y; forced cmdline netconsole=6666@192.168.255.1/lan1,6666@255.255.255.255/ console=ttyMSM0,115200n8 in ${NETCONSOLE_CFG}."
  fi

  if [ "$VARIANT" = "s1-mdio-module" ] || [ "$VARIANT" = "s1b-mdio-kmod" ]; then
    MDIO_CFG="${QCB_DIR}/config-${PATCHVER}"
    # S1 deliberately changes exactly one kernel option. Everything else
    # remains identical to the 4ea6c15 diag build.
    sed -i 's/^CONFIG_MDIO_IPQ4019=y$/CONFIG_MDIO_IPQ4019=m/' "$MDIO_CFG"
    grep -qxF 'CONFIG_MDIO_IPQ4019=m' "$MDIO_CFG" || {
      echo "FATAL: S1 could not set CONFIG_MDIO_IPQ4019=m in ${MDIO_CFG}"
      exit 1
    }
    log "VARIANT=${VARIANT}: set ONLY CONFIG_MDIO_IPQ4019=m in ${MDIO_CFG}."
  fi

  if [ "$VARIANT" = "s1b-mdio-kmod" ]; then
    MDIO_KMOD_SRC="${SCRIPT_DIR}/../s1b-files/kmod-mdio-ipq4019.mk"
    [ -f "$MDIO_KMOD_SRC" ] || { echo "FATAL: missing S1b kmod metadata ${MDIO_KMOD_SRC}"; exit 1; }
    install -m 0644 "$MDIO_KMOD_SRC" \
      "$WRT_DIR/package/kernel/linux/modules/zz-sbe1v1k-mdio-ipq4019.mk"
    log "VARIANT=s1b-mdio-kmod: installed kmod-mdio-ipq4019 packaging metadata."
  fi

  # gpio-button-hotplug needs OpenWrt's exported uevent helpers. They live in
  # generic/hack-6.18 and are not selected automatically without hack-7.3.
  GEN_HACK_DIR="${GEN_DIR}/hack-${PATCHVER}"
  mkdir -p "$GEN_HACK_DIR"
  for p in "910-kobject_uevent.patch" "911-kobject_add_broadcast_uevent.patch"; do
    if [ ! -f "${GEN_DIR}/hack-6.18/${p}" ]; then
      echo "FATAL: missing generic hack prerequisite: ${GEN_DIR}/hack-6.18/${p}"
      exit 1
    fi
    cp -f "${GEN_DIR}/hack-6.18/${p}" "${GEN_HACK_DIR}/${p}"
    log "Enabled generic hack ${p} for ${PATCHVER}."
  done

  # Linux 7.3 renamed crypto/sha3_generic.ko to crypto/sha3.ko and split out
  # lib/crypto/libsha3.ko. Update the 6.18-era kmod file list so packaging sees
  # the real modules and autoloads the right one.
  CRYPTO_KMOD_MK="package/kernel/linux/modules/crypto.mk"
  if grep -qF 'FILES:=$(LINUX_DIR)/crypto/sha3_generic.ko' "$CRYPTO_KMOD_MK"; then
    sed -i \
      -e 's#FILES:=$(LINUX_DIR)/crypto/sha3_generic\.ko#FILES:=$(LINUX_DIR)/crypto/sha3.ko $(LINUX_DIR)/lib/crypto/libsha3.ko#' \
      -e 's#AUTOLOAD:=$(call AutoLoad,09,sha3_generic)#AUTOLOAD:=$(call AutoLoad,09,sha3)#' \
      "$CRYPTO_KMOD_MK"
    log "Updated kmod-crypto-sha3 module paths for Linux ${LINUX_VER}."
  fi
  grep -qF 'FILES:=$(LINUX_DIR)/crypto/sha3.ko $(LINUX_DIR)/lib/crypto/libsha3.ko' "$CRYPTO_KMOD_MK" \
    || { echo "FATAL: kmod-crypto-sha3 FILES was not updated"; exit 1; }
  grep -qF 'AUTOLOAD:=$(call AutoLoad,09,sha3)' "$CRYPTO_KMOD_MK" \
    || { echo "FATAL: kmod-crypto-sha3 AUTOLOAD was not updated"; exit 1; }

  # The no-backports control deliberately reverts both mac80211/backports
  # compatibility changes made for the 03ad22fb baseline.
  if [ "$VARIANT" != "no-backports" ]; then
  # mac80211 backports provide their own cfg80211, but still need the
  # ieee80211_ptr field in struct net_device. OpenWrt's pending patch 731 adds
  # CONFIG_CFG80211_HEADERS for exactly this case; generic/config-6.18
  # already enables it.
  GEN_PENDING_DIR="${GEN_DIR}/pending-${PATCHVER}"
  mkdir -p "$GEN_PENDING_DIR"
  p="731-net-permit-ieee80211_ptr-even-with-no-CFG82111-suppo.patch"
  if [ ! -f "${GEN_DIR}/pending-6.18/${p}" ]; then
    echo "FATAL: missing generic pending prerequisite: ${GEN_DIR}/pending-6.18/${p}"
    exit 1
  fi
  cp -f "${GEN_DIR}/pending-6.18/${p}" "${GEN_PENDING_DIR}/${p}"
  log "Enabled generic pending patch ${p} for ${PATCHVER}."

  # OpenWrt's cfg80211 sysfs MAC-address change patch calls mac_pton(), whose
  # declaration moved to linux/hex.h in Linux 7.3. Add the include after the
  # existing 120-* patch so backports-7.2 builds against the 7.3.9 headers.
  MAC80211_SUBSYS_PATCHES="package/kernel/mac80211/patches/subsys"
  if [ ! -d "$MAC80211_SUBSYS_PATCHES" ]; then
    echo "FATAL: missing ${MAC80211_SUBSYS_PATCHES}"
    exit 1
  fi
  cat > "${MAC80211_SUBSYS_PATCHES}/121-cfg80211-include-linux-hex-for-mac-pton.patch" <<'MAC80211_HEX_PATCH'
From: OpenWrt build compatibility <noreply@localhost>
Subject: [PATCH] wifi: cfg80211: include linux/hex.h for mac_pton

Linux 7.3 moved the mac_pton() declaration to linux/hex.h. OpenWrt's
sysfs MAC address change support calls it, so include the header
explicitly.

--- a/net/wireless/sysfs.c
+++ b/net/wireless/sysfs.c
@@ -11,6 +11,7 @@
 #include <linux/device.h>
 #include <linux/module.h>
 #include <linux/netdevice.h>
+#include <linux/hex.h>
 #include <linux/nl80211.h>
 #include <linux/rtnetlink.h>
 #include <net/cfg80211.h>
MAC80211_HEX_PATCH
  log "Added mac80211 compatibility patch for mac_pton on Linux ${LINUX_VER}."
  else
    log "VARIANT=no-backports: reverting pending-731 and mac80211 hex.h compatibility changes."
  fi

  # Linux 7.3.9 removed crypto/ghash-generic.ko; arm64 provides ghash-ce.ko.
  if grep -qF 'FILES:=$(LINUX_DIR)/crypto/ghash-generic.ko' "$CRYPTO_KMOD_MK"; then
    sed -i \
      -e 's#FILES:=$(LINUX_DIR)/crypto/ghash-generic\.ko#FILES:=$(LINUX_DIR)/arch/arm64/crypto/ghash-ce.ko#' \
      -e 's#AUTOLOAD:=$(call AutoLoad,09,ghash-generic)#AUTOLOAD:=$(call AutoLoad,09,ghash-ce)#' \
      "$CRYPTO_KMOD_MK"
    log "Updated kmod-crypto-ghash to the arm64 ghash-ce module for Linux ${LINUX_VER}."
  fi
  grep -qF 'FILES:=$(LINUX_DIR)/arch/arm64/crypto/ghash-ce.ko' "$CRYPTO_KMOD_MK" \
    || { echo "FATAL: kmod-crypto-ghash FILES was not updated"; exit 1; }
  grep -qF 'AUTOLOAD:=$(call AutoLoad,09,ghash-ce)' "$CRYPTO_KMOD_MK" \
    || { echo "FATAL: kmod-crypto-ghash AUTOLOAD was not updated"; exit 1; }

  # Linux 7.3.9 moved michael_mic into cfg80211 and dropped the separate
  # crypto module. Remove the stale mac80211 dependency so it is not selected
  # or packaged in probe mode.
  ATH_MK="package/kernel/mac80211/ath.mk"
  if grep -qF 'kmod-crypto-michael-mic' "$ATH_MK" 2>/dev/null; then
    sed -i 's/[[:space:]]+kmod-crypto-michael-mic//g' "$ATH_MK"
    log "Dropped obsolete kmod-crypto-michael-mic dependency from mac80211 ath.mk."
  fi

  # Linux 7.3.9 no longer exports a separate mdio-bus.ko; its code is part of
  # the built-in libphy on this target. Remove the stale file and autoload
  # entry from kmod-libphy.
  NETDEV_MK="package/kernel/linux/modules/netdevices.mk"
  if grep -qF 'drivers/net/phy/mdio-bus.ko' "$NETDEV_MK"; then
    python3 - "$NETDEV_MK" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
lines = path.read_text().splitlines(keepends=True)
out = []
removed = False
for line in lines:
    if "drivers/net/phy/mdio-bus.ko" in line and "FILES:=" not in line:
        if not out or not out[-1].rstrip("\r\n").endswith(" \\"):
            raise SystemExit(f"FATAL: unexpected kmod-libphy FILES block in {path}")
        out[-1] = out[-1].rstrip("\r\n")[:-2] + "\n"
        removed = True
        continue
    out.append(line.replace("$(call AutoLoad,15,libphy mdio-bus,1)",
                            "$(call AutoLoad,15,libphy,1)"))
text = "".join(out)
if not removed or "mdio-bus.ko" in text or "libphy mdio-bus" in text:
    raise SystemExit(f"FATAL: kmod-libphy metadata was not updated in {path}")
path.write_text(text)
PY
    log "Dropped mdio-bus.ko from kmod-libphy for Linux ${LINUX_VER}."
  fi
  if grep -qF 'drivers/net/phy/mdio-bus.ko' "$NETDEV_MK"; then
    echo "FATAL: obsolete mdio-bus.ko is still referenced by kmod-libphy"
    exit 1
  fi

  # Linux 7.3.9's dtc dropped the graph_child_address check. Passing its
  # -Wno flag makes dtc abort with "Unrecognized check name" during image
  # DTB generation, so remove only that obsolete flag from image.mk.
  IMAGE_MK="include/image.mk"
  if grep -qF -- '-Wno-graph_child_address' "$IMAGE_MK"; then
    sed -i '/-Wno-graph_child_address/d' "$IMAGE_MK"
    log "Removed obsolete -Wno-graph_child_address flag from ${IMAGE_MK}."
  fi
  if grep -qF -- '-Wno-graph_child_address' "$IMAGE_MK"; then
    echo "FATAL: obsolete -Wno-graph_child_address is still present in ${IMAGE_MK}"
    exit 1
  fi

  PATCH_DIR="${QCB_DIR}/patches-${PATCHVER}"
  # Rebased for the changed 7.3.9 board layout: 0349 adds the RDP433 port
  # nodes to the current board file, and 0351 inserts the port labels at
  # their new line numbers. 0350 still applies unchanged in between.
  PROBE_PATCH_OVERLAY="${SCRIPT_DIR}/../probe-patches"
  if [ "$VARIANT" != "probe-min" ] && [ "$VARIANT" != "diag" ] && [ "$VARIANT" != "s1-mdio-module" ] && [ "$VARIANT" != "s1b-mdio-kmod" ] && [ -d "$PROBE_PATCH_OVERLAY" ]; then
    for overlay in "${PROBE_PATCH_OVERLAY}"/*.patch; do
      [ -f "$overlay" ] || continue
      cp -f "$overlay" "${PATCH_DIR}/$(basename "$overlay")"
      log "Installed refreshed probe patch $(basename "$overlay") for Linux ${LINUX_VER}."
    done
  elif [ "$VARIANT" = "probe-min" ] || [ "$VARIANT" = "diag" ] || [ "$VARIANT" = "s1-mdio-module" ] || [ "$VARIANT" = "s1b-mdio-kmod" ]; then
    log "VARIANT=${VARIANT}: NOT installing RDP433 0349/0351 rework overlay."
  fi
  SKIP_DIR="/tmp/skipped-patches-${PATCHVER}"
  SKIP_PATCHES=(
    # Linux 7.3.9 already ships the IPQ6018 PWM binding, driver, DT node and fixes
    "0400-dt-bindings-pwm-add-IPQ6018-binding.patch"
    "0401-pwm-driver-for-qualcomm-ipq6018-pwm-block.patch"
    "0402-arm64-dts-qcom-ipq9574-add-pwm-node.patch"
    "0403-pwm-fix-period-calculation.patch"
  )
  if [ "$VARIANT" = "probe-min" ] || [ "$VARIANT" = "diag" ] || [ "$VARIANT" = "s1-mdio-module" ] || [ "$VARIANT" = "s1b-mdio-kmod" ]; then
    SKIP_PATCHES+=(
      # Disable the old RDP433 port-node/mapping/label stack for the A control.
      "0349-arm64-dts-qcom-Add-IPQ9574-RDP433-port-node.patch"
      "0350-arm64-dts-qcom-add-AQR-NVMEM-node-for-IPQ9574-RDP433.patch"
      "0351-arm64-dts-qcom-Add-label-to-EDMA-port-for-IPQ9574-RD.patch"
    )
    log "VARIANT=${VARIANT}: 0349-0351 isolation enabled; base EDMA/MDIO/qcom_ppe DTSI patches remain."
  fi
  mkdir -p "$SKIP_DIR"
  BEFORE_LIST="$(mktemp)"
  AFTER_LIST="$(mktemp)"
  ls -1A "$PATCH_DIR" | LC_ALL=C sort > "$BEFORE_LIST"
  log "Probe patch isolation BEFORE (${PATCH_DIR}):"
  sed 's/^/  BEFORE /' "$BEFORE_LIST"
  for p in "${SKIP_PATCHES[@]}"; do
    if [ -f "${PATCH_DIR}/${p}" ]; then
      mv "${PATCH_DIR}/${p}" "${SKIP_DIR}/"
      log "Temporarily isolated ${p} for probe."
    elif [ -f "${SKIP_DIR}/${p}" ]; then
      log "Already isolated ${p} (present in ${SKIP_DIR})."
    else
      echo "FATAL: expected probe-conflict patch not found: ${PATCH_DIR}/${p}"
      echo "       Upstream may have renamed it; refusing to continue with silent non-isolation."
      exit 1
    fi
  done
  ls -1A "$PATCH_DIR" | LC_ALL=C sort > "$AFTER_LIST"
  log "Probe patch isolation AFTER (${PATCH_DIR}):"
  sed 's/^/  AFTER  /' "$AFTER_LIST"
  log "Probe patch isolation diff (BEFORE -> AFTER):"
  diff -u --label "BEFORE ${PATCH_DIR}" --label "AFTER ${PATCH_DIR}" "$BEFORE_LIST" "$AFTER_LIST" || true
  for p in "${SKIP_PATCHES[@]}"; do
    if [ -e "${PATCH_DIR}/${p}" ]; then
      echo "FATAL: isolation failed, still present in ${PATCH_DIR}: ${p}"
      exit 1
    fi
  done
  rm -f "$BEFORE_LIST" "$AFTER_LIST"
  log "Isolation verified: ${#SKIP_PATCHES[@]} patches absent from ${PATCH_DIR}; they are kept in ${SKIP_DIR}."

  GEN_KERNEL_MK="${GEN_DIR}/kernel-${PATCHVER}"
  if [ ! -f "$GEN_KERNEL_MK" ]; then
    if [ -f "${GEN_DIR}/kernel-6.18" ]; then
      cp "${GEN_DIR}/kernel-6.18" "$GEN_KERNEL_MK"
    else
      : > "$GEN_KERNEL_MK"
    fi
  fi

  upsert_mk_var "$GEN_KERNEL_MK" "LINUX_VERSION-${PATCHVER}" "$suffix"
  upsert_mk_var "$GEN_KERNEL_MK" "LINUX_KERNEL_HASH-${LINUX_VER}" "$LINUX_SHA256"
  upsert_mk_var "include/kernel-version.mk" "LINUX_VERSION-${PATCHVER}" "$suffix"
  upsert_mk_var "include/kernel-version.mk" "LINUX_KERNEL_HASH-${LINUX_VER}" "$LINUX_SHA256"

  log "Wrote ${GEN_KERNEL_MK} (LINUX_VERSION-${PATCHVER}:=${suffix})"
fi

if [ "$VARIANT" = "diag" ] || [ "$VARIANT" = "s1-mdio-module" ] || [ "$VARIANT" = "s1b-mdio-kmod" ]; then
  DIAG_SRC="${SCRIPT_DIR}/../diag-files/sbe-diag.sh"
  [ -f "$DIAG_SRC" ] || { echo "FATAL: missing diagnostic hook ${DIAG_SRC}"; exit 1; }
  mkdir -p "$WRT_DIR/files/etc/rc.d"
  install -m 0755 "$DIAG_SRC" "$WRT_DIR/files/etc/rc.d/S00sbe-diag"
  log "VARIANT=${VARIANT}: installed /etc/rc.d/S00sbe-diag LED stage beacon."
fi

# 4. 清理旧缓存并写最小 .config，用 defconfig 做单次收敛
rm -rf .config .config.old tmp/info tmp/.targetinfo* tmp/.kconfig* tmp/.config-*
cat <<'EOF' > .config
CONFIG_DEVEL=y
CONFIG_TARGET_qualcommbe=y
CONFIG_TARGET_qualcommbe_ipq95xx=y
CONFIG_TARGET_MULTI_PROFILE=n
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_KERNEL_WERROR=n
EOF
if grep -q 'define Device/askey_sbe1v1k' "${QCB_DIR}/image/ipq95xx.mk" 2>/dev/null; then
  echo "CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" >> .config
fi
if [ "$VARIANT" = "s1b-mdio-kmod" ]; then
  echo "CONFIG_PACKAGE_kmod-mdio-ipq4019=y" >> .config
fi
if [ "$INCLUDE_MIN_LUCI" = "1" ]; then
  cat <<'EOF' >> .config
CONFIG_PACKAGE_luci=y
CONFIG_PACKAGE_luci-base=y
CONFIG_PACKAGE_luci-mod-admin-full=y
CONFIG_PACKAGE_luci-i18n-base-zh-cn=y
CONFIG_PACKAGE_uhttpd=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_libustream-mbedtls=y
EOF
fi

log "Running make defconfig (MODE=${MODE})..."
timeout -k 10 300 make -j1 defconfig < /dev/null > /tmp/defconfig.out 2> /tmp/defconfig.err || {
  cat /tmp/defconfig.err || true
  exit 1
}

upsert_kconfig_val ".config" "CONFIG_KERNEL_WERROR" "n"

if [ "$MODE" = "probe" ] && grep -q '^CONFIG_PACKAGE_kmod-crypto-michael-mic=y' .config; then
  log "Disabling obsolete CONFIG_PACKAGE_kmod-crypto-michael-mic for Linux ${LINUX_VER}."
  upsert_kconfig_val ".config" "CONFIG_PACKAGE_kmod-crypto-michael-mic" "n"
fi
if [ "$MODE" = "probe" ] && grep -q '^CONFIG_PACKAGE_kmod-crypto-michael-mic=y' .config; then
  echo "FATAL: obsolete CONFIG_PACKAGE_kmod-crypto-michael-mic is still selected"
  exit 1
fi

if [ "$VARIANT" = "no-backports" ]; then
  # B control: keep the 7.3.9 native kernel/driver stack and build without
  # mac80211/backports-7.2 or any package that depends on its cfg80211 modules.
  python3 - "$PWD/.config" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
prefixes = (
    "kmod-mac80211", "kmod-cfg80211", "kmod-ath", "kmod-mt76",
    "kmod-qcom-qmi-helpers", "wpad-", "hostapd", "ath12k-firmware-",
    "ipq-wifi-",
)
out, disabled = [], []
for line in path.read_text().splitlines():
    m = re.match(r"^CONFIG_PACKAGE_([^=]+)=y$", line)
    if m and m.group(1).startswith(prefixes):
        disabled.append(m.group(1))
        out.append(f"# CONFIG_PACKAGE_{m.group(1)} is not set")
    else:
        out.append(line)
path.write_text("\n".join(out) + "\n")
print("no-backports disabled", len(disabled), "packages")
for name in disabled:
    print("  -", name)
left = [n for n in disabled if f"CONFIG_PACKAGE_{n}=y" in path.read_text().splitlines()]
if left:
    raise SystemExit(f"FATAL: failed to disable {left}")
PY
  log "VARIANT=no-backports: wireless backports packages disabled; native 7.3.9 drivers remain."
fi

grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|MULTI_PROFILE|PER_DEVICE_ROOTFS)|PACKAGE_(luci|uhttpd|ca-bundle|libustream-mbedtls))=|DEVICE_askey_sbe1v1k=' .config || true

if [ "$INCLUDE_MIN_LUCI" = "1" ] && ! grep -q '^CONFIG_PACKAGE_luci=y' .config; then
  log "WARNING: CONFIG_PACKAGE_luci was not selected (INCLUDE_MIN_LUCI=${INCLUDE_MIN_LUCI}, SKIP_FEEDS_INSTALL=${SKIP_FEEDS_INSTALL}). LuCI will be absent from the image."
fi

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost in MODE=${MODE}"
  tail -n 30 /tmp/defconfig.err || true
  exit 1
fi

if [ "$MODE" = "probe" ]; then
  for p in "${SKIP_PATCHES[@]}"; do
    if [ -e "${QCB_DIR}/patches-${PATCHVER}/${p}" ]; then
      echo "FATAL: probe isolation was undone before compile: ${QCB_DIR}/patches-${PATCHVER}/${p}"
      exit 1
    fi
  done
  log "Post-defconfig isolation recheck OK (MODE=probe, PATCHVER=${PATCHVER}): ${#SKIP_PATCHES[@]} patches are still absent."
fi

log "Prepare finished OK (MODE=${MODE})."
