#!/usr/bin/env bash
# =============================================================================
# cip-merge.sh — Upgrade CIP (linux-4.19.y-cip / linux-4.19.y-st) pada kernel
#                Redmi 12C (earth) TANPA fork source: patch di-cherry-pick
#                langsung ke branch upstream.
#
# Repo upstream adalah mirror Gerrit (has_pull_requests=false). Jalur utama
# (default) = kirim perubahan langsung ke refs/for/<branch> di Gerrit, TANPA
# fork GitHub dan tanpa PR. CI cukup dijalankan di repo kosong biasa.
#
# Pemakaian:
#   GERRIT_ONLY=1 scripts/cip-merge.sh --base lineage-23.2 \
#       --target-cip cip137 --target-st st21
#   ARTIFACT_ONLY=1 scripts/cip-merge.sh --base lineage-23.2  # tanpa Gerrit
#   DRY_RUN=1 scripts/cip-merge.sh                            # hanya simulasi
#
# Env penting: TARGET_CIP_VERSION, TARGET_ST_VERSION, GERRIT_ONLY,
#              ARTIFACT_ONLY, SUBMIT_TO_GERRIT, DRY_RUN, GITHUB_OUTPUT.
#              (PUSH_TO_FORK / CREATE_PR hanya untuk mode opsional fork.)
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
CONFIG_FILE=${CONFIG_FILE:-$ROOT_DIR/config/cip-merge.conf}

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "FATAL: config tidak ditemukan: $CONFIG_FILE" >&2
    exit 1
fi
# shellcheck source=../config/cip-merge.conf
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# ---------------------------------------------------------------------------
# Utilitas
# ---------------------------------------------------------------------------
log()  { printf '\033[1;36m[%s]\033[0m %s\n'  "$(date -u +%H:%M:%S)" "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '\033[1;33m[%s WARN]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die()  { printf '\033[1;31m[%s FATAL]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; exit 1; }

emit_output() {
    if [[ -n ${GITHUB_OUTPUT:-} ]]; then
        printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
    fi
}

trim() { printf '%s' "$1" | tr -d '[:space:]'; }

usage() {
    cat <<'EOF'
Usage: cip-merge.sh [opsi]

Opsi:
  -b, --base BRANCH       Branch target (default: lineage-23.2)
  -r, --ref BRANCH        Branch referensi fix (default: lineage-24.0)
      --target-cip VER    cip137 atau v4.19.325-cip137 (default: auto dari GitLab)
      --target-st VER     st21 atau v4.19-st21 (default: auto dari GitLab)
      --repo DIR          Pakai clone yang sudah ada (default: clone baru)
      --dry-run           Jangan push / buat PR / kirim ke Gerrit
      --no-push           Alias perilaku dry-run untuk push saja
      --no-pr             Jangan buat PR otomatis
      -h, --help          Tampilkan bantuan
EOF
}

# ---------------------------------------------------------------------------
# Parse argumen
# ---------------------------------------------------------------------------
while (($#)); do
    case "$1" in
        -b|--base)        BASE_BRANCH=$2; shift 2 ;;
        -r|--ref)         REF_BRANCH=$2; shift 2 ;;
        --target-cip)     TARGET_CIP_VERSION=$2; shift 2 ;;
        --target-st)      TARGET_ST_VERSION=$2; shift 2 ;;
        --repo)           REPO_DIR=$2; shift 2 ;;
        --dry-run|--no-push) DRY_RUN=1; shift ;;
        --no-pr)          CREATE_PR=0; shift ;;
        -h|--help)        usage; exit 0 ;;
        *) die "argumen tidak dikenal: $1 (lihat --help)" ;;
    esac
done

DRY_RUN=${DRY_RUN:-0}
# Jalur utama: Gerrit upstream, TANPA fork GitHub / PR.
PUSH_TO_FORK=${PUSH_TO_FORK:-0}
CREATE_PR=${CREATE_PR:-0}
SUBMIT_TO_GERRIT=${SUBMIT_TO_GERRIT:-1}
ARTIFACT_ONLY=${ARTIFACT_ONLY:-0}   # tanpa fork & tanpa Gerrit: hasil = bundle patch
GERRIT_ONLY=${GERRIT_ONLY:-0}       # kirim ke Gerrit saja + ekspor patch sebagai cadangan
EXPORT_PATCHES=${EXPORT_PATCHES:-0}
FORK_REPO=${FORK_REPO:-${GITHUB_REPOSITORY:-}}
FORK_REMOTE=${FORK_REMOTE:-fork}
WORK_DIR=${WORK_DIR:-$ROOT_DIR/.cip-merge}
STATE_FILE="$WORK_DIR/cip-merge-state.env"
CONFLICT_REPORT="$WORK_DIR/CONFLICTS.txt"
LOG_FILE="$WORK_DIR/cip-merge.log"
PATCH_LIST="$WORK_DIR/patches.txt"
mkdir -p "$WORK_DIR"
: > "$CONFLICT_REPORT"
: > "$PATCH_LIST"

# Mode artefak saja mematikan semua jalur pengiriman.
if [[ "$ARTIFACT_ONLY" == "1" ]]; then
    PUSH_TO_FORK=0
    CREATE_PR=0
    SUBMIT_TO_GERRIT=0
    EXPORT_PATCHES=1
fi

# Mode Gerrit-only: satu-satunya jalur resmi ke upstream, patch diekspor
# sebagai cadangan lokal (bukan di-push ke fork mana pun).
if [[ "$GERRIT_ONLY" == "1" ]]; then
    PUSH_TO_FORK=0
    CREATE_PR=0
    SUBMIT_TO_GERRIT=1
    EXPORT_PATCHES=1
fi

exec > >(tee -a "$LOG_FILE") 2>&1

# Simpan state ringkas untuk workflow / manusia.
cat > "$STATE_FILE" <<EOF
BASE_BRANCH=$BASE_BRANCH
REF_BRANCH=$REF_BRANCH
DRY_RUN=$DRY_RUN
ARTIFACT_ONLY=$ARTIFACT_ONLY
GERRIT_ONLY=$GERRIT_ONLY
PUSH_TO_FORK=$PUSH_TO_FORK
CREATE_PR=$CREATE_PR
SUBMIT_TO_GERRIT=$SUBMIT_TO_GERRIT
EOF

log "Menyiapkan workspace: $WORK_DIR"

# ---------------------------------------------------------------------------
# Siapkan clone (partial clone agar hemat bandwidth; repo ~1.5 GB)
# ---------------------------------------------------------------------------
if [[ -z ${REPO_DIR:-} ]]; then
    REPO_DIR="$WORK_DIR/kernel"
    if [[ ! -d "$REPO_DIR/.git" ]]; then
        log "Clone partial upstream kernel ..."
        git clone --filter=blob:none --no-checkout "$UPSTREAM_KERNEL_URL" "$REPO_DIR"
    fi
fi
cd "$REPO_DIR"

git config user.name  "${GIT_AUTHOR_NAME:-CIP Merge Bot}"
git config user.email "${GIT_AUTHOR_EMAIL:-cip-bot@users.noreply.github.com}"
git config merge.conflictStyle zdiff3
git config rerere.enabled true

remote_ensure() {
    local name=$1 url=$2
    if git remote get-url "$name" >/dev/null 2>&1; then
        git remote set-url "$name" "$url"
    else
        git remote add "$name" "$url"
    fi
}
remote_ensure upstream "$UPSTREAM_KERNEL_URL"
remote_ensure cip      "$CIP_GIT_URL"

# Fork remote hanya dipakai saat push. Token sudah melekat pada extraheader
# actions/checkout bila token dipakai untuk checkout.
if [[ "$PUSH_TO_FORK" == "1" && "$DRY_RUN" == "0" && -n "$FORK_REPO" ]]; then
    remote_ensure "$FORK_REMOTE" "https://x-access-token:${GH_TOKEN:-${GITHUB_TOKEN:-}}@github.com/${FORK_REPO}.git"
fi

log "Fetch upstream ($BASE_BRANCH, $REF_BRANCH) dan CIP ..."
git fetch --no-tags --filter=blob:none upstream \
    "+$BASE_BRANCH:refs/remotes/upstream/$BASE_BRANCH" \
    "+$REF_BRANCH:refs/remotes/upstream/$REF_BRANCH"
git fetch --no-tags --filter=blob:none cip \
    "+$CIP_BRANCH:refs/remotes/cip/$CIP_BRANCH" \
    "+$ST_BRANCH:refs/remotes/cip/$ST_BRANCH"

# ---------------------------------------------------------------------------
# Baca versi saat ini dari branch upstream (bukan dari worktree lokal)
# ---------------------------------------------------------------------------
read_makefile_var() {
    git show "upstream/$BASE_BRANCH:Makefile" | awk -v key="$1" '$1 == key { print $3; exit }'
}
MAJOR=$(read_makefile_var VERSION)
MINOR=$(read_makefile_var PATCHLEVEL)
SUBLEVEL=$(read_makefile_var SUBLEVEL)
[[ -n "$MAJOR" && -n "$MINOR" && -n "$SUBLEVEL" ]] || die "Gagal membaca VERSION/PATCHLEVEL/SUBLEVEL"
KERNEL_VERSION="$MAJOR.$MINOR.$SUBLEVEL"
log "Basis kernel: $KERNEL_VERSION"

current_suffix() {
    trim "$(git show "upstream/$BASE_BRANCH:$1" 2>/dev/null || true)"
}
CUR_CIP_SUFFIX=$(current_suffix "$LOCALVERSION_CIP_FILE")
CUR_ST_SUFFIX=$(current_suffix "$LOCALVERSION_ST_FILE")
[[ -n "$CUR_CIP_SUFFIX" && -n "$CUR_ST_SUFFIX" ]] || die "File localversion tidak ditemukan di upstream/$BASE_BRANCH"
info "Sekarang : ${KERNEL_VERSION}${CUR_CIP_SUFFIX}${CUR_ST_SUFFIX}"

# ---------------------------------------------------------------------------
# Normalisasi / auto-discover target
# ---------------------------------------------------------------------------
normalize_cip() {
    local v=$1
    [[ "$v" == v* ]] && { printf '%s\n' "$v"; return; }
    printf 'v%s-%s\n' "$KERNEL_VERSION" "$v"
}
normalize_st() {
    local v=$1
    [[ "$v" == v* ]] && { printf '%s\n' "$v"; return; }
    printf 'v%s-%s\n' "$MAJOR.$MINOR" "$v"
}

latest_cip_tag() {
    command -v jq >/dev/null || die "jq dibutuhkan untuk auto-discover tag"
    curl -fsSL "$CIP_API_URL/repository/tags?search=v${KERNEL_VERSION}-cip&per_page=100" \
        | jq -r '.[].name' \
        | grep -E "^v${KERNEL_VERSION//./\\.}-cip[0-9]+$" \
        | sort -V | tail -n1
}
latest_st_tag() {
    command -v jq >/dev/null || die "jq dibutuhkan untuk auto-discover tag"
    curl -fsSL "$CIP_API_URL/repository/tags?search=v${MAJOR}.${MINOR}-st&per_page=100" \
        | jq -r '.[].name' \
        | grep -E "^v${MAJOR//./\\.}\\.${MINOR}-st[0-9]+$" \
        | sort -V | tail -n1
}

if [[ -z ${TARGET_CIP_VERSION:-} ]]; then
    TARGET_CIP_TAG=$(latest_cip_tag)
else
    TARGET_CIP_TAG=$(normalize_cip "$TARGET_CIP_VERSION")
fi
if [[ -z ${TARGET_ST_VERSION:-} ]]; then
    TARGET_ST_TAG=$(latest_st_tag)
else
    TARGET_ST_TAG=$(normalize_st "$TARGET_ST_VERSION")
fi
[[ -n "$TARGET_CIP_TAG" && -n "$TARGET_ST_TAG" ]] || die "Gagal menentukan tag target"

CUR_CIP_TAG=$(normalize_cip "$CUR_CIP_SUFFIX")
CUR_ST_TAG=$(normalize_st "$CUR_ST_SUFFIX")
TARGET_CIP_SUFFIX="-${TARGET_CIP_TAG##*-}"
TARGET_ST_SUFFIX="-${TARGET_ST_TAG##*-}"
TARGET_VERSION="${KERNEL_VERSION}${TARGET_CIP_SUFFIX}${TARGET_ST_SUFFIX}"

cat >> "$STATE_FILE" <<EOF
CURRENT_CIP_TAG=$CUR_CIP_TAG
CURRENT_ST_TAG=$CUR_ST_TAG
TARGET_CIP_TAG=$TARGET_CIP_TAG
TARGET_ST_TAG=$TARGET_ST_TAG
TARGET_VERSION=$TARGET_VERSION
EOF

log "Target   : $TARGET_VERSION ($TARGET_CIP_TAG + $TARGET_ST_TAG)"

WORK_BRANCH="cip/${TARGET_VERSION}"
BASE_MIRROR="cip-base/$BASE_BRANCH"
emit_output target_version "$TARGET_VERSION"
emit_output branch "$WORK_BRANCH"
emit_output base "$BASE_MIRROR"

if [[ "$CUR_CIP_TAG" == "$TARGET_CIP_TAG" && "$CUR_ST_TAG" == "$TARGET_ST_TAG" ]]; then
    log "Branch sudah berada di $TARGET_VERSION. Tidak ada yang dikerjakan."
    emit_output status skipped
    exit 0
fi

# Fetch tag yang dibutuhkan (annotated tag ikut objeknya).
log "Fetch tag CIP yang dibutuhkan ..."
git fetch --no-tags --filter=blob:none cip \
    "refs/tags/$CUR_CIP_TAG:refs/tags/$CUR_CIP_TAG" \
    "refs/tags/$TARGET_CIP_TAG:refs/tags/$TARGET_CIP_TAG" \
    "refs/tags/$CUR_ST_TAG:refs/tags/$CUR_ST_TAG" \
    "refs/tags/$TARGET_ST_TAG:refs/tags/$TARGET_ST_TAG"

for t in "$CUR_CIP_TAG" "$TARGET_CIP_TAG" "$CUR_ST_TAG" "$TARGET_ST_TAG"; do
    git rev-parse -q --verify "refs/tags/$t" >/dev/null || die "Tag tidak tersedia: $t"
done

git checkout -B "$WORK_BRANCH" "upstream/$BASE_BRANCH"

# ---------------------------------------------------------------------------
# Pembantu cherry-pick
# ---------------------------------------------------------------------------
path_is_skipped() {
    local p=$1 pref
    for pref in "${SKIP_PATH_PREFIXES[@]}"; do
        [[ "$p" == "$pref" || "$p" == "$pref"* ]] && return 0
    done
    return 1
}

path_is_ref_safe() {
    local p=$1 pref
    for pref in "${REF_SAFE_PATHS[@]}"; do
        [[ "$p" == "$pref" || "$p" == "$pref"* ]] && return 0
    done
    return 1
}

commit_files() {
    git show --pretty=format: --name-only --no-renames "$1" | sed '/^$/d'
}

should_skip_subject() {
    case "$1" in
        "CIP: Bump version suffix"*)  return 0 ;;
        "Update localversion-st"*)    return 0 ;;
        "Mark this as "*)             return 0 ;;
        "Linux 4.19."*)               return 0 ;;
        *)                            return 1 ;;
    esac
}

unmerged_paths() {
    git diff --name-only --diff-filter=U
}

resolve_conflicts() {
    local sha=$1 subject=$2 rc=0
    local p resolved=0 unresolved=0

    while IFS= read -r p; do
        [[ -z "$p" ]] && continue
        if path_is_ref_safe "$p" && git cat-file -e "upstream/$REF_BRANCH:$p" 2>/dev/null; then
            warn "Auto-resolve '$p' dari $REF_BRANCH (path whitelist MediaTek)"
            git checkout "upstream/$REF_BRANCH" -- "$p"
            git add -- "$p"
            ((resolved+=1))
        else
            warn "Konflik perlu keputusan manusia: $p"
            printf '%s\n' "$p" >> "$CONFLICT_REPORT"
            ((unresolved+=1))
        fi
    done < <(unmerged_paths)

    if (( unresolved > 0 )); then
        printf '\nCommit asal : %s\nSubjek      : %s\nReferensi   : %s\nStatus      : BELUM TERSELESAIKAN\n\n' \
            "$sha" "$subject" "$REF_BRANCH" >> "$CONFLICT_REPORT"
        git add -A
        git cherry-pick --quit >/dev/null 2>&1 || true
        git commit --no-edit -m "WIP: konflik saat cherry-pick ${sha:0:12} ($subject)" >/dev/null
        printf '# Konflik CIP %s -> %s\n\nBranch: %s\nBase: %s\n\n## Path bermasalah\n' \
            "$CUR_CIP_TAG" "$TARGET_CIP_TAG" "$WORK_BRANCH" "$BASE_MIRROR" \
            | cat - "$CONFLICT_REPORT" > "$CONFLICT_REPORT.tmp" \
            && mv "$CONFLICT_REPORT.tmp" "$CONFLICT_REPORT"
        git add -- "$CONFLICT_REPORT"
        git commit -m "docs: laporan konflik CIP $TARGET_VERSION" >/dev/null
        return 1
    fi

    info "$resolved path di-auto-resolve dari $REF_BRANCH"
    GIT_EDITOR=true git cherry-pick --continue >/dev/null
    return "$rc"
}

apply_commit() {
    local sha=$1 subject=$2
    if git cherry-pick -x "$sha" >/dev/null 2>&1; then
        info "OK   ${sha:0:12}  $subject"
        return 0
    fi

    if git rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null; then
        warn "KONFLIK ${sha:0:12}  $subject"
        resolve_conflicts "$sha" "$subject"
        return $?
    fi

    # Patch sudah diterapkan di vendor tree (empty setelah 3-way).
    if git diff --cached --quiet; then
        git cherry-pick --skip >/dev/null 2>&1 || git cherry-pick --quit >/dev/null 2>&1 || true
        info "SKIP ${sha:0:12}  (sudah ada / empty)  $subject"
        return 0
    fi

    git cherry-pick --quit >/dev/null 2>&1 || true
    warn "Gagal tanpa konflik terdeteksi: ${sha:0:12} $subject"
    return 1
}

ensure_fix() {
    local label=$1 commit=$2 path=$3 marker=$4
    local ref_content
    ref_content=$(git show "upstream/$REF_BRANCH:$path" 2>/dev/null || true)
    if [[ "$ref_content" == *"$marker"* ]]; then
        info "Fix $label tersedia di $REF_BRANCH; cek di worktree ..."
    fi
    if [[ -f "$path" ]] && grep -qF "$marker" "$path"; then
        info "OK   fix $label sudah ada di worktree"
        return 0
    fi

    log "Terapkan fix $label dari $REF_BRANCH ($commit)"
    if git cat-file -e "$commit" 2>/dev/null && git cherry-pick -x "$commit" >/dev/null 2>&1; then
        info "OK   fix $label di-cherry-pick"
        return 0
    fi
    git cherry-pick --quit >/dev/null 2>&1 || true

    # Fallback aman: ambil file persis dari branch referensi.
    [[ -f "$path" ]] || git checkout "upstream/$REF_BRANCH" -- "$path"
    git checkout "upstream/$REF_BRANCH" -- "$path"
    git add -- "$path"
    git commit -m "mediatek: $label (backport dari $REF_BRANCH)" >/dev/null
    info "OK   fix $label diambil dari $REF_BRANCH"
}

export_patches() {
    local branch=$1
    local outdir="$WORK_DIR/patches"
    local base_ref="upstream/$BASE_BRANCH"
    mkdir -p "$outdir"

    log "Export patch series $base_ref..$branch"
    git format-patch --no-renames -o "$outdir" "$base_ref..$branch" >/dev/null 2>&1 \
        || warn "format-patch gagal (tidak ada commit baru?)"

    if git rev-parse -q --verify "$branch" >/dev/null; then
        git bundle create "$WORK_DIR/cip-update.bundle" "$branch" "^$base_ref" >/dev/null 2>&1 \
            || warn "git bundle gagal"
    fi
    git diff --stat "$base_ref..$branch" > "$WORK_DIR/diffstat.txt" 2>/dev/null || true

    local axi_status sae_status
    if [[ -f "$REF_FIX_AXI_PATH" ]] && grep -qF "$REF_FIX_AXI_MARKER" "$REF_FIX_AXI_PATH"; then
        axi_status=OK
    else
        axi_status=MISSING
    fi
    if [[ -f "$REF_FIX_SAE_PATH" ]] && grep -qF "$REF_FIX_SAE_MARKER" "$REF_FIX_SAE_PATH"; then
        sae_status=OK
    else
        sae_status=MISSING
    fi

    cat > "$WORK_DIR/VERSION.txt" <<EOF
target=$TARGET_VERSION
base_branch=$BASE_BRANCH
from=$CUR_CIP_TAG + $CUR_ST_TAG
to=$TARGET_CIP_TAG + $TARGET_ST_TAG
status=$([[ $CONFLICT_MODE == 1 ]] && echo conflict || echo merged)
applied=$APPLIED
skipped=$SKIPPED
wifi_axi_fix=$axi_status
wifi_sae_fix=$sae_status
EOF
    info "Bundle: $WORK_DIR/cip-update.bundle"
    info "Patch  : $outdir/*.patch"
}

# ---------------------------------------------------------------------------
# Terapkan rentang patch CIP
# ---------------------------------------------------------------------------
log "Mengumpulkan commit CIP: $CUR_CIP_TAG..$TARGET_CIP_TAG"
git log --no-merges --reverse --format='%H%x09%s' \
    "$CUR_CIP_TAG..$TARGET_CIP_TAG" > "$PATCH_LIST"
TOTAL=$(wc -l < "$PATCH_LIST" | tr -d ' ')
info "$TOTAL commit non-merge ditemukan (termasuk patch dari cabang -st)"

CONFLICT_MODE=0
APPLIED=0
SKIPPED=0
while IFS=$'\t' read -r sha subject; do
    [[ -z "$sha" ]] && continue
    if should_skip_subject "$subject"; then
        info "SKIP ${sha:0:12}  (penanda versi/rilis)  $subject"
        ((SKIPPED+=1))
        continue
    fi
    files=$(commit_files "$sha")
    skip_all=1
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        if ! path_is_skipped "$f"; then skip_all=0; break; fi
    done <<< "$files"
    if (( skip_all == 1 )); then
        info "SKIP ${sha:0:12}  (hanya path yang dikecualikan)  $subject"
        ((SKIPPED+=1))
        continue
    fi

    if ! apply_commit "$sha" "$subject"; then
        CONFLICT_MODE=1
        break
    fi
    ((APPLIED+=1))
done < "$PATCH_LIST"

# ---------------------------------------------------------------------------
# Fix Wi-Fi / hotspot wajib dari lineage-24.0
# ---------------------------------------------------------------------------
if (( CONFLICT_MODE == 0 )); then
    ensure_fix "axi-EBUSY" "$REF_FIX_AXI_COMMIT" "$REF_FIX_AXI_PATH" "$REF_FIX_AXI_MARKER"
    ensure_fix "rsn-SAE-PMKID" "$REF_FIX_SAE_COMMIT" "$REF_FIX_SAE_PATH" "$REF_FIX_SAE_MARKER"

    log "Menulis penanda versi $TARGET_VERSION"
    printf '%s\n' "$TARGET_CIP_SUFFIX" > "$LOCALVERSION_CIP_FILE"
    printf '%s\n' "$TARGET_ST_SUFFIX" > "$LOCALVERSION_ST_FILE"
    git add -- "$LOCALVERSION_CIP_FILE" "$LOCALVERSION_ST_FILE"
    git commit -m "CIP: Bump version suffix to ${TARGET_CIP_SUFFIX}-${TARGET_ST_SUFFIX} after merge from cip/${ST_BRANCH}" >/dev/null

    unmerged=$(unmerged_paths)
    [[ -z "$unmerged" ]] || die "Masih ada path unmerged: $unmerged"

    # Verifikasi akhir
    grep -qF "$REF_FIX_AXI_MARKER" "$REF_FIX_AXI_PATH" || die "Marker fix axi.c tidak ditemukan"
    grep -qF "$REF_FIX_SAE_MARKER" "$REF_FIX_SAE_PATH" || die "Marker fix rsn.c tidak ditemukan"
    [[ "$(trim "$(cat "$LOCALVERSION_CIP_FILE")")" == "$TARGET_CIP_SUFFIX" ]] || die "localversion-cip salah"
    [[ "$(trim "$(cat "$LOCALVERSION_ST_FILE")")" == "$TARGET_ST_SUFFIX" ]] || die "localversion-st salah"
    info "Verifikasi versi + fix Wi-Fi: LULUS"
fi

cat >> "$STATE_FILE" <<EOF
APPLIED=$APPLIED
SKIPPED=$SKIPPED
CONFLICT_MODE=$CONFLICT_MODE
EOF

# ---------------------------------------------------------------------------
# Finalisasi branch → Gerrit (jalur utama) → opsional fork/PR
# ---------------------------------------------------------------------------
final_branch="$WORK_BRANCH"
if (( CONFLICT_MODE == 1 )); then
    final_branch="cip-conflict/${TARGET_VERSION}"
    git branch -m "$final_branch"
fi
emit_output branch "$final_branch"

if [[ "$EXPORT_PATCHES" == "1" ]]; then
    export_patches "$final_branch"
fi

# Gerrit adalah source-of-truth upstream. Dilakukan SEBELUM return agar
# berjalan juga saat PUSH_TO_FORK=0 / GERRIT_ONLY=1 (tak terhalang return fork).
if [[ "$SUBMIT_TO_GERRIT" == "1" ]]; then
    if (( CONFLICT_MODE == 1 )); then
        warn "Konflik belum selesai: push Gerrit dilewati. Perbaiki dari $final_branch."
    else
        log "Kirim ke Gerrit $GERRIT_HOST:$GERRIT_PORT/$GERRIT_PROJECT (refs/for/$BASE_BRANCH)"
        if git -c core.sshCommand="ssh -o StrictHostKeyChecking=accept-new" push \
            "ssh://git@$GERRIT_HOST:$GERRIT_PORT/$GERRIT_PROJECT" \
            "HEAD:refs/for/$BASE_BRANCH"; then
            info "OK   change terkirim ke refs/for/$BASE_BRANCH"
        elif [[ "$GERRIT_ONLY" == "1" ]]; then
            die "Push Gerrit gagal; mode GERRIT_ONLY tidak punya jalur alternatif"
        else
            warn "Push Gerrit gagal; patch/bundle lokal tetap tersedia"
        fi
    fi
fi

if [[ "$DRY_RUN" == "1" || "$PUSH_TO_FORK" != "1" || -z "$FORK_REPO" ]]; then
    warn "Tanpa push fork. Branch lokal: $final_branch"
    info "Gerrit: $([[ "$SUBMIT_TO_GERRIT" == "1" ]] && echo 'dikirim / dicek log' || echo 'tidak dipakai')"
    emit_output status "$([[ $CONFLICT_MODE == 1 ]] && echo conflict || echo merged)"
    exit $(( CONFLICT_MODE ))
fi

log "Sinkronisasi base mirror $BASE_MIRROR di $FORK_REPO"
git push --force "$FORK_REMOTE" "upstream/$BASE_BRANCH:refs/heads/$BASE_MIRROR" >/dev/null 2>&1

log "Push $final_branch ke $FORK_REPO"
git push --force-with-lease "$FORK_REMOTE" "HEAD:refs/heads/$final_branch" >/dev/null 2>&1 \
    || git push --force "$FORK_REMOTE" "HEAD:refs/heads/$final_branch" >/dev/null 2>&1

# Ringkasan PR
SUMMARY="$WORK_DIR/PR_BODY.md"
{
    echo "## CIP upgrade: \`$TARGET_VERSION\`"
    echo
    echo "- Base: \`$BASE_BRANCH\` (mirror: \`$BASE_MIRROR\`)"
    echo "- Dari: \`$CUR_CIP_TAG\` + \`$CUR_ST_TAG\`"
    echo "- Ke:   \`$TARGET_CIP_TAG\` + \`$TARGET_ST_TAG\`"
    echo "- Commit diterapkan: \`$APPLIED\`, dilewati: \`$SKIPPED\`"
    echo
    if (( CONFLICT_MODE == 1 )); then
        echo "### ⚠️ Konflik — JANGAN digabungkan"
        echo
        echo '```'
        cat "$CONFLICT_REPORT"
        echo '```'
        echo
        echo "Selesaikan konflik, lalu lanjutkan dengan:"
        echo '```sh'
        echo "git cherry-pick --continue"
        echo '```'
    else
        echo "### ✅ Bersih"
        echo
        echo "Fix Wi-Fi/hotspot dari \`$REF_BRANCH\` sudah disertakan:"
        echo "- \`${REF_FIX_AXI_PATH}\` (probe Wi-Fi tidak gagal \`-EBUSY\`)"
        echo "- \`${REF_FIX_SAE_PATH}\` (PMKID tidak dipakai untuk SAE)"
        echo
        echo "Uji: config \`$DEFCONFIG\` + smoke build."
    fi
} > "$SUMMARY"

if [[ "$CREATE_PR" == "1" ]] && command -v gh >/dev/null 2>&1; then
    log "Buat PR di $FORK_REPO"
    labels=()
    (( CONFLICT_MODE == 1 )) && labels=(--label 'cip/conflict')
    gh pr create --repo "$FORK_REPO" --base "$BASE_MIRROR" --head "$final_branch" \
        --title "CIP $TARGET_VERSION untuk $BASE_BRANCH (Redmi 12C / earth)" \
        --body-file "$SUMMARY" "${labels[@]}" >/dev/null 2>&1 \
        || warn "Gagal membuat PR (mungkin sudah ada). Periksa manual: $FORK_REPO"
else
    warn "PR tidak dibuat (CREATE_PR=0 atau gh tidak tersedia)."
fi

emit_output status "$([[ $CONFLICT_MODE == 1 ]] && echo conflict || echo merged)"
log "Selesai. Status: $([[ $CONFLICT_MODE == 1 ]] && echo conflict || echo merged)"
exit $(( CONFLICT_MODE ))
