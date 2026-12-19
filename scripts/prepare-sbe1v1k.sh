#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
PATCHVER="${2:-7.3}"
LINUX_VER="${3:-7.3.9}"
LINUX_SHA256="${4:-}"

cd "$WRT_DIR"

# 1. 隔离 video feed，避免 qt5/qt6 递归依赖污染 Kconfig
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
./scripts/feeds update -a
./scripts/feeds uninstall video 2>/dev/null || true
./scripts/feeds install -a

# 2. 内核版本对齐（失败即停，避免假成功）
QCB_MK="target/linux/qualcommbe/Makefile"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

if grep -qE '^KERNEL_PATCHVER:=' "$QCB_MK"; then
  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
else
  echo "FATAL: KERNEL_PATCHVER not found in $QCB_MK"
  exit 1
fi

if [ -n "$LINUX_SHA256" ] && [ -f include/kernel-version.mk ]; then
  sed -i "s/^LINUX_KERNEL_HASH-${LINUX_VER}:=.*/LINUX_KERNEL_HASH-${LINUX_VER}:=${LINUX_SHA256}/" include/kernel-version.mk || true
fi

# 3. 动态探测 askey_sbe1v1k 实际设备符号（不硬猜旧名）
DEVICE_SYM="$(grep -rnE 'define Device/askey_sbe1v1k|DEVICE_askey_sbe1v1k' target/linux/qualcommbe/ config/ 2>/dev/null | head -n 1 || true)"
echo "Detected device hint: ${DEVICE_SYM:-<none, fallback to ipq95xx target>}"

cat <<'EOF' > .config
CONFIG_TARGET_qualcommbe=y
CONFIG_TARGET_qualcommbe_ipq95xx=y
CONFIG_TARGET_MULTI_PROFILE=n
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_TESTING_KERNEL=y
CONFIG_PACKAGE_luci=y
EOF

# 仅当源码中确实存在对应设备符号时才追加，避免 defconfig 整段回退
if grep -q 'askey_sbe1v1k' target/linux/qualcommbe/image/*.mk 2>/dev/null; then
  echo "CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" >> .config
fi

make defconfig

# 4. 强校验目标平台未被清空或串台
grep -q '^CONFIG_TARGET_qualcommbe=y' .config || {
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  grep -E 'TARGET_|sbe1v1k|KERNEL' .config | head -n 40 || true
  exit 1
}
grep -q '^CONFIG_TARGET_mediatek_filogic=y' .config && {
  echo "FATAL: leaked mediatek_filogic target"
  exit 1
}

echo "=== Verified .config target lines ==="
grep -E '^CONFIG_TARGET_(qualcommbe|ipq95xx|MULTI_PROFILE|PER_DEVICE_ROOTFS)|DEVICE_askey_sbe1v1k|KERNEL' .config | head -n 30
