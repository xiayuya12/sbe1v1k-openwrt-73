#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-probe}"                  # baseline = 6.18 基线; probe = 7.3.9 硬适配探测
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"
SKIP_FEEDS_INSTALL="${SKIP_FEEDS_INSTALL:-0}"

export TERM=dumb
export LC_ALL=C

cd "$WRT_DIR"

log() { echo "[$(date -u '+%H:%M:%S')] $*"; }

QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
GEN_DIR="target/linux/generic"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

# 1. 还原此前探测脚本可能留下的树内改动，避免重复注入
git checkout -- "$QCB_MK" include/kernel-version.mk config/Config-kernel.in 2>/dev/null || true

# 2. Feeds 隔离（可设 SKIP_FEEDS_INSTALL=1 跳过 telephony 刷屏）
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
if [ "$SKIP_FEEDS_INSTALL" != "1" ]; then
  log "Updating & installing feeds..."
  ./scripts/feeds update -a
  ./scripts/feeds uninstall video >/dev/null 2>&1 || true
  ./scripts/feeds install -a
else
  log "Skipping feeds install (SKIP_FEEDS_INSTALL=1)."
fi

# 3. probe 模式写入 7.3.9 槽位与 SHA-256
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    tar_name="linux-${LINUX_VER}.tar.xz"
    major="${LINUX_VER%%.*}"
    sum_file="$(mktemp)"
    curl -fsSL --retry 3 --connect-timeout 15 \
      "https://cdn.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc" -o "$sum_file"
    LINUX_SHA256="$(awk -v f="$tar_name" '$2 == f {print tolower($1); exit}' "$sum_file")"
    rm -f "$sum_file"
  fi
  [[ "$LINUX_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "FATAL: bad sha256: $LINUX_SHA256"; exit 1; }

  suffix="${LINUX_VER#${PATCHVER}}"
  [ -n "$suffix" ] || suffix=".0"

  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  for d in "$QCB_DIR" "$GEN_DIR"; do
    [ -d "${d}/patches-${PATCHVER}" ] || [ ! -d "${d}/patches-6.18" ] || cp -r "${d}/patches-6.18" "${d}/patches-${PATCHVER}"
    [ -f "${d}/config-${PATCHVER}" ] || [ ! -f "${d}/config-6.18" ] || cp "${d}/config-6.18" "${d}/config-${PATCHVER}"
  done

  if grep -q "^LINUX_VERSION-${PATCHVER}:=" include/kernel-version.mk 2>/dev/null; then
    sed -i "s/^LINUX_VERSION-${PATCHVER}:=.*/LINUX_VERSION-${PATCHVER}:=${suffix}/" include/kernel-version.mk
  else
    printf '\nLINUX_VERSION-%s:=%s\n' "$PATCHVER" "$suffix" >> include/kernel-version.mk
  fi
  if grep -q "^LINUX_KERNEL_HASH-${LINUX_VER}:=" include/kernel-version.mk 2>/dev/null; then
    sed -i "s/^LINUX_KERNEL_HASH-${LINUX_VER}:=.*/LINUX_KERNEL_HASH-${LINUX_VER}:=${LINUX_SHA256}/" include/kernel-version.mk
  else
    printf '\nLINUX_KERNEL_HASH-%s:=%s\n' "$LINUX_VER" "$LINUX_SHA256" >> include/kernel-version.mk
  fi
fi

# 4. 写最小种子 .config，并用 conf --olddefconfig 快检（不走 toplevel menuconfig）
rm -rf .config .config.old tmp/info tmp/.targetinfo* tmp/.kconfig* tmp/.config-*
cat <<'EOF' > .config
CONFIG_DEVEL=y
CONFIG_TARGET_qualcommbe=y
CONFIG_TARGET_qualcommbe_ipq95xx=y
CONFIG_TARGET_MULTI_PROFILE=n
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
EOF
if grep -q 'define Device/askey_sbe1v1k' "${QCB_DIR}/image/ipq95xx.mk" 2>/dev/null; then
  echo "CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" >> .config
fi

make -j"$(nproc)" -C scripts/config conf >/dev/null

log "Running conf --olddefconfig (timeout 60s, no menuconfig)..."
if ! timeout -k 10 60 env TOPDIR="$WRT_DIR" KCONFIG_CONFIG="$WRT_DIR/.config" \
  ./scripts/config/conf --olddefconfig Config.in < /dev/null > /tmp/conf-olddef.out 2> /tmp/conf-olddef.err; then
  echo "FATAL: conf --olddefconfig failed"
  tail -n 40 /tmp/conf-olddef.err || true
  exit 1
fi

echo "=== Verified .config target lines ==="
grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS))=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after conf --olddefconfig"
  grep -n -A 20 'prompt "Target System"' tmp/.config-target.in 2>/dev/null || true
  exit 1
fi

log "Prepare finished OK."
