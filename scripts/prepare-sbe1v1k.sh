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

# 1. 还原此前探测脚本可能留下的树内改动
git checkout -- "$QCB_MK" include/kernel-version.mk config/Config-kernel.in 2>/dev/null || true

# 2. 更新 feeds（可设 SKIP_FEEDS_INSTALL=1 跳过全量重装刷屏）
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

# 3. probe 模式切换 7.3.9 槽位与哈希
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

# 4. 清理旧配置与元数据缓存，先写最小种子 .config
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

# 5. 优先用 olddefconfig 保留种子选择；若仍丢 target 再跑 defconfig 对比
log "Running make olddefconfig (timeout 300s)..."
if ! timeout -k 10 300 make -j1 olddefconfig < /dev/null; then
  log "olddefconfig returned non-zero; falling back to defconfig..."
  timeout -k 10 300 make -j1 defconfig < /dev/null
fi

echo "=== Verified .config target lines ==="
grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|mediatek|MULTI_PROFILE|PER_DEVICE_ROOTFS))=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost after config convergence"
  echo "=== qualcommbe Makefile head ==="
  head -n 25 "$QCB_MK" || true
  echo "=== kernel-version.mk tail ==="
  tail -n 15 include/kernel-version.mk || true
  echo "=== Kconfig files matching TARGET_qualcommbe ==="
  grep -rn 'TARGET_qualcommbe' config/ tmp/ 2>/dev/null | head -n 20 || true
  exit 1
fi

log "Prepare finished OK."
