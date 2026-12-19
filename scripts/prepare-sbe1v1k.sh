#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-probe}"         # baseline = 6.18 基线; probe = 7.3.9 硬适配探测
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
        echo "Resolved ${tar_name} sha256: ${hash}" >&2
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

# 1. 还原此前脚本可能改脏的树内文件，并完整恢复 feeds 索引
git checkout -- "$QCB_MK" include/kernel-version.mk config/Config-kernel.in 2>/dev/null || true
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
log "Updating & installing full feeds (avoiding partial-feed missing deps)..."
./scripts/feeds update -a
./scripts/feeds install -a

# 2. probe 模式写入 7.3.9 槽位与哈希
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
  [ -d "${GEN_DIR}/patches-${PATCHVER}" ] || [ ! -d "${GEN_DIR}/patches-6.18" ] || \
    cp -r "${GEN_DIR}/patches-6.18" "${GEN_DIR}/patches-${PATCHVER}"
  [ -f "${GEN_DIR}/config-${PATCHVER}" ] || [ ! -f "${GEN_DIR}/config-6.18" ] || \
    cp "${GEN_DIR}/config-6.18" "${GEN_DIR}/config-${PATCHVER}"

  upsert_mk_var "include/kernel-version.mk" "LINUX_VERSION-${PATCHVER}" "$suffix"
  upsert_mk_var "include/kernel-version.mk" "LINUX_KERNEL_HASH-${LINUX_VER}" "$LINUX_SHA256"
fi

# 3. 清理配置与缓存，生成最小 .config 并跑带超时的 defconfig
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

log "Running make defconfig (timeout 300s)..."
timeout -k 10 300 make -j1 defconfig < /dev/null

echo "=== Verified .config target lines ==="
grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS))=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after defconfig"
  echo "=== Target symbols in tmp/.config-target.in ==="
  grep -n 'config TARGET_qualcommbe' tmp/.config-target.in 2>/dev/null || true
  exit 1
fi

log "Prepare finished OK."
