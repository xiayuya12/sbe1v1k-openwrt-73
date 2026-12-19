#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-probe}"         # baseline = 6.18 基线; probe = 7.3.9 探测
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"

export TERM=dumb
export LC_ALL=C

cd "$WRT_DIR"

log() {
  echo "[$(date -u '+%H:%M:%S')] $*"
}

QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

# 1. 仅在需要时更新 feeds（跳过 telephony 刷屏，按需可改回全量）
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
./scripts/feeds update -a
./scripts/feeds uninstall video >/dev/null 2>&1 || true
./scripts/feeds install -a -p luci -p packages -p routing >/dev/null 2>&1 || ./scripts/feeds install -a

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
        echo "Resolved ${tar_name} sha256: ${hash}" >&2
        printf '%s' "$hash"
        return 0
      fi
    fi
  done
  return 1
}

# 2. 先还原可能残留的 fallback 注入，再按模式写槽位
git checkout -- "$QCB_MK" include/kernel-version.mk config/Config-kernel.in 2>/dev/null || true

if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    LINUX_SHA256="$(resolve_linux_sha256 "$LINUX_VER")"
  fi
  suffix="${LINUX_VER#${PATCHVER}}"
  [ -n "$suffix" ] || suffix=".0"

  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  [ -d "${QCB_DIR}/patches-${PATCHVER}" ] || [ ! -d "${QCB_DIR}/patches-6.18" ] || \
    cp -r "${QCB_DIR}/patches-6.18" "${QCB_DIR}/patches-${PATCHVER}"
  [ -f "${QCB_DIR}/config-${PATCHVER}" ] || [ ! -f "${QCB_DIR}/config-6.18" ] || \
    cp "${QCB_DIR}/config-6.18" "${QCB_DIR}/config-${PATCHVER}"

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

# 3. 清理元数据缓存并跑 defconfig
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

timeout -k 10 300 make -j1 defconfig < /dev/null

echo "=== Verified .config target lines ==="
grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS))=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  exit 1
fi
log "Prepare finished OK."
