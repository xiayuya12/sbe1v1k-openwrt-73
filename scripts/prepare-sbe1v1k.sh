#!/usr/bin/env bash
set -euo pipefail

WRT_DIR="${1:-$HOME/openwrt}"
MODE="${2:-baseline}"               # baseline = 6.18 基线; probe = 7.3.9 探针
PATCHVER="${3:-7.3}"
LINUX_VER="${4:-7.3.9}"
LINUX_SHA256="${5:-}"
SKIP_FEEDS_INSTALL="${SKIP_FEEDS_INSTALL:-0}"

export TERM=dumb
export LC_ALL=C
cd "$WRT_DIR"

log() { echo "[$(date -u '+\%H:\%M:\%S')]$*"; }

QCB_DIR="target/linux/qualcommbe"
QCB_MK="${QCB_DIR}/Makefile"
GEN_DIR="target/linux/generic"
[ -f "$QCB_MK" ] \vert{}\vert{} { echo "FATAL: missing $QCB_MK"; exit 1; }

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

# 3. probe 模式写入 7.3.9 槽位、哈希与 generic/kernel-<PATCHVER>
if [ "$MODE" = "probe" ]; then
  if [ -z "$LINUX_SHA256" ]; then
    LINUX_SHA256="$(resolve_linux_sha256 "$LINUX_VER")"
  fi
  [[ "$LINUX_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "FATAL: bad sha256: $LINUX_SHA256"; exit 1; }

  suffix="${LINUX_VER#${PATCHVER}}"
  [ -n "$suffix" ] || suffix=".0"

  sed -i "s/^KERNEL_PATCHVER:=.*/KERNEL_PATCHVER:=${PATCHVER}/" "$QCB_MK"

  for d in "$QCB_DIR" "$GEN_DIR"; do
    [ -d "${d}/patches-${PATCHVER}" ] || [ ! -d "${d}/patches-6.18" ] \vert{}\vert{} cp -r "${d
