#!/usr/bin/env bash
# =============================================================================
# cip-verify.sh — Build test & verifikasi modul setelah upgrade CIP
#
#   bash scripts/cip-verify.sh config          # Kconfig + defconfig (cepat)
#   bash scripts/cip-verify.sh prepare         # + generated headers (basic)
#   bash scripts/cip-verify.sh modules drivers/misc/mediatek/xxx   # modul tertentu
#   bash scripts/cip-verify.sh full            # Image.gz lengkap (deep)
#   bash scripts/cip-verify.sh changed         # kompilasi semua file .c yang berubah
#
# Env: KERNEL_DIR, OUT_DIR, CROSS_COMPILE (default aarch64-linux-gnu-), JOBS
# =============================================================================

set -Eeuo pipefail

KERNEL_DIR="${KERNEL_DIR:-$PWD/kernel}"
OUT_DIR="${OUT_DIR:-${KERNEL_DIR}/out}"
JOBS="${JOBS:-$(nproc)}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
DEFCONFIG="${DEFCONFIG:-earth_defconfig}"
CMD="${1:-prepare}"
[[ $# -gt 0 ]] && shift

cd "$KERNEL_DIR"
mkdir -p "$OUT_DIR"

log() { printf '[verify] %s\n' "$*" >&2; }
die() { printf '[verify] ERROR: %s\n' "$*" >&2; exit 1; }

base_make() {
  make -C "$KERNEL_DIR" -j"$JOBS" ARCH=arm64 O="$OUT_DIR" \
    CROSS_COMPILE="$CROSS_COMPILE" "$@"
}

cmd_config() {
  log "earth_defconfig ..."
  base_make "$DEFCONFIG"
  log "olddefconfig ..."
  base_make olddefconfig
}

cmd_prepare() {
  cmd_config
  log "prepare + scripts ..."
  base_make prepare scripts
}

cmd_modules() {
  local dir="${1:-}"
  [[ -n "$dir" ]] || die "butuh path modul, cth: drivers/misc/mediatek/connectivity"
  cmd_prepare
  log "kompilasi modul: ${dir}"
  base_make M="$dir"
}

cmd_full() {
  cmd_prepare
  log "build Image.gz ..."
  base_make Image.gz
}

cmd_changed() {
  cmd_prepare
  local -a dirs=()
  mapfile -t dirs < <(
    git diff --name-only HEAD~1 HEAD -- '*.c' '*.h' \
      | xargs -r -n1 dirname | sort -u \
      | grep -E '^(drivers|fs|net|kernel|mm|sound|arch/arm64)/' || true
  )
  (( ${#dirs[@]} > 0 )) || { log "tidak ada file .c/.h yang berubah"; return 0; }
  for d in "${dirs[@]}"; do
    log "kompilasi ulang: $d"
    base_make M="$d" || { log "GAGAL di $d"; return 1; }
  done
}

case "$CMD" in
  config)   cmd_config "$@" ;;
  prepare)  cmd_prepare "$@" ;;
  modules)  cmd_modules "$@" ;;
  full)     cmd_full "$@" ;;
  changed)  cmd_changed "$@" ;;
  *) die "subcommand tidak dikenali: $CMD" ;;
esac
