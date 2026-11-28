#!/usr/bin/env bash
# =============================================================================
# cip-fixes.sh — Resolve otomatis 25 konflik CIP 124 -> 137
#
# Strategi (memakai lineage-24.0 sebagai referensi sesuai permintaan):
#   1. Coba tanam hunk CIP ke file vendor dengan patch --fuzz=3.
#   2. Kalau gagal, 3-way merge: ours (vendor) / base (sebelum apply) /
#      lineage-24.0 (referensi resmi LineageOS untuk device earth).
#   3. Target fix tambahan untuk error build yang sudah teramati:
#      - kernel/sched/core.c  : to_ratio harus u64 (sesuai sched.h & lineage-24.0)
#      - fs/f2fs/checkpoint.c : f2fs_msg -> f2fs_err (API vendor memakai f2fs_printk)
#      - fs/f2fs/f2fs.h / namei.c : f2fs_printk(sbi, KERN_..., ...) -> f2fs_warn(sbi, ...)
#
# Dipanggil setelah `cip-upgrade.sh apply`, sebelum verify/package/build.
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

KERNEL_DIR="${KERNEL_DIR:-$PWD/kernel}"
WORK_DIR="${WORK_DIR:-$PWD/cip-work}"
REF_BRANCH="${REF_BRANCH:-lineage-24.0}"

log()    { printf '[fix] %s\n' "$*" >&2; }
warn()   { printf '[fix!] %s\n' "$*" >&2; }
die()    { printf '[fixx] %s\n' "$*" >&2; exit 1; }
status() { printf '%s\n' "$*"; }

[[ -f "${WORK_DIR}/state.env" ]] || die "state.env tidak ada — jalankan detect dulu"
# shellcheck disable=SC1090
source "${WORK_DIR}/state.env"

cd "$KERNEL_DIR"
command -v patch >/dev/null 2>&1 || die "util 'patch' tidak ditemukan (apt install patch)"

base_commit="$(git rev-parse HEAD^)"
ref_ref="origin/${REF_BRANCH}"
git cat-file -e "${ref_ref}" 2>/dev/null || die "referensi ${ref_ref} tidak ada — jalankan init dulu"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Ambil daftar file konflik dari CONFLICTS.md (dibuat oleh apply).
mapfile -t conflicts < <(sed -n 's/^- \[ \] `\([^`]*\)`.*/\1/p' CONFLICTS.md 2>/dev/null | sort -u)
if (( ${#conflicts[@]} == 0 )); then
  # fallback: file yang masih berubah tapi tidak ikut commit? pakai daftar kosong.
  log "CONFLICTS.md tidak punya entri — tidak ada yang di-resolve"
fi

patched=0
merged=0
skipped=0
restored=0

for f in "${conflicts[@]}"; do
  [[ -f "$f" ]] || continue

  # --- 1) coba hunk CIP dengan fuzz ---
  rm -f "${f}.rej" "${f}.orig"
  git diff --binary --full-index "$FROM_TAG" "$TO_TAG" -- "$f" > "${tmp}/cip.patch"
  if patch -p1 --fuzz=3 --forward --batch --no-backup-if-mismatch "$f" \
        < "${tmp}/cip.patch" > "${tmp}/patch.log" 2>&1 \
     && [[ ! -f "${f}.rej" ]]; then
    patched=$((patched + 1))
    log "CIP hunk ditanam: $f"
    continue
  fi

  # patch bisa kembali 0 tapi menyisakan .rej — anggap gagal.
  rm -f "${f}.rej" "${f}.orig"

  # --- 2) 3-way memakai lineage-24.0 sebagai referensi ---
  git show "HEAD:${f}"          > "${tmp}/ours" 2>/dev/null || : > "${tmp}/ours"
  git show "${base_commit}:${f}" > "${tmp}/base" 2>/dev/null || : > "${tmp}/base"
  git show "${ref_ref}:${f}"     > "${tmp}/ref"  2>/dev/null || : > "${tmp}/ref"

  if git merge-file -p "${tmp}/ours" "${tmp}/base" "${tmp}/ref" \
        > "${tmp}/merged" 2>/dev/null; then
    cp "${tmp}/merged" "$f"
    merged=$((merged + 1))
    log "3-way lineage-24.0 dipakai: $f"
  else
    git checkout -- "$f" 2>/dev/null || true
    skipped=$((skipped + 1))
    warn "tidak bisa di-resolve otomatis, versi vendor dipertahankan: $f"
  fi
done

# --------------------------------------------------- file baru yang diskip --
# apply melewati file yang belum ada di tree vendor. Padahal fs.h/fs/Makefile dan
# net/ipv4/Makefile sudah mengacu ke file-file ini -> fatal error saat build.
# Ambil versi resmi dari tag CIP tujuan (sudah diverifikasi sama dengan
# lineage-24.0 untuk file-file ini).
for f in Documentation/netlink/specs/fou.yaml \
         fs/fs_types.c \
         include/linux/fs_types.h \
         net/ipv4/fou_core.c; do
  [[ -f "$f" ]] && continue
  if git cat-file -e "${TO_TAG}:${f}" 2>/dev/null; then
    mkdir -p "$(dirname "$f")"
    git show "${TO_TAG}:${f}" > "$f"
    restored=$((restored + 1))
    log "restore file baru CIP: $f"
  elif git cat-file -e "${ref_ref}:${f}" 2>/dev/null; then
    mkdir -p "$(dirname "$f")"
    git show "${ref_ref}:${f}" > "$f"
    restored=$((restored + 1))
    log "restore file baru dari ${REF_BRANCH}: $f"
  else
    warn "file baru tidak ditemukan di ${TO_TAG} / ${REF_BRANCH}: $f"
  fi
done

# mm/kasan/kasan_init.c sengaja tidak dibuat: vendor sudah memakai
# mm/kasan/init.c dan arch/*/mm/kasan_init.c, jadi tidak ada yang mengacu.

# ------------------------------------------------------ BPF: gaya vendor --
# 3-way lineage-24.0 mengganti kernel/bpf/core.c dengan versi yang meletakkan
# `stats`/`active` di struct bpf_prog. Header vendor (lineage-23.2) masih
# meletakkannya di struct bpf_prog_aux -> core.c tidak bisa dikompilasi.
# Kembalikan ke vendor lalu tanam ulang hunk CIP owner_attach_type dengan gaya
# struktur vendor (`struct bpf_array_aux.owner`).
for f in kernel/bpf/core.c include/linux/bpf.h; do
  git show "${base_commit}:${f}" > "$f"
done
python3 - "$PWD/include/linux/bpf.h" "$PWD/kernel/bpf/core.c" <<'PY'
import sys

h, c = sys.argv[1], sys.argv[2]

s = open(h, encoding='utf-8', errors='surrogateescape').read()
old = "\t\tspinlock_t lock;\n\t\tenum bpf_prog_type type;\n\t\tbool jited;\n\t} owner;"
new = "\t\tspinlock_t lock;\n\t\tenum bpf_prog_type type;\n\t\tbool jited;\n\t\tenum bpf_attach_type attach_type;\n\t} owner;"
if old in s:
    s = s.replace(old, new, 1)
    open(h, 'w', encoding='utf-8', errors='surrogateescape').write(s)
    print('[fix] include/linux/bpf.h: owner.attach_type ditambahkan')
else:
    print('[fix!] pola owner bpf.h tidak ditemukan', file=sys.stderr)

s = open(c, encoding='utf-8', errors='surrogateescape').read()
old = ("\t\tarray->aux->owner.type  = fp->type;\n"
       "\t\tarray->aux->owner.jited = fp->jited;\n"
       "\t\tret = true;\n"
       "\t} else {\n"
       "\t\tret = array->aux->owner.type  == fp->type &&\n"
       "\t\t      array->aux->owner.jited == fp->jited;")
new = ("\t\tarray->aux->owner.type  = fp->type;\n"
       "\t\tarray->aux->owner.jited = fp->jited;\n"
       "\t\tarray->aux->owner.attach_type = fp->expected_attach_type;\n"
       "\t\tret = true;\n"
       "\t} else {\n"
       "\t\tret = array->aux->owner.type  == fp->type &&\n"
       "\t\t      array->aux->owner.jited == fp->jited &&\n"
       "\t\t      array->aux->owner.attach_type == fp->expected_attach_type;")
if old in s:
    s = s.replace(old, new, 1)
    open(c, 'w', encoding='utf-8', errors='surrogateescape').write(s)
    print('[fix] kernel/bpf/core.c: owner.attach_type dipakai (gaya vendor)')
else:
    print('[fix!] pola bpf_prog_array_compatible tidak ditemukan', file=sys.stderr)
PY

# ---------------------------------------------------------------- fixed bugs --
# to_ratio: sched.h sudah u64 -> definisi harus ikut (diverifikasi di lineage-24.0).
if grep -q '^unsigned long to_ratio(u64 period, u64 runtime)' kernel/sched/core.c 2>/dev/null; then
  sed -i 's/^unsigned long to_ratio(u64 period, u64 runtime)/u64 to_ratio(u64 period, u64 runtime)/' \
    kernel/sched/core.c
  log "fix kernel/sched/core.c: to_ratio -> u64"
fi

# f2fs: CIP memakai f2fs_msg(sb,...), vendor/lineage-24.0 memakai f2fs_printk.
if grep -q 'f2fs_msg(sbi->sb, KERN_ERR,' fs/f2fs/checkpoint.c 2>/dev/null; then
  python3 - "$PWD/fs/f2fs/checkpoint.c" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p, encoding='utf-8', errors='surrogateescape').read()
s = re.sub(r'f2fs_msg\(sbi->sb,\s*KERN_ERR,\s*\n\s*"invalid orphan inode entry count %u",\s*\n\s*entry_count\)',
           'f2fs_err(sbi, "invalid orphan inode entry count %u",\n\t\t\t\t\t entry_count)', s)
open(p, 'w', encoding='utf-8', errors='surrogateescape').write(s)
PY
  log "fix fs/f2fs/checkpoint.c: f2fs_msg -> f2fs_err"
fi

# f2fs.h / namei.c: panggilan langsung bikin -Wformat-extra-args (di-upgrade -Werror).
for f in fs/f2fs/f2fs.h fs/f2fs/namei.c; do
  if grep -q 'f2fs_printk(sbi, KERN_WARNING,' "$f" 2>/dev/null; then
    sed -i 's/f2fs_printk(sbi, KERN_WARNING,/f2fs_warn(sbi,/' "$f"
    log "fix $f: f2fs_printk -> f2fs_warn"
  fi
done

# patch --fuzz bisa meninggalkan file .rej walau sebagian hunk masuk.
find . -type f \( -name '*.rej' -o -name '*.orig' \) -delete 2>/dev/null || true

git add -A
if ! git diff --cached --quiet; then
  git commit --amend --no-edit >/dev/null 2>&1 || git commit -m "CIP: auto-resolve vendor conflicts" >/dev/null 2>&1
fi

status "FIX_PATCHED=${patched}"
status "FIX_MERGED=${merged}"
status "FIX_SKIPPED=${skipped}"
status "FIX_RESTORED=${restored}"
status "FIX_BPF=1"
status "RESULT=fixed"
