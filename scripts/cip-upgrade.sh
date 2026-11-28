#!/usr/bin/env bash
# =============================================================================
# cip-upgrade.sh — Upgrade Linux CIP pada kernel MediaTek 4.19 (Redmi 12C / earth)
#
# Kayaknya ini "satu-satunya" skrip yang Anda butuhkan. Ia dipakai baik oleh
# GitHub Actions maupun di laptop lokal (tinggal export env var).
#
# Subcommand:
#   init     - clone kernel + fetch branch referensi & remote CIP
#   detect   - deteksi versi sekarang/target, cetak KEY=VALUE ke stdout
#   apply    - buat patch CIP, apply --3way, triase konflik, commit
#   fixes    - (cip-fixes.sh) resolve konflik + fix error build via lineage-24.0
#   verify   - build test (basic / deep / none)
#   package  - kemas patch + laporan + petunjuk ke artifact (TANPA push/PR)
#   publish  - (legacy, tidak dipakai workflow) push + buka PR
#   run      - init -> detect -> apply -> verify -> package
#
# Env penting:
#   UPSTREAM_REPO  LineageOS/android_kernel_xiaomi_earth
#   BASE_BRANCH    lineage-23.2   REF_BRANCH lineage-24.0
#   TARGET         auto | 137 | cip137 | cip137-st21 | 4.19.325-cip137-st21
#   BUILD_MODE     none | basic | deep
#   KERNEL_DIR     ./kernel      WORK_DIR ./cip-work
#   Tidak ada token/secret yang diperlukan untuk alur artifact.
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

log()    { printf '\033[1;36m[CIP]\033[0m %s\n' "$*" >&2; }
warn()   { printf '\033[1;33m[CIP!]\033[0m %s\n' "$*" >&2; }
die()    { printf '\033[1;31m[CIPx]\033[0m %s\n' "$*" >&2; exit 1; }
status() { printf '%s\n' "$*"; }            # stdout, diparse CI

CMD="${1:-run}"
[[ $# -gt 0 ]] && shift

KERNEL_DIR="${KERNEL_DIR:-$PWD/kernel}"
WORK_DIR="${WORK_DIR:-$PWD/cip-work}"
UPSTREAM_REPO="${UPSTREAM_REPO:-LineageOS/android_kernel_xiaomi_earth}"
CARRIER_REPO="${CARRIER_REPO:-}"
CIP_GIT="${CIP_GIT:-https://git.kernel.org/pub/scm/linux/kernel/git/cip/linux-cip.git}"
BASE_BRANCH="${BASE_BRANCH:-lineage-23.2}"
REF_BRANCH="${REF_BRANCH:-lineage-24.0}"
TARGET="${TARGET:-auto}"
BUILD_MODE="${BUILD_MODE:-basic}"
AUTO_PR="${AUTO_PR:-true}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
BOT_TOKEN="${BOT_TOKEN:-${GH_TOKEN:-${GITHUB_TOKEN:-}}}"

# Diisi oleh detect; diekspor supaya subcommand berikutnya bisa baca.
CIP_CURRENT="${CIP_CURRENT:-}"  ST_CURRENT="${ST_CURRENT:-}"
CIP_REF="${CIP_REF:-}"          ST_REF="${ST_REF:-}"
CIP_TARGET="${CIP_TARGET:-}"    ST_TARGET="${ST_TARGET:-}"
FROM_TAG="${FROM_TAG:-}"        TO_TAG="${TO_TAG:-}"
BRANCH_NAME="${BRANCH_NAME:-}"
KVER_MAJOR="4" KVER_MINOR="19" KVER_SUB="325"

state_env() {
  mkdir -p "$WORK_DIR"
  {
    echo "CIP_CURRENT=${CIP_CURRENT}"
    echo "ST_CURRENT=${ST_CURRENT}"
    echo "CIP_REF=${CIP_REF}"
    echo "ST_REF=${ST_REF}"
    echo "CIP_TARGET=${CIP_TARGET}"
    echo "ST_TARGET=${ST_TARGET}"
    echo "FROM_TAG=${FROM_TAG}"
    echo "TO_TAG=${TO_TAG}"
    echo "BRANCH_NAME=${BRANCH_NAME}"
  } > "${WORK_DIR}/state.env"
}

load_state() {
  [[ -f "${WORK_DIR}/state.env" ]] || die "state.env tidak ada — jalankan 'detect' dulu"
  # shellcheck disable=SC1090
  source "${WORK_DIR}/state.env"
  mkdir -p "$KERNEL_DIR"
}

# result.env dipakai ulang oleh publish. Tulis ulang (bukan append) supaya
# tidak ada dua baris RESULT= yang saling menimpa.
set_result() {
  mkdir -p "$WORK_DIR"
  local value="$1" key line tmp="${WORK_DIR}/result.env.tmp"
  : > "$tmp"
  if [[ -f "${WORK_DIR}/result.env" ]]; then
    while IFS= read -r line; do
      [[ "$line" == RESULT=* ]] && continue
      [[ -z "$line" ]] && continue
      printf '%s\n' "$line" >> "$tmp"
    done < "${WORK_DIR}/result.env"
  fi
  printf 'RESULT=%s\n' "$value" >> "$tmp"
  mv "$tmp" "${WORK_DIR}/result.env"
  RESULT="$value"
  export RESULT
}

makefile_num() {
  awk -v k="$1" '$1 == k && $2 == "=" { print $3; exit }' "${KERNEL_DIR}/Makefile"
}

read_lv() {
  local file="$1" prefix="$2"
  tr -d '[:space:]' < "$KERNEL_DIR/$file" | sed "s/^${prefix}//"
}

# ------------------------------------------------------------------ init ----
cmd_init() {
  mkdir -p "$WORK_DIR"

  # Partial clone (--filter=blob:none) membuat sebagian blob hanya ada di
  # remote (promisor). Saat push, pack bisa kehilangan objek itu dan GitHub
  # menolak dengan "did not receive expected object / index-pack failed".
  # Karena itu semua fetch di sini SENGAJA tanpa --filter.
  if [[ -d "${KERNEL_DIR}/.git" ]] && \
     git -C "$KERNEL_DIR" config --get extensions.partialClone >/dev/null 2>&1; then
    warn "clone partial terdeteksi — di-clone ulang penuh sebelum lanjut"
    rm -rf "$KERNEL_DIR"
  fi

  if [[ ! -d "${KERNEL_DIR}/.git" ]]; then
    log "clone ${UPSTREAM_REPO} (branch ${BASE_BRANCH}) ..."
    git clone --depth=1 --no-filter --branch "$BASE_BRANCH" \
      "https://github.com/${UPSTREAM_REPO}.git" "$KERNEL_DIR"
  else
    log "memakai clone existing di ${KERNEL_DIR}"
  fi

  git -C "$KERNEL_DIR" config user.name  "cip-bot"
  git -C "$KERNEL_DIR" config user.email "cip-bot@users.noreply.github.com"
  git -C "$KERNEL_DIR" config pull.rebase false
  git -C "$KERNEL_DIR" config advice.detachedHead false

  log "fetch branch referensi ${REF_BRANCH} ..."
  git -C "$KERNEL_DIR" fetch --depth=1 --no-filter \
    origin "+refs/heads/${REF_BRANCH}:refs/remotes/origin/${REF_BRANCH}"

  if ! git -C "$KERNEL_DIR" remote get-url cip >/dev/null 2>&1; then
    git -C "$KERNEL_DIR" remote add cip "$CIP_GIT"
  fi
  log "init selesai"
}

# ---------------------------------------------------------------- detect ----
latest_cip_tag() {
  local sub="$1" prefix="v${KVER_MAJOR}.${KVER_MINOR}.${sub}-cip"
  git ls-remote --tags "$CIP_GIT" "refs/tags/${prefix}*" \
    | awk -F/ '{print $NF}' \
    | grep -E "^v${KVER_MAJOR}\.${KVER_MINOR}\.${sub}-cip[0-9]+$" \
    | sed -E "s/^${prefix}//" \
    | sort -n | tail -1
}

cmd_detect() {
  KVER_MAJOR="$(makefile_num VERSION)"
  KVER_MINOR="$(makefile_num PATCHLEVEL)"
  KVER_SUB="$(makefile_num SUBLEVEL)"
  CIP_CURRENT="$(read_lv localversion-cip '-cip')"
  ST_CURRENT="$(read_lv localversion-st '-st')"
  CIP_REF="$(git -C "$KERNEL_DIR" show "origin/${REF_BRANCH}:localversion-cip" | tr -d '[:space:]' | sed 's/^-cip//')"
  ST_REF="$(git -C "$KERNEL_DIR" show "origin/${REF_BRANCH}:localversion-st" | tr -d '[:space:]' | sed 's/^-st//')"

  local raw="${TARGET,,}" want_st="" sub="$KVER_SUB"
  if [[ "$raw" == "auto" || -z "$raw" ]]; then
    CIP_TARGET="$(latest_cip_tag "$sub")"
  elif [[ "$raw" =~ ^4\.19\.[0-9]+-cip([0-9]+)(-st([0-9]+))?$ ]]; then
    CIP_TARGET="${BASH_REMATCH[1]}"
    want_st="${BASH_REMATCH[3]:-}"
    sub="$(echo "$raw" | cut -d. -f3 | cut -d- -f1)"
  elif [[ "$raw" =~ ^cip([0-9]+)(-st([0-9]+))?$ ]]; then
    CIP_TARGET="${BASH_REMATCH[1]}"
    want_st="${BASH_REMATCH[3]:-}"
  elif [[ "$raw" =~ ^[0-9]+$ ]]; then
    CIP_TARGET="$raw"
  else
    die "format TARGET tidak dikenali: $TARGET"
  fi
  [[ -n "$CIP_TARGET" ]] || die "tidak ada tag CIP yang cocok untuk 4.19.${sub}"

  FROM_TAG="v${KVER_MAJOR}.${KVER_MINOR}.${sub}-cip${CIP_CURRENT}"
  TO_TAG="v${KVER_MAJOR}.${KVER_MINOR}.${sub}-cip${CIP_TARGET}"

  log "fetch tag ${FROM_TAG} dan ${TO_TAG} ..."
  git -C "$KERNEL_DIR" fetch --depth=1 --no-filter cip \
    "refs/tags/${FROM_TAG}:refs/tags/${FROM_TAG}" \
    "refs/tags/${TO_TAG}:refs/tags/${TO_TAG}"

  if [[ -n "$want_st" ]]; then
    ST_TARGET="$want_st"
  else
    ST_TARGET="$(git -C "$KERNEL_DIR" show "${TO_TAG}:localversion-st" | tr -d '[:space:]' | sed 's/^-st//')"
  fi

  BRANCH_NAME="cip/${CIP_TARGET}-st${ST_TARGET}-from-${CIP_CURRENT}-st${ST_CURRENT}-$(date -u +%Y%m%d)"
  state_env

  status "CIP_CURRENT=${CIP_CURRENT}"
  status "ST_CURRENT=${ST_CURRENT}"
  status "CIP_REF=${CIP_REF}"
  status "ST_REF=${ST_REF}"
  status "CIP_TARGET=${CIP_TARGET}"
  status "ST_TARGET=${ST_TARGET}"
  status "FROM_TAG=${FROM_TAG}"
  status "TO_TAG=${TO_TAG}"
  status "BRANCH_NAME=${BRANCH_NAME}"
}

# ----------------------------------------------------------------- apply ----
is_protected() {
  local f="$1"
  case "$f" in
    # Vendor / board specific: JANGAN auto-resolve.
    drivers/misc/mediatek/*|drivers/media/platform/mediatek/*|drivers/soc/mediatek/*|\
    drivers/gpu/drm/mediatek/*|drivers/net/wireless/mediatek/*|sound/soc/mediatek/*|\
    drivers/phy/mediatek/*|drivers/i2c/busses/i2c-mt65xx.c|\
    drivers/clocksource/mediatek*|drivers/irqchip/irq-mtk*|\
    arch/arm64/boot/dts/mediatek/*|arch/arm/boot/dts/mediatek/*|\
    vendor/*|*/OWNERS|arch/arm64/configs/*_defconfig|arch/arm/configs/*_defconfig)
      return 0 ;;
    *) return 1 ;;
  esac
}

write_report() {
  local report="${KERNEL_DIR}/docs/cip-upgrade-report.md"
  local conflicts_file="${KERNEL_DIR}/CONFLICTS.md"
  local -n _unresolved_ref="$1"
  local -n _resolved_ref="$2"
  local -n _skipped_ref="$3"

  mkdir -p "${KERNEL_DIR}/docs"
  {
    cat <<EOF
# Laporan upgrade CIP (dibuat otomatis)

- Waktu (UTC): $(date -u '+%Y-%m-%d %H:%M:%S')
- Upstream: \`${UPSTREAM_REPO}\`
- Branch: \`${BASE_BRANCH}\` (referensi konflik: \`${REF_BRANCH}\`)
- Versi kernel: \`${KVER_MAJOR}.${KVER_MINOR}.${KVER_SUB}\`
- Versi awal: \`cip${CIP_CURRENT}-st${ST_CURRENT}\`
- Versi di branch referensi: \`cip${CIP_REF}-st${ST_REF}\`
- Target: \`cip${CIP_TARGET}-st${ST_TARGET}\`
- Sumber patch: \`${FROM_TAG}\` → \`${TO_TAG}\` (CIP tree resmi kernel.org)
- Patch: \`${WORK_DIR}/${PATCH_NAME}\` ($(wc -l < "$WORK_DIR/$PATCH_NAME") baris)

## Status

| Item | Nilai |
|---|---|
| Apply | ${APPLY_STATUS} |
| File di patch | ${FILE_COUNT:-0} |
| Apply bersih | ${APPLIED_CLEAN:-0} |
| Auto-resolve aman | ${#_resolved_ref[@]} |
| Konflik perlu human review | ${#_unresolved_ref[@]} |
| File dilewati (tidak ada di tree vendor) | ${#_skipped_ref[@]} |
| Build test | ${BUILD_STATE:-belum dijalankan} |

## File generik yang di-resolve otomatis

EOF
    if (( ${#_resolved_ref[@]} == 0 )); then echo "_Tidak ada._"; else
      printf -- '- `%s`\n' "${_resolved_ref[@]}"
    fi
    cat <<EOF

## File yang perlu diselesaikan manual

EOF
    if (( ${#_unresolved_ref[@]} == 0 )); then
      echo "_Tidak ada. Branch siap di-build dan di-review._"
    else
      for f in "${_unresolved_ref[@]}"; do
        cat <<EOF
### \`${f}\`

**File ini di branch masih memakai versi \`ours\`** (kode vendor + backport Android 16
dipertahankan, patch CIP untuk file ini BELUM diterapkan). Jangan di-merge sebelum
hunk CIP-nya ditanam manual.

\`\`\`bash
# 1. Siapkan tiga versi (base CIP, hasil CIP, versi vendor kita)
git show ${FROM_TAG}:${f} > /tmp/base
git show ${TO_TAG}:${f} > /tmp/theirs
git show HEAD:${f} > /tmp/ours

# 2. Lihat PERSIS apa yang diubah CIP — ini yang harus ditanam
diff -u /tmp/base /tmp/theirs

# 3. Referensi Android 17 (panduan, BUKAN untuk di-copy mentah)
git show origin/${REF_BRANCH}:${f} > /tmp/ref

# 4. Coba gabungkan; kalau masih ada marker, edit manual
git merge-file -p /tmp/ours /tmp/base /tmp/theirs > /tmp/merged
cp /tmp/merged ${f}

git add -- ${f}
git commit -m "CIP: manual resolve ${f}"
\`\`\`

EOF
      done
    fi
    echo ""
    echo "## File yang dilewati (tidak ada di tree vendor)"
    echo ""
    echo "File-file ini ada di CIP tree tetapi sudah dihapus/direnamed oleh BSP MediaTek."
    echo "Sengaja TIDAK dihidupkan kembali supaya tidak merusak struktur vendor."
    echo ""
    if (( ${#_skipped_ref[@]} == 0 )); then echo "_Tidak ada._"; else
      printf -- '- `%s`\n' "${_skipped_ref[@]}"
    fi
    echo ""
    echo "## Catatan"
    echo ""
    echo "Patch diambil dari CIP tree resmi karena branch \`${REF_BRANCH}\`"
    echo "berhenti di \`cip${CIP_REF}-st${ST_REF}\`. Referensi \`${REF_BRANCH}\` dipakai"
    echo "hanya sebagai panduan resolusi konflik driver MediaTek."
  } > "$report"

  if (( ${#_unresolved_ref[@]} > 0 )); then
    {
      echo "# KONFLIK BELUM SELESAI"
      echo ""
      echo "Branch \`${BRANCH_NAME}\` punya ${#_unresolved_ref[@]} file yang konflik."
      echo "File tersebut **sengaja dibiarkan memakai versi \`ours\`** (vendor aman, tapi"
      echo "patch CIP untuk file itu belum masuk). Jangan di-merge sebelum ditanam manual."
      echo "Lihat \`docs/cip-upgrade-report.md\` untuk diff + perintah per file."
      echo ""
      printf -- '- [ ] `%s`\n' "${_unresolved_ref[@]}"
    } > "$conflicts_file"
  else
    rm -f "$conflicts_file"
  fi
}

cmd_apply() {
  load_state
  cd "$KERNEL_DIR"

  git checkout -B "$BRANCH_NAME" >/dev/null 2>&1 || git checkout -b "$BRANCH_NAME" >/dev/null 2>&1

  PATCH_NAME="cip-${FROM_TAG}-to-${TO_TAG}.patch"
  git diff --binary --full-index "$FROM_TAG" "$TO_TAG" > "${WORK_DIR}/${PATCH_NAME}"
  mkdir -p "${WORK_DIR}/perfile" "${WORK_DIR}/hooks"
  log "patch dibuat: ${WORK_DIR}/${PATCH_NAME} ($(wc -l < "${WORK_DIR}/${PATCH_NAME}") baris)"

  # PENTING: jangan apply satu patch besar. git apply bersifat atomik —
  # satu file yang tidak ada di tree vendor (mis. mm/kasan/kasan_init.c
  # yang dihapus BSP) akan membatalkan SELURUH patch. Kita apply per file.
  local f pf base_hash ours_hash theirs_hash applied=0 auto=0 skipped=0
  declare -a UNRESOLVED=() RESOLVED_AUTO=() SKIPPED_FILES=()

  mapfile -t FILES < <(git diff --name-only "$FROM_TAG" "$TO_TAG" | sort -u)
  FILE_COUNT="${#FILES[@]}"
  log "jumlah file dalam patch: ${FILE_COUNT}"

  for f in "${FILES[@]}"; do
    pf="${WORK_DIR}/perfile/$(printf '%s' "$f" | sha256sum | cut -c1-16).patch"
    git diff --binary --full-index "$FROM_TAG" "$TO_TAG" -- "$f" > "$pf"
    [[ -s "$pf" ]] || continue

    # File tidak ada di tree vendor -> jangan dihidupkan kembali.
    if ! git cat-file -e "HEAD:${f}" 2>/dev/null; then
      SKIPPED_FILES+=("$f")
      skipped=$((skipped + 1))
      continue
    fi

    if git apply --3way --whitespace=nowarn "$pf" >/dev/null 2>&1; then
      applied=$((applied + 1))
      continue
    fi

    # Konflik. Amankan hash ketiga stage SEBELUM mengubah apa pun.
    base_hash="$(git show ":1:${f}" 2>/dev/null | git hash-object --stdin || echo NONE)"
    ours_hash="$(git show ":2:${f}" 2>/dev/null | git hash-object --stdin || echo NONE)"
    theirs_hash="$(git show ":3:${f}" 2>/dev/null | git hash-object --stdin || echo NONE)"

    if [[ "$base_hash" == "$ours_hash" ]]; then
      # Kita tidak mengubah file ini → patch CIP aman diambil utuh.
      if git checkout --theirs -- "$f" >/dev/null 2>&1 && git add -- "$f"; then
        RESOLVED_AUTO+=("$f"); auto=$((auto + 1)); continue
      fi
    fi
    if [[ "$base_hash" == "$theirs_hash" ]]; then
      # Patch CIP tidak mengubah isi file → versi vendor yang menang.
      if git checkout --ours -- "$f" >/dev/null 2>&1 && git add -- "$f"; then
        RESOLVED_AUTO+=("$f"); auto=$((auto + 1)); continue
      fi
    fi

    # Konflik nyata. Pertahankan versi ours supaya branch tetap buildable;
    # hunk CIP yang belum masuk disimpan dan dicantumkan di laporan.
    warn "konflik perlu human: ${f}"
    UNRESOLVED+=("$f")
    git diff "$FROM_TAG" "$TO_TAG" -- "$f" \
      > "${WORK_DIR}/hooks/$(printf '%s' "$f" | tr '/' '_').patch" 2>/dev/null || true
    git show ":2:${f}" > "$f" 2>/dev/null || git checkout --ours -- "$f" >/dev/null 2>&1 || true
    git add -- "$f" >/dev/null 2>&1 || true
  done

  # Pastikan suffix versi persis sesuai target.
  printf -- '-cip%s\n' "$CIP_TARGET" > localversion-cip
  printf -- '-st%s\n'  "$ST_TARGET"  > localversion-st

  APPLY_STATUS="per-file"
  APPLIED_CLEAN="$applied"
  CONFLICT_COUNT=$(( ${#UNRESOLVED[@]} + ${#RESOLVED_AUTO[@]} ))
  write_report UNRESOLVED RESOLVED_AUTO SKIPPED_FILES

  git add -A
  if git diff --cached --quiet; then
    HAS_CHANGES=false
    RESULT="up-to-date"
    warn "tidak ada perubahan — sudah di versi target"
  else
    HAS_CHANGES=true
    git commit -q \
      -m "CIP: ${FROM_TAG} -> ${TO_TAG} (automated)" \
      -m "Current: cip${CIP_CURRENT}-st${ST_CURRENT}; target: cip${CIP_TARGET}-st${ST_TARGET}
Source: ${CIP_GIT}
Conflict reference: ${UPSTREAM_REPO}@${REF_BRANCH}
Applied: ${applied} clean, ${auto} auto-resolved, ${#UNRESOLVED[@]} need-human, ${skipped} skipped
Generated by scripts/cip-upgrade.sh"
    if (( ${#UNRESOLVED[@]} > 0 )); then
      RESULT="needs-human"
    else
      RESULT="ready"
    fi
  fi

  echo "HAS_CHANGES=${HAS_CHANGES}" > "${WORK_DIR}/result.env"
  set_result "$RESULT"

  status "APPLY_STATUS=${APPLY_STATUS}"
  status "FILE_COUNT=${FILE_COUNT}"
  status "APPLIED_CLEAN=${applied}"
  status "CONFLICT_COUNT=${CONFLICT_COUNT}"
  status "UNRESOLVED_COUNT=${#UNRESOLVED[@]}"
  status "SKIPPED_COUNT=${skipped}"
  status "HAS_CHANGES=${HAS_CHANGES}"
  status "RESULT=${RESULT}"
  export HAS_CHANGES RESULT
}

# ---------------------------------------------------------------- verify ----
cmd_verify() {
  load_state
  if [[ -f "${WORK_DIR}/result.env" ]]; then
    # shellcheck disable=SC1090
    source "${WORK_DIR}/result.env"
  fi
  cd "$KERNEL_DIR"
  local logfile="${WORK_DIR}/build.log" rc=0
  : > "$logfile"

  if [[ "$BUILD_MODE" == "none" ]]; then
    BUILD_STATE="skipped"
    if [[ -f docs/cip-upgrade-report.md ]]; then
      sed -i "s#| Build test | belum dijalankan |#| Build test | skipped |#" \
        docs/cip-upgrade-report.md || true
      git add docs/cip-upgrade-report.md
      git commit -q --amend --no-edit || true
    fi
    log "build test dilewati"
    return 0
  fi

  local outdir="${WORK_DIR}/out"
  local cc="${CROSS_COMPILE}gcc"
  mkdir -p "$outdir"

  # BUG lama: defconfig/prepare dipanggil tanpa CROSS_COMPILE sehingga
  # arch/arm64/Makefile menyuntik -mlittle-endian ke host gcc dan build gagal
  # dengan "gcc: error: unrecognized command-line option '-mlittle-endian'".
  if ! command -v "$cc" >/dev/null 2>&1; then
    rc=127
    warn "${cc} tidak ditemukan — pasang gcc-aarch64-linux-gnu atau set CROSS_COMPILE"
    printf 'ERROR: %s tidak ditemukan di PATH\n' "$cc" >> "$logfile"
  fi

  if (( rc == 0 )); then
    log "generate defconfig ${DEFCONFIG:-earth_defconfig} ..."
    make ARCH=arm64 O="$outdir" CROSS_COMPILE="$CROSS_COMPILE" \
      "${DEFCONFIG:-earth_defconfig}" >> "$logfile" 2>&1 || rc=$?
  fi
  if (( rc == 0 )); then
    log "make prepare (basic sanity) ..."
    make -j"$(nproc)" ARCH=arm64 O="$outdir" CROSS_COMPILE="$CROSS_COMPILE" \
      olddefconfig prepare >> "$logfile" 2>&1 || rc=$?
  fi
  if [[ "$BUILD_MODE" == "deep" ]] && (( rc == 0 )); then
    log "build Image.gz (deep) ..."
    make -j"$(nproc)" ARCH=arm64 O="$outdir" CROSS_COMPILE="$CROSS_COMPILE" \
      Image.gz >> "$logfile" 2>&1 || rc=$?
  fi

  if (( rc == 0 )); then
    BUILD_STATE="passed (${BUILD_MODE})"
    log "build test LULUS"
  else
    BUILD_STATE="FAILED (${BUILD_MODE}, rc=${rc}) — lihat ${logfile}"
    warn "build test GAGAL; 100 baris terakhir:"
    tail -n 100 "$logfile" >&2 || true
    if [[ "${RESULT:-}" == "needs-human" ]]; then
      set_result "needs-human+build-failed"
    else
      set_result "build-failed"
    fi
    status "RESULT=${RESULT}"
  fi
  # Tulis hasil build ke laporan yang sudah ikut ter-commit, lalu amend.
  if [[ -f docs/cip-upgrade-report.md ]]; then
    sed -i "s#| Build test | belum dijalankan |#| Build test | ${BUILD_STATE} |#" \
      docs/cip-upgrade-report.md || true
    git add docs/cip-upgrade-report.md
    git commit -q --amend --no-edit || true
  fi

  status "BUILD_STATUS=${rc}"
  export BUILD_STATE
}

# --------------------------------------------------------------- publish ----
# LEGACY / tidak dipakai workflow. Disimpan hanya kalau Anda ingin mencoba push
# manual dari lokal dengan repo carrier sendiri. Mode resmi adalah `package`.
cmd_publish() {
  warn "subcommand 'publish' adalah legacy — workflow memakai 'package' (artefak manual)"
  load_state
  if [[ -f "${WORK_DIR}/result.env" ]]; then
    # shellcheck disable=SC1090
    source "${WORK_DIR}/result.env"
  fi
  cd "$KERNEL_DIR"

  # Pemakaian lokal: isi CARRIER_REPO dan BOT_TOKEN sendiri bila ingin mencoba.
  # Workflow tidak memanggil fungsi ini lagi.
  [[ -n "$CARRIER_REPO" ]] || CARRIER_REPO="${GITHUB_REPOSITORY:-}"
  [[ -n "$BOT_TOKEN" ]] || BOT_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"

  if [[ -z "$CARRIER_REPO" || "$CARRIER_REPO" != */* ]]; then
    status "PUSH_STATUS=skipped"
    status "PR_STATUS=link-only"
    status "PR_URL=https://github.com/${UPSTREAM_REPO}/compare/${BASE_BRANCH}...${BRANCH_NAME}"
    status "RESULT=${RESULT:-branch-only}"
    warn "CARRIER_REPO tidak ada — branch tidak di-push. PR_URL di atas tetap bisa dibuka jika branch tersedia."
    return 0
  fi

  if ! git remote get-url carrier >/dev/null 2>&1; then
    git remote add carrier "https://github.com/${CARRIER_REPO}.git"
  fi

  # Askpass: token tidak pernah masuk ke .git/config maupun log.
  cat > "${WORK_DIR}/askpass.sh" <<'ASKPASS'
#!/bin/sh
printf '%s\n' "${BOT_TOKEN:-}"
ASKPASS
  chmod +x "${WORK_DIR}/askpass.sh"

  local push_rc=0
  log "push ${BRANCH_NAME} -> ${CARRIER_REPO} ..."
  GIT_ASKPASS="${WORK_DIR}/askpass.sh" GIT_TERMINAL_PROMPT=0 \
    git push --force carrier "HEAD:refs/heads/${BRANCH_NAME}" || push_rc=$?

  if (( push_rc != 0 )); then
    status "PUSH_STATUS=failed (rc=${push_rc})"
    status "PR_STATUS=skipped"
    status "BRANCH_NAME=${BRANCH_NAME}"
    set_result "publish-failed"
    status "RESULT=${RESULT}"
    die "git push gagal (rc=${push_rc}). Mode resmi tidak memakai push — gunakan 'bash scripts/cip-upgrade.sh package' lalu upload artefaknya."
  fi
  status "PUSH_STATUS=pushed"

  PR_URL=""
  if [[ "$AUTO_PR" == "true" ]]; then
    local owner="${CARRIER_REPO%%/*}" head
    if [[ "$CARRIER_REPO" == "$UPSTREAM_REPO" ]]; then
      head="$BRANCH_NAME"
    else
      head="${owner}:${BRANCH_NAME}"
    fi

    if command -v gh >/dev/null 2>&1; then
      PR_URL="$(GH_TOKEN="$BOT_TOKEN" gh pr list --repo "$UPSTREAM_REPO" \
        --head "$head" --state open --json url -q '.[0].url' 2>/dev/null || true)"
    fi

    if [[ -z "$PR_URL" ]]; then
      {
        echo "## CIP ${FROM_TAG} -> ${TO_TAG}"
        echo ""
        echo "Target: \`cip${CIP_TARGET}-st${ST_TARGET}\` (dari \`cip${CIP_CURRENT}-st${ST_CURRENT}\`)."
        echo "Branch referensi \`${REF_BRANCH}\` dipakai untuk panduan konflik MediaTek."
        echo ""
        if [[ -f CONFLICTS.md ]]; then
          echo "> ⚠️ Masih ada konflik. **Jangan di-merge** sebelum `CONFLICTS.md` selesai."
          echo ""
        fi
        echo "### Laporan lengkap"
        echo ""
        cat docs/cip-upgrade-report.md
      } > "${WORK_DIR}/pr-body.md"

      local title="[CIP] Upgrade 4.19.325-cip${CIP_CURRENT}-st${ST_CURRENT} -> cip${CIP_TARGET}-st${ST_TARGET}"
      if command -v gh >/dev/null 2>&1; then
        if PR_URL="$(GH_TOKEN="$BOT_TOKEN" gh pr create --repo "$UPSTREAM_REPO" \
            --base "$BASE_BRANCH" --head "$head" \
            --title "$title" --body-file "${WORK_DIR}/pr-body.md" 2>"${WORK_DIR}/pr.err")"; then
          log "PR dibuat: ${PR_URL}"
        else
          warn "gh pr create gagal, coba REST API ..."
          cat "${WORK_DIR}/pr.err" >&2 || true
          PR_URL="$(GH_TOKEN="$BOT_TOKEN" gh api -X POST "repos/${UPSTREAM_REPO}/pulls" \
            -f title="$title" -f head="$head" -f base="$BASE_BRANCH" \
            -F body=@"${WORK_DIR}/pr-body.md" -q '.html_url' 2>"${WORK_DIR}/pr-api.err" || true)"
        fi
      else
        # Fallback tanpa gh: langsung REST via curl.
        PR_URL="$(jq -n --arg t "$title" --arg h "$head" --arg b "$BASE_BRANCH" \
          --rawfile body "${WORK_DIR}/pr-body.md" \
          '{title:$t,head:$h,base:$b,body:$body}' > "${WORK_DIR}/pr.json" && \
          curl -sS -H "Authorization: Bearer ${BOT_TOKEN}" \
            -H 'Accept: application/vnd.github+json' \
            "https://api.github.com/repos/${UPSTREAM_REPO}/pulls" \
            --data-binary @"${WORK_DIR}/pr.json" | jq -r '.html_url // empty' 2>/dev/null || true)"
      fi
    else
      log "PR sudah ada: ${PR_URL}"
    fi

    if [[ -z "$PR_URL" ]]; then
      # GITHUB_TOKEN bawaan hanya berlaku untuk repo tempat workflow jalan,
      # jadi tidak bisa membuat PR di repo upstream. Fallback: link compare
      # siap klik — pengguna tidak perlu PAT / variable apa pun.
      local compare_head="$BRANCH_NAME"
      [[ "$CARRIER_REPO" == "$UPSTREAM_REPO" ]] || compare_head="${owner}:${BRANCH_NAME}"
      PR_URL="https://github.com/${UPSTREAM_REPO}/compare/${BASE_BRANCH}...${compare_head}"
      status "PR_STATUS=link-only — klik URL di bawah untuk membuat PR (tanpa token)"
      warn "Token bawaan tidak bisa membuat PR lintas-repo. Branch sudah ter-push; silakan klik PR_URL."
    else
      status "PR_STATUS=created"
    fi
  else
    status "PR_STATUS=skipped (AUTO_PR != true)"
  fi

  status "BRANCH_NAME=${BRANCH_NAME}"
  status "PR_URL=${PR_URL:-tidak-dibuat}"
  status "RESULT=${RESULT:-pushed}"
}

# --------------------------------------------------------------- package ----
# Tidak push, tidak PR, tidak butuh token. Semua hasil dikumpulkan jadi file
# yang bisa di-download dari GitHub Actions artifact lalu di-upload manual.
cmd_package() {
  load_state
  if [[ -f "${WORK_DIR}/result.env" ]]; then
    # shellcheck disable=SC1090
    source "${WORK_DIR}/result.env"
  fi
  cd "$KERNEL_DIR"

  local dest="${WORK_DIR}/manual-upload"
  mkdir -p "$dest"
  find "$dest" -maxdepth 1 -type f -delete 2>/dev/null || true
  mkdir -p "$dest/hooks"
  find "$dest/hooks" -maxdepth 1 -type f -delete 2>/dev/null || true

  local main_patch="cip-${FROM_TAG}-to-${TO_TAG}.patch"
  # Generasi ulang supaya patch ikut memasukkan hasil cip-fixes.sh.
  git diff --binary --full-index HEAD^ HEAD > "${WORK_DIR}/${main_patch}"
  cp "${WORK_DIR}/${main_patch}" "$dest/"
  for f in "${WORK_DIR}"/*.log "${WORK_DIR}"/*.env; do
    [[ -f "$f" ]] && cp "$f" "$dest/" || true
  done
  for f in "${WORK_DIR}"/hooks/*.patch; do
    [[ -f "$f" ]] && cp "$f" "$dest/hooks/" || true
  done
  [[ -f docs/cip-upgrade-report.md ]] && cp docs/cip-upgrade-report.md "$dest/" || true
  [[ -f CONFLICTS.md ]] && cp CONFLICTS.md "$dest/" || true

  # Patch final yang siap dipakai di clone bersih (self-contained, tidak
  # bergantung pada objek git lokal yang hilang).
  git format-patch -1 --stdout HEAD > "$dest/0001-cip-upgrade.patch" 2>/dev/null || true
  git diff --binary --full-index HEAD^ HEAD > "$dest/cip-upgrade-full.patch" 2>/dev/null || true

  cat > "$dest/CARA_UPLOAD.md" <<EOF
# Cara upload manual (tanpa bot, tanpa token)

1. Download artifact **cip-upgrade-manual** lalu ekstrak.
2. Di komputer Anda:
   \`\`\`bash
   git clone --branch ${BASE_BRANCH} \\
     https://github.com/${UPSTREAM_REPO}.git earth-cip
   cd earth-cip
   git am ../0001-cip-upgrade.patch
   # kalau git am gagal, pakai: git apply ../cip-upgrade-full.patch
   \`\`\`
3. Branch hasil: \`${BRANCH_NAME}\`
   \`\`\`bash
   git checkout -b ${BRANCH_NAME}
   git push origin HEAD:${BRANCH_NAME}
   \`\`\`
4. Buka PR manual:
   https://github.com/${UPSTREAM_REPO}/compare/${BASE_BRANCH}...<USER>:${BRANCH_NAME}

Catatan: \`CONFLICTS.md\` berisi file yang sengaja dibiarkan memakai versi ours.
Selesaikan dulu sebelum PR di-merge. Detail ada di \`docs/cip-upgrade-report.md\`.
EOF

  status "PACKAGE_READY=${dest}"
  status "RESULT=${RESULT:-pushed}"
}

case "$CMD" in
  init)    cmd_init "$@" ;;
  detect)  cmd_detect "$@" ;;
  apply)   cmd_apply "$@" ;;
  verify)  cmd_verify "$@" ;;
  publish) cmd_publish "$@" ;;
  package) cmd_package "$@" ;;
  run)
    cmd_init
    cmd_detect
    # detect mencetak KEY=VALUE; subcommand berikut baca state.env
    cmd_apply
    bash "$(dirname "$0")/cip-fixes.sh"
    cmd_verify
    cmd_package
    ;;
  *)
    die "subcommand tidak dikenali: $CMD (pilih: init|detect|apply|verify|publish|package|run)"
    ;;
esac
