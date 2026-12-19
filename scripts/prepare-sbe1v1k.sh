#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-baseline}"      # baseline = 保留官方 6.18; probe = 硬切 7.3.9 测冲突
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"

cd "$WRT_DIR"

# 1. 隔离 video feed，避免 qt5/qt6 递归依赖污染 Kconfig
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
./scripts/feeds update -a
./scripts/feeds uninstall video >/dev/null 2>&1 || true
./scripts/feeds install -a

# 2. 核对 qualcommbe 目标定义（不改任何 DTS/DTSI）
QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

echo "=== qualcommbe Makefile header ==="
grep -nE '^(ARCH|BOARD|SUBTARGETS|FEATURES|KERNEL_PATCHVER|KERNEL_TESTING_PATCHVER|KERNELNAME)' "$QCB_MK" || true

# 3. 按模式决定内核槽位
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    echo "FATAL: linux_sha256 is required in probe mode (for ${LINUX_VER})"
    exit 1
  fi

  echo "=== [PROBE MODE] Forcing KERNEL_PATCHVER:=${PATCHVER} (${LINUX_VER}) ==="
  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  grep -q "^KERNEL_PATCHVER:=${PATCHVER}$" "$QCB_MK" || {
    echo "FATAL: failed to set KERNEL_PATCHVER:=${PATCHVER}"
    exit 1
  }

  # 若上游还没有 patches-7.3，先复制 patches-6.18 作为冲突探测基线
  if [ ! -d "${QCB_DIR}/patches-${PATCHVER}" ] && [ -d "${QCB_DIR}/patches-6.18" ]; then
    echo "Copying patches-6.18 -> patches-${PATCHVER} for conflict probe"
    cp -r "${QCB_DIR}/patches-6.18" "${QCB_DIR}/patches-${PATCHVER}"
  fi

  # 写入目标内核哈希
  if grep -q "^LINUX_KERNEL_HASH-${LINUX_VER}:=" include/kernel-version.mk 2>/dev/null; then
    sed -i "s/^LINUX_KERNEL_HASH-${LINUX_VER}:=.*/LINUX_KERNEL_HASH-${LINUX_VER}:=${LINUX_SHA256}/" include/kernel-version.mk
  else
    printf '\nLINUX_KERNEL_HASH-%s:=%s\n' "$LINUX_VER" "$LINUX_SHA256" >> include/kernel-version.mk
  fi
  git diff "$QCB_MK" include/kernel-version.mk || true
else
  echo "=== [BASELINE MODE] Keeping upstream snapshot KERNEL_PATCHVER ==="
fi

# 4. 清理旧配置与 tmp，生成干净的 askey_sbe1v1k .config
rm -f .config .config.old
rm -rf tmp

cat <<'EOF' > .config
CONFIG_TARGET_qualcommbe=y
CONFIG_TARGET_qualcommbe_ipq95xx=y
CONFIG_TARGET_MULTI_PROFILE=n
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_PACKAGE_luci=y
# 关闭内核调试符号，避免正式包体积膨胀
# CONFIG_KERNEL_DEBUG_KERNEL is not set
# CONFIG_KERNEL_DEBUG_INFO is not set
# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set
EOF

if grep -q 'define Device/askey_sbe1v1k' "${QCB_DIR}/image/ipq95xx.mk" 2>/dev/null; then
  echo "CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" >> .config
fi

make defconfig

# 5. 无 Broken pipe 强校验
echo "=== Verified .config target lines ==="
grep -E '^CONFIG_TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS)=|DEVICE_askey_sbe1v1k=' .config || true

grep -q '^CONFIG_TARGET_qualcommbe=y' .config || {
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  exit 1
}
if grep -q '^CONFIG_TARGET_mediatek=y' .config; then
  echo "FATAL: CONFIG_TARGET_mediatek=y leaked"
  exit 1
fi
