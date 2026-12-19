#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-baseline}"               # baseline = 6.18 基线; probe = 7.3.9 探针
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"
SKIP_FEEDS_INSTALL="${SKIP_FEEDS_INSTALL:-0}"
INCLUDE_MIN_LUCI="${INCLUDE_MIN_LUCI:-1}"

export TERM=dumb
export LC_ALL=C
cd "$WRT_DIR"

log() { echo "[$(date -u '+%H:%M:%S')] $*"; }

QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
GEN_DIR="target/linux/generic"
[ -f "$QCB_MK" ] || { echo "FATAL: missing $QCB_MK"; exit 1; }

resolve_linux_sha256() {
  local ver="$1"
  local major="${ver%%.*}"
  local tar_name="linux-${ver}.tar.xz"
  local tmp_file hash url
  local urls=(
    "https://cdn.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
    "https://mirrors.edge.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
  )
  tmp_file="$(mktemp)"
  trap 'rm -f "$tmp_file"' RETURN
  for url in "${urls[@]}"; do
    if curl -fsSL --retry 3 --connect-timeout 15 "$url" -o "$tmp_file" 2>/dev/null; then
      hash="$(awk -v f="$tar_name" '$2 == f {print tolower($1); exit}' "$tmp_file")"
      if [[ "$hash" =~ ^[0-9a-f]{64}$ ]]; then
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

upsert_kconfig_val() {
  local file="$1" sym="$2" val="$3"
  if grep -q "^${sym}=" "$file" 2>/dev/null; then
    sed -i "s/^${sym}=.*/${sym}=${val}/" "$file"
  elif grep -q "^# ${sym} is not set" "$file" 2>/dev/null; then
    if [ "$val" = "n" ]; then
      :
    else
      sed -i "s/^# ${sym} is not set/${sym}=${val}/" "$file"
    fi
  else
    if [ "$val" = "n" ]; then
      printf '# %s is not set\n' "$sym" >> "$file"
    else
      printf '%s=%s\n' "$sym" "$val" >> "$file"
    fi
  fi
}

# 1. 还原探测期残留注入
git checkout -- "$QCB_MK" include/kernel-version.mk config/Config-kernel.in "${GEN_DIR}/kernel-${PATCHVER}" 2>/dev/null || true

# 2. Feeds（调试期可勾 skip_feeds_install=true 加速）
if [ -f feeds.conf.default ]; then
  sed -i '/^[[:space:]]*src-git[[:space:]]\+video[[:space:]]/s/^/# /' feeds.conf.default
fi
if [ "$SKIP_FEEDS_INSTALL" != "1" ]; then
  log "Updating & installing feeds..."
  ./scripts/feeds update -a
  ./scripts/feeds uninstall video >/dev/null 2>&1 || true
  ./scripts/feeds install -a
fi

# 3. probe 模式写入 7.3.9 槽位、哈希、generic/kernel-<PATCHVER> 与临时隔离已知冲突补丁
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    LINUX_SHA256="$(resolve_linux_sha256 "$LINUX_VER")"
  fi
  [[ "$LINUX_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "FATAL: bad sha256: $LINUX_SHA256"; exit 1; }

  suffix="${LINUX_VER#${PATCHVER}}"
  [ -n "$suffix" ] || suffix=".0"

  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"

  for d in "$QCB_DIR" "$GEN_DIR"; do
    [ -d "${d}/patches-${PATCHVER}" ] || [ ! -d "${d}/patches-6.18" ] || cp -r "${d}/patches-6.18" "${d}/patches-${PATCHVER}"
    [ -f "${d}/config-${PATCHVER}" ] || [ ! -f "${d}/config-6.18" ] || cp "${d}/config-6.18" "${d}/config-${PATCHVER}"
  done

  SKIP_PATCHES=(
    "0349-arm64-dts-qcom-Add-IPQ9574-RDP433-port-node.patch"
    "0350-arm64-dts-qcom-add-AQR-NVMEM-node-for-IPQ9574-RDP433.patch"
  )
  mkdir -p "/tmp/skipped-patches-${PATCHVER}"
  for p in "${SKIP_PATCHES[@]}"; do
    if [ -f "${QCB_DIR}/patches-${PATCHVER}/${p}" ]; then
      mv "${QCB_DIR}/patches-${PATCHVER}/${p}" "/tmp/skipped-patches-${PATCHVER}/"
      log "Temporarily isolated ${p} for probe."
    fi
  done

  GEN_KERNEL_MK="${GEN_DIR}/kernel-${PATCHVER}"
  if [ ! -f "$GEN_KERNEL_MK" ]; then
    if [ -f "${GEN_DIR}/kernel-6.18" ]; then
      cp "${GEN_DIR}/kernel-6.18" "$GEN_KERNEL_MK"
    else
      : > "$GEN_KERNEL_MK"
    fi
  fi

  upsert_mk_var "$GEN_KERNEL_MK" "LINUX_VERSION-${PATCHVER}" "$suffix"
  upsert_mk_var "$GEN_KERNEL_MK" "LINUX_KERNEL_HASH-${LINUX_VER}" "$LINUX_SHA256"
  upsert_mk_var "include/kernel-version.mk" "LINUX_VERSION-${PATCHVER}" "$suffix"
  upsert_mk_var "include/kernel-version.mk" "LINUX_KERNEL_HASH-${LINUX_VER}" "$LINUX_SHA256"

  log "Wrote ${GEN_KERNEL_MK} (LINUX_VERSION-${PATCHVER}:=${suffix})"
fi

# 4. 清理旧缓存并写最小 .config，用 defconfig 做单次收敛
rm -rf .config .config.old tmp/info tmp/.targetinfo* tmp/.kconfig* tmp/.config-*
cat <<'EOF' > .config
CONFIG_DEVEL=y
CONFIG_TARGET_qualcommbe=y
CONFIG_TARGET_qualcommbe_ipq95xx=y
CONFIG_TARGET_MULTI_PROFILE=n
CONFIG_TARGET_PER_DEVICE_ROOTFS=y
CONFIG_KERNEL_WERROR=n
EOF
if grep -q 'define Device/askey_sbe1v1k' "${QCB_DIR}/image/ipq95xx.mk" 2>/dev/null; then
  echo "CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_askey_sbe1v1k=y" >> .config
fi
if [ "$INCLUDE_MIN_LUCI" = "1" ]; then
  cat <<'EOF' >> .config
CONFIG_PACKAGE_luci=y
CONFIG_PACKAGE_luci-base=y
CONFIG_PACKAGE_luci-mod-admin-full=y
CONFIG_PACKAGE_luci-i18n-base-zh-cn=y
CONFIG_PACKAGE_uhttpd=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_libustream-mbedtls=y
EOF
fi

log "Running make defconfig (MODE=${MODE})..."
timeout -k 10 300 make -j1 defconfig < /dev/null > /tmp/defconfig.out 2> /tmp/defconfig.err || {
  cat /tmp/defconfig.err || true
  exit 1
}

upsert_kconfig_val ".config" "CONFIG_KERNEL_WERROR" "n"

grep -E '^CONFIG_(DEVEL|TARGET_(qualcommbe|ipq95xx|MULTI_PROFILE|PER_DEVICE_ROOTFS)|PACKAGE_(luci|uhttpd|ca-bundle|libustream-mbedtls))=|DEVICE_askey_sbe1v1k=' .config || true

if ! grep -q '^CONFIG_TARGET_qualcommbe=y' .config; then
  echo "FATAL: CONFIG_TARGET_qualcommbe lost in MODE=${MODE}"
  tail -n 30 /tmp/defconfig.err || true
  exit 1
fi

log "Prepare finished OK (MODE=${MODE})."
