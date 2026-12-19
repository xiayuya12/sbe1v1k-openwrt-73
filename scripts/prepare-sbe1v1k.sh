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
GEN_DIR="target/linux/generic"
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

upsert_mk_var() {
  local file="$1" key="$2" val="$3"
  if grep -q "^${key}:=" "$file" 2>/dev/null; then
    sed -i "s/^${key}:=.*/${key}:=${val}/" "$file"
  else
    printf '\n%s:=%s\n' "$key" "$val" >> "$file"
  fi
}

copy_slot_if_missing() {
  local base_dir="$1" src_ver="$2" dst_ver="$3"
  if [ ! -d "${base_dir}/patches-${dst_ver}" ] && [ -d "${base_dir}/patches-${src_ver}" ]; then
    cp -r "${base_dir}/patches-${src_ver}" "${base_dir}/patches-${dst_ver}"
  fi
  if [ ! -f "${base_dir}/config-${dst_ver}" ] && [ -f "${base_dir}/config-${src_ver}" ]; then
    cp "${base_dir}/config-${src_ver}" "${base_dir}/config-${dst_ver}"
  fi
}

# 2. 切换 probe 内核槽位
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

  suffix="${LINUX_VER#${PATCHVER}}"
  [ -n "$suffix" ] || suffix=".0"

  log "Patching KERNEL_PATCHVER:=${PATCHVER}, LINUX_VERSION-${PATCHVER}:=${suffix} (${LINUX_VER})..."
  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"
  grep -q "^KERNEL_PATCHVER:=${PATCHVER}$" "$QCB_MK"

  copy_slot_if_missing "$QCB_DIR" "6.18" "$PATCHVER"
  copy_slot_if_missing "$GEN_DIR" "6.18" "$PATCHVER"

  upsert_mk_var "include/kernel-version.mk" "LINUX_VERSION-${PATCHVER}" "$suffix"
  upsert_mk_var "include/kernel-version.mk" "LINUX_KERNEL_HASH-${LINUX_VER}" "$LINUX_SHA256"
fi

# 3. 清理旧缓存并先测 qualcommbe DUMP=1
log "Cleaning stale config and metadata caches..."
rm -rf .config .config.old tmp/info tmp/.targetinfo* tmp/.kconfig* tmp/.config-*

make -j"$(nproc)" -C "$QCB_DIR" DUMP=1 \
  TOPDIR="$WRT_DIR" \
  INCLUDE_DIR="$WRT_DIR/include" \
  SCRIPT_DIR="$WRT_DIR/scripts" \
  > /tmp/qcb-targetinfo 2>/tmp/qcb-targetinfo.err || true

if grep -q 'Linux-Version: <LINUX_VERSION>' /tmp/qcb-targetinfo && [ "$MODE" = "probe" ]; then
  log "Injecting fallback LINUX_VERSION:=${LINUX_VER} in ${QCB_MK}..."
  if ! grep -q '^LINUX_VERSION:=' "$QCB_MK"; then
    sed -i "/^include \$(INCLUDE_DIR)\/target\.mk/a LINUX_VERSION:=${LINUX_VER}" "$QCB_MK"
  fi
  make -j"$(nproc)" -C "$QCB_DIR" DUMP=1 \
    TOPDIR="$WRT_DIR" \
    INCLUDE_DIR="$WRT_DIR/include" \
    SCRIPT_DIR="$WRT_DIR/scripts" \
    > /tmp/qcb-targetinfo 2>/tmp/qcb-targetinfo.err || true
fi

grep -E '^(Target:|Linux-Version:|Linux-Release:)' /tmp/qcb-targetinfo || true

# 4. 尝试让顶层重建 tmp/.targetinfo（不触发 menuconfig）
log "Rebuilding top-level tmp/.targetinfo..."
timeout -k 10 180 make -j"$(nproc)" tmp/.targetinfo < /dev/null 2>/tmp/top-targetinfo.err || true
if [ -f tmp/.targetinfo ] && [ -x scripts/target-metadata.pl ]; then
  perl scripts/target-metadata.pl config tmp/.targetinfo > tmp/.config-target.in 2>/dev/null || true
  echo "=== tmp/.config-target.in TARGET_qualcommbe ==="
  grep -n -C 4 'config TARGET_qualcommbe\b' tmp/.config-target.in || true
fi

# 5. 写入最小目标配置并跑 defconfig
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

log "Running make defconfig (timeout 300s)..."
timeout -k 10 300 make -j1 defconfig < /dev/null

# 6. 强校验
echo "=== Verified .config target lines ==="
grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS))=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  echo "=== /tmp/top-targetinfo.err tail ==="
  tail -n 20 /tmp/top-targetinfo.err || true
  exit 1
fi
if grep -q '^CONFIG_TARGET_mediatek=y' .config; then
  echo "FATAL: CONFIG_TARGET_mediatek=y leaked"
  exit 1
fi

log "Prepare finished OK."
