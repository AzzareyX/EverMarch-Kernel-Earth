#!/usr/bin/env bash
# Mengumpulkan semua log diagnosa menjadi satu log.txt (untuk artifact).
set -uo pipefail

{
  echo "============================================================"
  echo " DIAGNOSIS LOG - merge CIP 4.19 + BakaSU/SUSFS (earth)"
  echo " generated : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo " run       : ${GITHUB_RUN_NUMBER:-local}/${GITHUB_RUN_ATTEMPT:-1}"
  echo " workflow  : ${GITHUB_WORKFLOW:-local}"
  echo "============================================================"

  echo
  echo "=== input ==="
  echo "kernel_ref = ${KERNEL_REF:-lineage-23.2}"
  echo "cip_tag    = ${CIP_TAG:-v4.19.325-cip137}"
  echo "st_tag     = ${ST_TAG:-v4.19-st21}"
  echo "bakasu_ref = ${BAKASU_REF:-99ff0a27ca5477180da6d70e7387b91b0a9aa5b7}"
  echo "reference_ref = ${REFERENCE_REF:-lineage-24.0}"
  echo "force_take_theirs = ${FORCE_TAKE_THEIRS:-0}"

  echo
  echo "=== versi kernel setelah merge ==="
  if [ -d kernel ]; then
    (
      cd kernel || exit 0
      echo -n "localversion-cip = "; cat localversion-cip 2>/dev/null || echo '(tidak ada)'
      echo -n "localversion-st  = "; cat localversion-st 2>/dev/null || echo '(tidak ada)'
      echo "HEAD = $(git rev-parse HEAD 2>/dev/null || echo '?')"
      echo "Merge state:"
      git status --porcelain=v1 2>/dev/null | grep -E '^(UU|AA|DD|AU|UA|DU|UD)' || echo "  (tidak ada file unmerged)"
    )
  fi

  echo
  echo "=== checksum patch (implementasi root tidak diubah) ==="
  if [ -f diagnosis/patch-sha256.txt ]; then
    cat diagnosis/patch-sha256.txt
  else
    sha256sum patches/*.patch 2>/dev/null || true
  fi

  for part in logs/*.txt; do
    [ -e "$part" ] || continue
    echo
    echo "============================================================"
    echo "=== $part ==="
    echo "============================================================"
    cat "$part"
  done

  echo
  echo "=== diagnosis/merge-report.txt ==="
  cat diagnosis/merge-report.txt 2>/dev/null || echo "(tidak ada)"

  echo
  echo "=== diagnosis/auto-fixed.txt ==="
  cat diagnosis/auto-fixed.txt 2>/dev/null || echo "(tidak ada)"

  echo
  echo "=== diagnosis/reference-resolved.txt ==="
  cat diagnosis/reference-resolved.txt 2>/dev/null || echo "(tidak ada resolusi dari referensi)"

  echo
  echo "=== diagnosis/post-fixups.txt ==="
  cat diagnosis/post-fixups.txt 2>/dev/null || echo "(tidak ada fixup)"

  echo
  echo "=== perlu fix manual ==="
  if [ -s diagnosis/perlu-fix-manual.log ]; then
    cat diagnosis/perlu-fix-manual.log
  else
    echo "(tidak ada konflik yang perlu fix manual)"
  fi

  echo
  echo "=== ringkasan error build ==="
  if [ -f logs/06-build.txt ]; then
    grep -n -i -E '(^|[^a-z])(error|fatal|undefined reference|no rule to make target|killed|Error [0-9]+)' \
      logs/06-build.txt | tail -n 200 || echo "(tidak ada baris error yang terdeteksi)"
  else
    echo "(build tidak dijalankan)"
  fi

  echo
  echo "=== akhir log.txt ==="
} > log.txt

printf 'log.txt dibuat: %s (%s baris)\n' "$(pwd)/log.txt" "$(wc -l < log.txt)"
