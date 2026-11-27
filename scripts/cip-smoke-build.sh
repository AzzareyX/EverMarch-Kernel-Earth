#!/usr/bin/env bash
# =============================================================================
# cip-smoke-build.sh — Build test dasar untuk kernel earth setelah merge CIP.
# Tidak membangun seluruh kernel: defconfig + prepare + beberapa object inti.
# Cukup untuk menangkap error Kconfig/header/toolchain, bukan pengganti build ROM.
# =============================================================================
set -Eeuo pipefail

DEFCONFIG=${DEFCONFIG:-earth_defconfig}
OUT=${OUT:-/tmp/cip-smoke-out}
JOBS=${JOBS:-2}
ARCH=${ARCH:-arm64}
CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}
LLVM=${LLVM:-1}
LLVM_IAS=${LLVM_IAS:-1}
SMOKE_TARGETS=${SMOKE_TARGETS:-init/main.o kernel/sched/core.o}

command -v make >/dev/null || { echo "make tidak ditemukan" >&2; exit 1; }
mkdir -p "$OUT"

args=(
    "ARCH=$ARCH"
    "CROSS_COMPILE=$CROSS_COMPILE"
    "LLVM=$LLVM"
    "LLVM_IAS=$LLVM_IAS"
    "O=$OUT"
)

echo "[cip-smoke] Defconfig: $DEFCONFIG | OUT: $OUT | jobs: $JOBS"
make "${args[@]}" "$DEFCONFIG" >/dev/null
make "-j$JOBS" "${args[@]}" prepare modules_prepare >/dev/null

for target in $SMOKE_TARGETS; do
    echo "[cip-smoke] compile $target"
    make "-j$JOBS" "${args[@]}" "$target" >/dev/null
done

echo "[cip-smoke] LULUS"
