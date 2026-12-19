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

log() {
  echo "[$(date -u '+%H:%M:%S')] $*"
}

# 1. 隔离 video feed，避免 qt5/qt6 递归依赖污染 Kconfig
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
log "Updating & installing feeds..."
./scripts/feeds update -a
./scripts/feeds uninstall video >/dev/null 2>&1 || true
./scripts/feeds install -a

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

# 2. 切换 probe 内核槽位并准备 7.3 目录基线
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    log "Resolving linux_sha256 for ${LINUX_VER}..."
    LINUX_SHA256="$(resolve_linux_sha256 "$LINUX_VER")"
  elif ! [[ "$LINUX_SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "FATAL: invalid linux_sha256: ${LINUX_SHA256}"
    exit 1
  else
    LINUX_SHA256="$(printf '%s' "$LINUX_SHA256" | tr '[:upper:]' '[:lower:]')"
  fi

  log "Patching KERNEL_PATCHVER:=${PATCHVER} (${LINUX_VER})..."
  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  grep -q "^KERNEL_PATCHVER:=${PATCHVER}$" "$QCB_MK" || {
    echo "FATAL: failed to set KERNEL_PATCHVER:=${PATCHVER}"
    exit 1
  }

  [ -d "${QCB_DIR}/patches-${PATCHVER}" ] || [ ! -d "${QCB_DIR}/patches-6.18" ] || \
    cp -r "${QCB_DIR}/patches-6.18" "${QCB_DIR}/patches-${PATCHVER}"
  [ -f "${QCB_DIR}/config-${PATCHVER}" ] || [ ! -f "${QCB_DIR}/config-6.18" ] || \
    cp "${QCB_DIR}/config-6.18" "${QCB_DIR}/config-${PATCHVER}"

  if grep -q "^LINUX_KERNEL_HASH-${LINUX_VER}:=" include/kernel-version.mk 2>/dev/null; then
    sed -i "s/^LINUX_KERNEL_HASH-${LINUX_VER}:=.*/LINUX_KERNEL_HASH-${LINUX_VER}:=${LINUX_SHA256}/" include/kernel-version.mk
  else
    printf '\nLINUX_KERNEL_HASH-%s:=%s\n' "$LINUX_VER" "$LINUX_SHA256" >> include/kernel-version.mk
  fi

  git diff "$QCB_MK" include/kernel-version.mk || true
fi

# 3. 只清必要缓存，跳过耗时的全量 prereq
log "Cleaning target metadata cache and writing .config..."
rm -rf .config .config.old tmp/info tmp/.targetinfo* tmp/.kconfig*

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

# 4. 带 5 分钟超时的非交互 defconfig（不再调用 menuconfig / olddefconfig）
log "Running make defconfig (timeout 300s)..."
timeout -k 10 300 make -j1 defconfig < /dev/null

# 5. 强校验与失败诊断
echo "=== Verified .config target lines ==="
grep -E '^CONFIG_TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS)=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  echo "=== tmp/.targetinfo qualcommbe dump ==="
  grep -n -C 5 'qualcommbe' tmp/.targetinfo 2>/dev/null | head -n 60 || true
  echo "=== include/kernel-version.mk tail ==="
  tail -n 20 include/kernel-version.mk || true
  exit 1
fi

if grep -q '^CONFIG_TARGET_mediatek=y' .config; then
  echo "FATAL: CONFIG_TARGET_mediatek=y leaked"
  exit 1
fi

log "Prepare finished OK."
