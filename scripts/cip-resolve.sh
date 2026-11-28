#!/usr/bin/env bash
# =============================================================================
# cip-resolve.sh — Pembantu resolusi konflik CIP (MediaTek 4.19 / earth)
#
# Dua mode:
#   1) Saat index masih punya stage konflik (git apply --3way / cherry-pick)
#   2) Setelah cip-upgrade.sh commit (versi ours dipertahankan) — membaca
#      FROM_TAG/TO_TAG dari cip-work/state.env atau env var.
#
#   bash scripts/cip-resolve.sh list
#   bash scripts/cip-resolve.sh show ours   kernel/sched/core.c
#   bash scripts/cip-resolve.sh show theirs kernel/sched/core.c
#   bash scripts/cip-resolve.sh show base   kernel/sched/core.c
#   bash scripts/cip-resolve.sh show ref    kernel/sched/core.c
#   bash scripts/cip-resolve.sh suggest     kernel/sched/core.c > /tmp/fixed.c
#   bash scripts/cip-resolve.sh take merged kernel/sched/core.c
#   bash scripts/cip-resolve.sh continue
# =============================================================================

set -Eeuo pipefail

KERNEL_DIR="${KERNEL_DIR:-$PWD/kernel}"
WORK_DIR="${WORK_DIR:-$PWD/cip-work}"
REF_BRANCH="${REF_BRANCH:-lineage-24.0}"
CMD="${1:-list}"
[[ $# -gt 0 ]] && shift

[[ -f "${WORK_DIR}/state.env" ]] && source "${WORK_DIR}/state.env"
FROM_TAG="${FROM_TAG:-v4.19.325-cip124}"
TO_TAG="${TO_TAG:-v4.19.325-cip137}"

cd "$KERNEL_DIR"

log() { printf '[resolve] %s\n' "$*" >&2; }
die() { printf '[resolve] ERROR: %s\n' "$*" >&2; exit 1; }

unmerged() { git diff --name-only --diff-filter=U | sort -u; }

# Daftar file perlu-human: dari index bila masih konflik, otherwise CONFLICTS.md.
pending_files() {
  local u
  u="$(unmerged)"
  if [[ -n "$u" ]]; then
    printf '%s\n' "$u"
  elif [[ -f CONFLICTS.md ]]; then
    sed -n 's/^- \[ \] `\([^`]*\)`.*/\1/p' CONFLICTS.md
  fi
}

stage_or_tag() {
  local stage="$1" file="$2"
  case "$stage" in
    ours)
      if git cat-file -e ":2:${file}" 2>/dev/null; then git show ":2:${file}"; else git show "HEAD:${file}"; fi ;;
    theirs)
      if git cat-file -e ":3:${file}" 2>/dev/null; then git show ":3:${file}"; else git show "${TO_TAG}:${file}"; fi ;;
    base)
      if git cat-file -e ":1:${file}" 2>/dev/null; then git show ":1:${file}"; else git show "${FROM_TAG}:${file}"; fi ;;
    ref) git show "origin/${REF_BRANCH}:${file}" ;;
    *) die "stage tidak dikenali: $stage (ours|theirs|base|ref)" ;;
  esac
}

cmd_list() {
  echo "=== File perlu resolusi manual ==="
  local n=0 f kind
  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    n=$((n + 1))
    kind="generic"
    case "$f" in
      drivers/misc/mediatek/*|drivers/media/platform/mediatek/*|drivers/soc/mediatek/*|\
      drivers/gpu/drm/mediatek/*|drivers/net/wireless/mediatek/*|sound/soc/mediatek/*|\
      arch/arm64/boot/dts/mediatek/*|vendor/*) kind="VENDOR/MEDIATEK — manual" ;;
    esac
    printf '%3d. %-62s  [%s]\n' "$n" "$f" "$kind"
  done < <(pending_files)
  (( n > 0 )) || echo "(tidak ada)"
  echo ""
  echo "Diff CIP yang belum masuk: cip-work/hooks/<path dengan '/' jadi '_'>.patch"
}

cmd_show() { stage_or_tag "$1" "$2"; }

cmd_suggest() {
  local file="$1" tmp
  [[ -n "$file" ]] || die "butuh path file"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  # 3-way: ours sebagai current, base CIP sebagai ancestor, theirs CIP sebagai other.
  stage_or_tag ours   "$file" > "${tmp}/ours"   2>/dev/null || : > "${tmp}/ours"
  stage_or_tag base   "$file" > "${tmp}/base"   2>/dev/null || : > "${tmp}/base"
  stage_or_tag theirs "$file" > "${tmp}/theirs" 2>/dev/null || : > "${tmp}/theirs"

  set +e
  git merge-file -p "${tmp}/ours" "${tmp}/base" "${tmp}/theirs" > "${tmp}/merged"
  local rc=$?
  set -e
  (( rc == 0 )) || log "merge-file masih punya ${rc} konflik — edit manual hasilnya"
  cat "${tmp}/merged"
}

warn_ref() {
  printf '[resolve] ⚠️  %s diambil dari branch referensi Android 17.\n' "$1" >&2
  printf '[resolve]     WAJIB build ulang modul terdampak sebelum merge PR.\n' >&2
}

cmd_take() {
  local stage="$1" file="$2"
  [[ -n "$stage" && -n "$file" ]] || die "pakai: take <ours|theirs|base|ref|merged> <file>"
  case "$stage" in
    ours|theirs|base|ref) stage_or_tag "$stage" "$file" > "$file" ;;
    merged) cmd_suggest "$file" > "$file" ;;
    *) die "stage tidak dikenali: $stage" ;;
  esac
  [[ "$stage" == "ref" ]] && warn_ref "$file"
  git add -- "$file"
  log "resolved: $file (diambil dari $stage)"
}

cmd_continue() {
  if [[ -n "$(unmerged)" ]]; then
    die "masih ada file konflik: $(unmerged | tr '\n' ' ')"
  fi
  git add -A
  if git rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null; then
    git cherry-pick --continue --no-edit
  elif git diff --cached --quiet; then
    log "tidak ada perubahan untuk di-commit"
  else
    git commit -m "CIP: resolve manual conflicts" -m "Tags: ${FROM_TAG} -> ${TO_TAG}" --no-edit
    log "commit resolusi dibuat"
  fi
  # Tandai checkbox CONFLICTS.md bila ada.
  if [[ -f CONFLICTS.md ]]; then
    sed -i 's/^- \[ \]/- [x]/' CONFLICTS.md
    git add CONFLICTS.md
    git commit -m "CIP: tandai konflik selesai" --no-edit 2>/dev/null || true
  fi
}

cmd_abort() {
  if git rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null; then
    git cherry-pick --abort; log "cherry-pick dibatalkan"
  else
    git merge --abort 2>/dev/null || git reset --hard HEAD
    log "reset dilakukan"
  fi
}

case "$CMD" in
  list)     cmd_list "$@" ;;
  show)     cmd_show "$@" ;;
  suggest)  cmd_suggest "$@" ;;
  take)     cmd_take "$@" ;;
  continue) cmd_continue "$@" ;;
  abort)    cmd_abort "$@" ;;
  *) die "subcommand tidak dikenali: $CMD" ;;
esac
