#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
PATCHVER="${2:-7.3}"
LINUX_VER="${3:-7.3.9}"
LINUX_SHA256="${4:-}"

cd "$WRT_DIR"

# 1. 隔离 video feed，避免 qt5/qt6 递归依赖刷屏
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
./scripts/feeds update -a
./scripts/feeds uninstall video >/dev/null 2>&1 || true
./scripts/feeds install -a

# 2. 核对 qualcommbe 目标定义与内核版本槽位（不改 DTS/DTSI）
QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

echo "=== qualcommbe Makefile header ==="
grep -nE '^(ARCH|BOARD|SUBTARGETS|FEATURES|KERNEL_PATCHVER|KERNEL_TESTING_PATCHVER|KERNELNAME)' "$QCB_MK" || true

# 仅在源码确实存在对应 7.3 内核目录/配置槽位时才切 PATCHVER，否则显式提示并保留原槽位做基线对齐
if [ -d "${QCB_DIR}/patches-${PATCHVER}" ] || grep -q "LINUX_KERNEL_HASH-${LINUX_VER}" include/kernel-version.mk 2>/dev/null; then
  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  if [ -n "$LINUX_SHA256" ] && [ -f include/kernel-version.mk ]; then
    sed -i "s/^LINUX_KERNEL_HASH-${LINUX_VER}:=.*/LINUX_KERNEL_HASH-${LINUX_VER}:=${LINUX_SHA256}/" include/kernel-version.mk || true
  fi
else
  echo "WARN: ${QCB_DIR}/patches-${PATCHVER} or ${LINUX_VER} hash not in upstream snapshot; keeping Makefile KERNEL_PATCHVER for target probe"
fi

# 3. 清理旧配置与 tmp 缓存，避免 choice 回退到 mediatek
rm -f .config .config.old
rm -rf tmp

# 先跑一次 prerelease/元数据生成，确认 Kconfig 里真实存在的 target 符号
make -s staging_dir/host/.prerelease-files >/dev/null 2>&1 || true

cat <<'EOF' > .config
CONFIG_TARGET_qualcommbe=y
CONFIG_TARGET_qualcommbe_ipq95xx=y
CONFIG_TARGET_MULTI_PROFILE=n
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_PACKAGE_luci=y
EOF

if grep -q 'define Device/askey_sbe1v1k' "${QCB_DIR}/image/ipq95xx.mk" 2>/dev/null; then
  echo "CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" >> .config
fi

make defconfig

# 4. 强校验（不用 head 制造 Broken pipe）
TARGET_LINES="$(grep -E '^CONFIG_TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS)=|DEVICE_askey_sbe1v1k=|KERNEL' .config || true)"
printf '%s\n' "$TARGET_LINES"

grep -q '^CONFIG_TARGET_qualcommbe=y' .config || {
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  echo "--- Check available TARGET_ symbols in tmp/.config-target.in ---"
  grep -E '^config TARGET_' tmp/.config-target.in 2>/dev/null || true
  exit 1
}

if grep -q '^CONFIG_TARGET_mediatek=y' .config; then
  echo "FATAL: CONFIG_TARGET_mediatek=y still active"
  exit 1
fi
