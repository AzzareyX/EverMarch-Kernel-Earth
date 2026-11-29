#!/usr/bin/env bash
# Auto-merge CIP 4.19 ke tree earth + auto-fix konservatif.
#
# Pemakaian:
#   bash scripts/auto-merge-cip.sh <cip_ref> <st_ref> [report_dir] [log_dir] [ref_ref]
#
# Contoh:
#   bash ../scripts/auto-merge-cip.sh 'cip-target^{}' 'st-target^{}' \
#     ../diagnosis ../logs origin/lineage-24.0
#
# `ref_ref` adalah kernel referensi (lineage-24.0 / cip136 st20). Dipakai untuk
# menyelesaikan konflik yang tidak tertangani aturan konservatif.
#
# Keluar 0  -> semua konflik berhasil di-auto-fix dan merge di-commit.
# Keluar 1  -> ada konflik yang TIDAK bisa di-auto-fix. Detail ditulis ke
#              diagnosis/perlu-fix-manual.log (kata kunci: "perlu fix manual").
#              File masih berada dalam keadaan unmerged supaya mudah diperbaiki.
set -uo pipefail

CIP_REF="${1:?usage: auto-merge-cip.sh CIP_REF ST_REF [REPORT_DIR] [LOG_DIR]}"
ST_REF="${2:?usage: auto-merge-cip.sh CIP_REF ST_REF [REPORT_DIR] [LOG_DIR]}"
REPORT_DIR="${3:-diagnosis}"
LOG_DIR="${4:-logs}"
REFERENCE_REF="${5:-${REFERENCE_REF:-origin/lineage-24.0}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mkdir -p "$REPORT_DIR/manual" "$REPORT_DIR/reference" "$LOG_DIR"
: > "$REPORT_DIR/auto-fixed.txt"
: > "$REPORT_DIR/reference-resolved.txt"
: > "$REPORT_DIR/perlu-fix-manual.log"
: > "$REPORT_DIR/merge-report.txt"
: > "$LOG_DIR/merge-summary.txt"
: > "$LOG_DIR/resolve-reference.err"

say() {
  printf '%s\n' "$*" | tee -a "$LOG_DIR/merge-summary.txt"
}

say "=== auto-merge CIP 4.19 (earth) ==="
say "CIP ref : $CIP_REF ($(git rev-parse "$CIP_REF" 2>/dev/null || echo '?'))"
say "ST ref  : $ST_REF ($(git rev-parse "$ST_REF" 2>/dev/null || echo '?'))"
say "REF     : $REFERENCE_REF ($(git rev-parse "$REFERENCE_REF" 2>/dev/null || echo '?'))"
say "HEAD    : $(git rev-parse HEAD)"

{
  echo "Sebelum merge:"
  echo -n "localversion-cip = "; cat localversion-cip 2>/dev/null || echo '(tidak ada)'
  echo -n "localversion-st  = "; cat localversion-st 2>/dev/null || echo '(tidak ada)'
} > "$REPORT_DIR/version-before.txt"

# Pastikan st_tag benar-benar sudah masuk ke cip_tag. Kalau tidak, kita tetap
# merge keduanya (cip dulu, lalu st) supaya tidak ada backport yang terlewat.
ST_IS_ANCESTOR=0
if git merge-base --is-ancestor "$ST_REF" "$CIP_REF" 2>/dev/null; then
  ST_IS_ANCESTOR=1
  say "Validasi: $ST_REF sudah merupakan ancestor dari $CIP_REF (aman)."
else
  say "PERINGATAN: $ST_REF belum masuk ke $CIP_REF; ST akan di-merge setelah CIP."
fi

AUTO_FIXED=0
REFERENCE_FIXED=0
MANUAL=0
FORCED=0

say "Menjalankan: git merge --no-commit --no-ff -X patience $CIP_REF"
git merge --no-commit --no-ff -X patience "$CIP_REF" \
  > "$LOG_DIR/merge-git.txt" 2>&1
MERGE_RC=$?
tail -n 40 "$LOG_DIR/merge-git.txt" | tee -a "$LOG_DIR/merge-summary.txt" >/dev/null

if [ "$MERGE_RC" -ne 0 ]; then
  MAPFILE_CONFLICTS=$(git diff --name-only --diff-filter=U || true)
  if [ -z "$MAPFILE_CONFLICTS" ]; then
    say "GAGAL: merge gagal tanpa konflik yang tercatat. Lihat logs/merge-git.txt."
    exit 1
  fi

  say "Konflik ditemukan: $(printf '%s\n' "$MAPFILE_CONFLICTS" | wc -l) file."
  printf '%s\n' "$MAPFILE_CONFLICTS" > "$REPORT_DIR/unmerged.txt"

  AUTO_FIXED=0
  REFERENCE_FIXED=0
  MANUAL=0
  FORCED=0

  while IFS= read -r path; do
    [ -z "$path" ] && continue
    RESOLVED=0

    # Tahap 1: resolver konservatif (hanya blok yang jelas aman).
    if RULE="$(python3 "$SCRIPT_DIR/resolve-conflict.py" "$path" 2>"$LOG_DIR/resolve.err")"; then
      git add -- "$path"
      AUTO_FIXED=$((AUTO_FIXED + 1))
      RESOLVED=1
      printf '%s :: %s\n' "$path" "$RULE" >> "$REPORT_DIR/auto-fixed.txt"
      say "AUTO-FIX  : $path  [$RULE]"
    fi

    # Tahap 2: konflik logika diselesaikan memakai kernel referensi
    # lineage-24.0 (cip136/st20). Hanya baris di antara anchor konflik yang
    # diambil; bagian lain file tidak disentuh.
    if [ "$RESOLVED" -eq 0 ]; then
      REF_FILE="$REPORT_DIR/reference/$path"
      mkdir -p "$(dirname "$REF_FILE")"
      if git show "${REFERENCE_REF}:${path}" > "$REF_FILE" 2>>"$LOG_DIR/resolve-reference.err"; then
        if RULE="$(python3 "$SCRIPT_DIR/resolve-with-reference.py" \
             "$path" "$REF_FILE" 2>>"$LOG_DIR/resolve-reference.err")"; then
          git add -- "$path"
          REFERENCE_FIXED=$((REFERENCE_FIXED + 1))
          RESOLVED=1
          printf '%s :: %s\n' "$path" "$RULE" >> "$REPORT_DIR/auto-fixed.txt"
          printf '%s :: %s\n' "$path" "$RULE" >> "$REPORT_DIR/reference-resolved.txt"
          say "AUTO-FIX (ref ${REFERENCE_REF}): $path  [$RULE]"
        else
          say "Resolver referensi gagal untuk $path; tetap perlu fix manual."
        fi
      else
        say "Tidak ada file ${REFERENCE_REF}:${path}; tetap perlu fix manual."
      fi
    fi

    if [ "$RESOLVED" -eq 0 ]; then
      MANUAL=$((MANUAL + 1))
      say "PERLU FIX MANUAL: $path"

      mkdir -p "$REPORT_DIR/manual/$(dirname "$path")"
      cp -f "$path" "$REPORT_DIR/manual/$path" 2>/dev/null || true

      {
        echo "============================================================"
        echo "PERLU FIX MANUAL: $path"
        echo "Alasan: resolver konservatif DAN resolver referensi ($REFERENCE_REF)"
        echo "tidak bisa menyelesaikan blok konflik ini dengan aman."
        echo "Salinan file dengan marker konflik: diagnosis/manual/$path"
        echo "Salinan referensi: diagnosis/reference/$path"
        echo "--- blok konflik ---"
        awk '/^<<<<<<</,/^>>>>>>>/' "$path" || true
        echo "--- diff 3-way (git diff --cc) ---"
        git diff --cc -- "$path" || true
        echo
      } >> "$REPORT_DIR/perlu-fix-manual.log"
    fi
  done < "$REPORT_DIR/unmerged.txt"

  say "Auto-fix konservatif: $AUTO_FIXED file."
  say "Auto-fix referensi  : $REFERENCE_FIXED file."
  say "Perlu fix manual    : $MANUAL file."

  REMAINING="$(git diff --name-only --diff-filter=U || true)"

  # Opsi diagnostik: paksa ambil sisi CIP untuk konflik manual supaya build
  # tetap jalan dan error build bisa dikumpulkan ke log.txt. Tidak dipakai
  # oleh default workflow.
  if [ "${FORCE_TAKE_THEIRS:-0}" = "1" ] && [ -n "$REMAINING" ]; then
    say "FORCE (diagnostic): ambil sisi CIP untuk semua konflik manual."
    {
      echo
      echo "============================================================"
      echo "FORCED AUTO-FIX (diagnostic only): konflik di bawah ini diambil dari sisi CIP"
      echo "supaya build bisa dilanjutkan. Ini BUKAN resolusi final."
    } >> "$REPORT_DIR/perlu-fix-manual.log"

    while IFS= read -r forced_path; do
      [ -z "$forced_path" ] && continue
      FORCED=$((FORCED + 1))
      git checkout --theirs -- "$forced_path" 2>/dev/null || true
      git add -- "$forced_path" || true
      printf '%s :: forced-take-theirs:diagnostic-only\n' "$forced_path" \
        >> "$REPORT_DIR/auto-fixed.txt"
      printf '  - %s\n' "$forced_path" >> "$REPORT_DIR/perlu-fix-manual.log"
      say "FORCED AUTO-FIX: $forced_path"
    done <<< "$REMAINING"

    REMAINING="$(git diff --name-only --diff-filter=U || true)"
  fi

  if [ -n "$REMAINING" ]; then
    {
      echo "RINGKASAN AUTO-MERGE: PERLU FIX MANUAL"
      echo "Jumlah file belum selesai: $(printf '%s\n' "$REMAINING" | wc -l)"
      printf '%s\n' "$REMAINING" | sed 's/^/  - /'
    } >> "$REPORT_DIR/merge-report.txt"
    say "Hentikan build: masih ada file yang perlu fix manual."
    exit 1
  fi
else
  say "Merge bersih (tanpa konflik)."
fi

# Fixup konsistensi antar-file yang tidak tertangani resolver per-blok.
# Semua baris diambil dari kernel referensi lineage-24.0.
if REFERENCE_REF="$REFERENCE_REF" \
     python3 "$SCRIPT_DIR/post-merge-fixups.py" "$REPORT_DIR" \
     > "$REPORT_DIR/post-fixups.txt" 2>&1; then
  cat "$REPORT_DIR/post-fixups.txt" | tee -a "$LOG_DIR/merge-summary.txt"
else
  say "GAGAL: post-merge fixups. Lihat diagnosis/post-fixups.txt."
  exit 1
fi

# Kalau ST belum masuk ke CIP, merge juga tag ST secara eksplisit.
if [ "$ST_IS_ANCESTOR" -eq 0 ]; then
  say "Merge tambahan: $ST_REF"
  git merge --no-commit --no-ff -X patience "$ST_REF" \
    > "$LOG_DIR/merge-st-git.txt" 2>&1 || {
      say "GAGAL: merge $ST_REF. Lihat logs/merge-st-git.txt."
      git diff --name-only --diff-filter=U > "$REPORT_DIR/unmerged-st.txt" || true
      exit 1
    }
fi

git add -A
git commit -m "merge: CIP 4.19 ($CIP_REF) + $ST_REF into earth" \
  >> "$LOG_DIR/merge-summary.txt" 2>&1 || {
    say "GAGAL: tidak bisa membuat commit merge."
    exit 1
  }

{
  echo "RINGKASAN AUTO-MERGE: SUKSES"
  echo "Merge commit: $(git rev-parse HEAD)"
  echo -n "localversion-cip = "; cat localversion-cip 2>/dev/null || echo '(tidak ada)'
  echo -n "localversion-st  = "; cat localversion-st 2>/dev/null || echo '(tidak ada)'
  echo "Auto-fix konservatif: $AUTO_FIXED file."
  echo "Auto-fix referensi ($REFERENCE_REF): $REFERENCE_FIXED file."
  echo "forced-take-theirs: $FORCED file; perlu fix manual: 0 file."
} >> "$REPORT_DIR/merge-report.txt"

say "Merge selesai: $(git rev-parse --short HEAD)"
say "Versi sekarang: $(cat localversion-cip 2>/dev/null) $(cat localversion-st 2>/dev/null)"
exit 0
