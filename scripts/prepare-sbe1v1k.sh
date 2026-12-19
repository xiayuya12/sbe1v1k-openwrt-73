#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-probe}"         # baseline = 保留官方 6.18; probe = 硬切 7.3.9 测冲突
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"

export TERM=dumb
export LC_ALL=C

cd "$WRT_DIR"

# 1. 隔离 video feed，避免 qt5/qt6 递归依赖污染 Kconfig
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
./scripts/feeds update -a
./scripts/feeds uninstall video >/dev/null 2>&1 || true
./scripts/feeds install -a

# 2. 校验 qualcommbe 目标（不改 DTS/DTSI）
QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

resolve_linux_sha256() {
  local ver="$1"
  local major="${ver%%.*}"
  local tar_name="linux-${ver}.tar.xz"
  local tmp_dir sum_file hash url
  local urls=(
    "https://cdn.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
    "https://mirrors.edge.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
  )

  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  sum_file="$tmp_dir/sha256sums.asc"

  for url in "${urls[@]}"; do
    if curl -fsSL --retry 3 --connect-timeout 15 "$url" -o "$sum_file" 2>/dev/null; then
      hash="$(awk -v f="$tar_name" '$2 == f {print tolower($1); exit}' "$sum_file")"
      if [[ "$hash" =~ ^[0-9a-f]{64}$ ]]; then
        echo "Resolved ${tar_name} sha256 from ${url}: ${hash}" >&2
        printf '%s' "$hash"
        return 0
      fi
    fi
  done

  echo "FATAL: could not resolve valid sha256 for ${tar_name}" >&2
  return 1
}

# 3. 内核槽位切换（仅 probe 模式）
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    LINUX_SHA256="$(resolve_linux_sha256 "$LINUX_VER")"
  elif ! [[ "$LINUX_SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "FATAL: invalid linux_sha256: ${LINUX_SHA256}"
    exit 1
  else
    LINUX_SHA256="$(printf '%s' "$LINUX_SHA256" | tr '[:upper:]' '[:lower:]')"
  fi

  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  grep -q "^KERNEL_PATCHVER:=${PATCHVER}$" "$QCB_MK"

  [ -d "${QCB_DIR}/patches-${PATCHVER}" ] || [ ! -d "${QCB_DIR}/patches-6.18" ] || \
    cp -r "${QCB_DIR}/patches-6.18" "${QCB_DIR}/patches-${PATCHVER}"
  [ -f "${QCB_DIR}/config-${PATCHVER}" ] || [ ! -f "${QCB_DIR}/config-6.18" ] || \
    cp "${QCB_DIR}/config-6.18" "${QCB_DIR}/config-${PATCHVER}"

  if grep -q "^LINUX_KERNEL_HASH-${LINUX_VER}:=" include/kernel-version.mk 2>/dev/null; then
    sed -i "s/^LINUX_KERNEL_HASH-${LINUX_VER}:=.*/LINUX_KERNEL_HASH-${LINUX_VER}:=${LINUX_SHA256}/" include/kernel-version.mk
  else
    printf '\nLINUX_KERNEL_HASH-%s:=%s\n' "$LINUX_VER" "$LINUX_SHA256" >> include/kernel-version.mk
  fi
fi

# 4. 生成 .config 并做非交互收敛（绝不走 menuconfig）
rm -f .config .config.old
rm -rf tmp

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

# 先用 defconfig 补全缺失依赖，再做一次 olddefconfig 锁定目标；若仍失败直接报错退出
make defconfig < /dev/null
make olddefconfig < /dev/null

# 5. 强校验目标符号
grep -q '^CONFIG_TARGET_qualcommbe=y' .config || {
  echo "FATAL: CONFIG_TARGET_qualcommbe lost"
  exit 1
}
if grep -q '^CONFIG_TARGET_mediatek=y' .config; then
  echo "FATAL: CONFIG_TARGET_mediatek=y leaked"
  exit 1
fi

echo "=== Verified .config target lines ==="
grep -E '^CONFIG_TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS)=|DEVICE_askey_sbe1v1k=' .config || true
