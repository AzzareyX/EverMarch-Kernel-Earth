#!/usr/bin/env python3
"""Fixup konsistensi ringan setelah merge, berdasarkan lineage-24.0.

Resolver berbasis blok konflik hanya menyalin baris di dalam blok konflik.
Ada kalanya kode yang di-auto-merge memakai field/struktur/fungsi yang
penambahannya ada di luar blok konflik, sehingga header tidak mengikutinya.
Script ini menambahkan/mengganti hanya baris yang memang ada di kernel
referensi (lineage-24.0 / cip136 st20).

Tidak ada patch/root config yang diubah.

Pemakaian:
    post-merge-fixups.py [REPORT_DIR]

File referensi diambil dari REPORT_DIR/reference/<path> bila tersedia.
"""

import os
import pathlib
import re
import sys


def read_lines(path):
    return path.read_text(encoding="utf-8", errors="surrogateescape").splitlines(
        keepends=True
    )


def write_lines(path, lines):
    path.write_text("".join(lines), encoding="utf-8", errors="surrogateescape")


def ref_lines_for(report_dir, path):
    """Baris file referensi: dari REPORT_DIR/reference bila ada, else git show."""
    cached = pathlib.Path(report_dir) / "reference" / path
    if cached.exists():
        return read_lines(cached)
    import subprocess

    git_ref = os.environ.get("REFERENCE_REF", "origin/lineage-24.0")
    result = subprocess.run(
        ["git", "show", f"{git_ref}:{path}"], capture_output=True, text=True
    )
    if result.returncode != 0:
        return []
    return result.stdout.splitlines(keepends=True)


def find_line(lines, needle, start=0):
    """Cari baris mengandung needle (whitespace diabaikan)."""
    key = re.sub(r"\s+", "", needle)
    return next(
        (
            i
            for i in range(start, len(lines))
            if key in re.sub(r"\s+", "", lines[i])
        ),
        None,
    )


def call_end(lines, start):
    """Baris terakhir dari pemanggilan fungsi yang diawali di `start`."""
    depth = 0
    opened = False
    for i in range(start, len(lines)):
        for ch in lines[i]:
            if ch == "(":
                depth += 1
                opened = True
            elif ch == ")" and opened:
                depth -= 1
                if depth == 0:
                    return i
    return None


def function_span(lines, signature):
    """Rentang baris fungsi dengan tanda tangan `signature` (sampai '}' kolom 0)."""
    start = find_line(lines, signature)
    if start is None:
        return None
    end = next(
        (i for i in range(start + 1, len(lines)) if lines[i].rstrip() == "}"),
        None,
    )
    if end is None:
        return None
    return start, end


def replace_function_from_reference(
    report_dir, path, signature, current_marker, ref_marker, description
):
    """Ganti satu fungsi dengan versi lineage-24.0 bila terdeteksi API lama."""
    target = pathlib.Path(path)
    if not target.exists():
        return None
    lines = read_lines(target)
    span = function_span(lines, signature)
    if span is None:
        return None
    start, end = span
    if current_marker not in "".join(lines[start : end + 1]):
        return None

    ref = ref_lines_for(report_dir, path)
    rspan = function_span(ref, signature)
    if rspan is None:
        return None
    rstart, rend = rspan
    replacement = ref[rstart : rend + 1]
    if ref_marker not in "".join(replacement):
        return None

    lines[start : end + 1] = replacement
    write_lines(target, lines)
    return description


def first_string(text):
    found = re.search(r'"((?:\\.|[^"\\])*)"', text)
    return found.group(1) if found else None


def fix_bpf_owner(report_dir):
    core = pathlib.Path("kernel/bpf/core.c")
    header = pathlib.Path("include/linux/bpf.h")
    if not core.exists() or not header.exists():
        return None
    if "owner.expected_attach_type" not in core.read_text(
        encoding="utf-8", errors="surrogateescape"
    ):
        return None

    lines = read_lines(header)
    start = find_line(lines, "struct bpf_array_aux {")
    end = find_line(lines, "} owner;", (start or 0) + 1) if start is not None else None
    if start is None or end is None:
        return None
    if any("expected_attach_type" in line for line in lines[start : end + 1]):
        return None

    insert_at = find_line(lines, "bool jited;", start + 1)
    if insert_at is None or insert_at > end:
        return None

    ref = ref_lines_for(report_dir, "include/linux/bpf.h")
    line = next(
        (line for line in ref if "enum bpf_attach_type expected_attach_type" in line),
        "\tenum bpf_attach_type expected_attach_type;\n",
    )
    lines.insert(insert_at + 1, line if line.endswith("\n") else line + "\n")
    write_lines(header, lines)
    return "bpf-array-aux: tambah owner.expected_attach_type (lineage-24.0)"


def fix_cpufreq_rate_limit(report_dir):
    """CIP memakai field lama freq_update_delay_ns yang tidak ada di earth."""
    path = pathlib.Path("kernel/sched/cpufreq_schedutil.c")
    if not path.exists():
        return None
    lines = read_lines(path)
    start = find_line(lines, "static void sugov_update_rate_limit_us(")
    if start is None:
        return None
    end = next(
        (i for i in range(start + 1, len(lines)) if lines[i].rstrip("\n") == "}"),
        None,
    )
    if end is None:
        return None
    if not any("freq_update_delay_ns" in line for line in lines[start : end + 1]):
        return None

    ref = ref_lines_for(report_dir, "kernel/sched/cpufreq_schedutil.c")
    rstart = find_line(ref, "static void sugov_update_rate_limit_us(")
    rend = (
        next(
            (i for i in range(rstart + 1, len(ref)) if ref[i].rstrip("\n") == "}"),
            None,
        )
        if rstart is not None
        else None
    )
    if rstart is None or rend is None:
        return None
    replacement = ref[rstart : rend + 1]
    if not any("up_rate_delay_ns" in line for line in replacement):
        return None

    lines[start : end + 1] = replacement
    write_lines(path, lines)
    return "cpufreq: sugov_update_rate_limit_us mengikuti up/down rate (lineage-24.0)"


def fix_evdev_clock(report_dir):
    """CIP memakai EV_CLK_REAL/time; earth+lineage-24.0 memakai input_get_timestamp().

    Konflik di __evdev_queue_syn_dropped() diselesaikan aturan
    'take-theirs:empty-ours', sehingga blok CIP disisipkan ke kode yang sudah
    memakai API input clock baru. Akibatnya `time` dan `EV_CLK_REAL` tidak
    didefinisikan (-Werror). Ambil seluruh fungsi dari lineage-24.0.
    """
    return replace_function_from_reference(
        report_dir,
        "drivers/input/evdev.c",
        "static void __evdev_queue_syn_dropped(",
        "EV_CLK_REAL",
        "input_get_timestamp",
        "evdev: __evdev_queue_syn_dropped pakai input_get_timestamp (lineage-24.0)",
    )


def fix_kvm_mmap_unlock(report_dir):
    """Hybrid ours/theirs menyisakan unlock ganda di user_mem_abort().

    `ours` menambah blok mmu_topup_memory_cache() dan membuka lock lebih awal;
    `theirs` mengganti unlock di bawah mmu_seq dengan up_read(). Referensi
    lineage-24.0 memakai mmap_read_unlock() di bawah mmu_seq. Kita mempertahankan
    blok top-up dari ST21 dan hanya memindahkan/mengganti baris unlock-nya.
    """
    path = pathlib.Path("virt/kvm/arm/mmu.c")
    if not path.exists():
        return None
    lines = read_lines(path)
    span = function_span(lines, "static int user_mem_abort(")
    if span is None:
        return None
    start, end = span
    body = lines[start : end + 1]
    if "up_read(&current->mm->mmap_sem)" not in "".join(body):
        return None

    seq = find_line(body, "mmu_seq = vcpu->kvm->mmu_notifier_seq;")
    topups = [
        i
        for i, line in enumerate(body)
        if "mmu_topup_memory_cache(" in line and (seq is None or i < seq)
    ]
    topup = max(topups) if topups else None
    if topup is None or seq is None:
        return None
    early = next(
        (
            i
            for i in range(topup - 1, -1, -1)
            if "mmap_read_unlock(current->mm);" in body[i]
        ),
        None,
    )
    if early is None:
        return None

    ref = ref_lines_for(report_dir, "virt/kvm/arm/mmu.c")
    unlock_line = next(
        (line for line in ref if "mmap_read_unlock(current->mm);" in line),
        "\tmmap_read_unlock(current->mm);\n",
    )
    if not unlock_line.endswith("\n"):
        unlock_line += "\n"

    for i, line in enumerate(body):
        if "up_read(&current->mm->mmap_sem)" in line:
            body[i] = unlock_line
    del body[early]

    lines[start : end + 1] = body
    write_lines(path, lines)
    return "kvm: user_mem_abort pindahkan mmap_read_unlock di bawah mmu_seq (lineage-24.0)"


def fix_usb_gadget_state(report_dir):
    """CIP menambah state_lock + teardown di struct usb_gadget."""
    core = pathlib.Path("drivers/usb/gadget/udc/core.c")
    header = pathlib.Path("include/linux/usb/gadget.h")
    if not core.exists() or not header.exists():
        return None
    core_text = core.read_text(encoding="utf-8", errors="surrogateescape")
    needed = [
        token
        for token in ("state_lock", "teardown")
        if f"gadget->{token}" in core_text
    ]
    if not needed:
        return None

    lines = read_lines(header)
    struct_at = find_line(lines, "struct usb_gadget {")
    if struct_at is None:
        return None
    state_at = find_line(lines, "enum usb_device_state state;", struct_at + 1)
    name_at = find_line(lines, "const char", state_at + 1) if state_at is not None else None
    if state_at is None or name_at is None:
        return None
    existing = lines[state_at + 1 : name_at]
    missing = [token for token in needed if not any(token in line for line in existing)]
    if not missing:
        return None

    ref = ref_lines_for(report_dir, "include/linux/usb/gadget.h")
    rstruct = find_line(ref, "struct usb_gadget {")
    rstate = find_line(ref, "enum usb_device_state state;", (rstruct or 0) + 1)
    rname = find_line(ref, "const char", (rstate or 0) + 1) if rstate is not None else None
    if rstate is None or rname is None:
        return None

    additions = []
    for line in ref[rstate + 1 : rname]:
        if any(token in line for token in missing):
            additions.append(line if line.endswith("\n") else line + "\n")
    if len(additions) != len(missing):
        return None

    lines[state_at + 1 : state_at + 1] = additions
    write_lines(header, lines)
    return "usb-gadget: tambah " + " + ".join(missing) + " (lineage-24.0)"


def fix_f2fs_msg(report_dir):
    """CIP memanggil f2fs_msg(); earth/lineage-24.0 memakai f2fs_err().

    auto-merge menyisakan satu pemanggilan f2fs_msg() di checkpoint.c.
    Macro itu tidak lagi ada di f2fs.h, sehingga -Werror menghentikan build.
    Ambil servis pemanggilan f2fs_err() yang setara dari lineage-24.0.
    """
    header = pathlib.Path("fs/f2fs/f2fs.h")
    if not header.exists():
        return None
    if "f2fs_err" not in header.read_text(encoding="utf-8", errors="surrogateescape"):
        return None

    changed = []
    root = pathlib.Path("fs/f2fs")
    if not root.exists():
        return None

    for path in sorted(root.rglob("*")):
        if path.suffix not in (".c", ".h"):
            continue
        lines = read_lines(path)
        hits = [i for i, line in enumerate(lines) if "f2fs_msg(" in line]
        if not hits:
            continue
        ref = ref_lines_for(report_dir, str(path))
        if not ref:
            continue

        touched = False
        for start in reversed(hits):
            end = call_end(lines, start)
            if end is None:
                continue
            message = first_string("".join(lines[start : end + 1]))
            if message is None:
                continue

            rstart = next(
                (
                    i
                    for i, line in enumerate(ref)
                    if "f2fs_err(" in line and message in line
                ),
                None,
            )
            if rstart is None:
                msg_line = next((i for i, line in enumerate(ref) if message in line), None)
                if msg_line is not None:
                    rstart = next(
                        (
                            i
                            for i in range(msg_line, -1, -1)
                            if "f2fs_err(" in ref[i]
                        ),
                        None,
                    )
            if rstart is None:
                continue
            rend = call_end(ref, rstart)
            if rend is None:
                continue

            lines[start : end + 1] = ref[rstart : rend + 1]
            touched = True

        if touched:
            write_lines(path, lines)
            changed.append(str(path))

    if not changed:
        return None
    return "f2fs: f2fs_msg -> f2fs_err sesuai " + ", ".join(changed) + " (lineage-24.0)"


def fix_sched_post_fork(report_dir):
    """Resolver referensi membuang sched_post_fork() dari kernel/sched/core.c.

    File kernel/fork.c tidak mengalami konflik, jadi panggilan vendor
    `sched_post_fork(p);` tetap ada dan linker menghasilkan:

        ld.lld: error: undefined symbol: sched_post_fork

    lineage-24.0 tidak memiliki hook ini (tidak ada definisi dan tidak ada
    panggilan). Hapus panggilan di fork.c hanya bila definisinya memang sudah
    tidak ada di core.c, supaya tree yang masih punya definisi tidak berubah.
    """
    fork = pathlib.Path("kernel/fork.c")
    core = pathlib.Path("kernel/sched/core.c")
    if not fork.exists() or not core.exists():
        return None

    core_text = core.read_text(encoding="utf-8", errors="surrogateescape")
    if re.search(r"\bvoid\s+sched_post_fork\s*\(", core_text):
        return None

    lines = read_lines(fork)
    hits = [
        i
        for i, line in enumerate(lines)
        if re.search(r"\bsched_post_fork\s*\(", line)
    ]
    if not hits:
        return None

    ref = ref_lines_for(report_dir, "kernel/fork.c")
    if ref and any(re.search(r"\bsched_post_fork\s*\(", line) for line in ref):
        # Referensi masih memakai hook ini: jangan menebak, biarkan dicatat manual.
        return None

    for i in reversed(hits):
        del lines[i]
    write_lines(fork, lines)
    return "sched: hapus panggilan sched_post_fork di fork.c (lineage-24.0)"


def fix_clang_undef(report_dir):
    """Pastikan tidak ada definisi ulang __no_sanitize_address."""
    header = pathlib.Path("include/linux/compiler-clang.h")
    if not header.exists():
        return None
    lines = read_lines(header)
    defines = [
        i
        for i, line in enumerate(lines)
        if "#define" in line and "__no_sanitize_address" in line
    ]
    if not defines:
        return None

    ref = ref_lines_for(report_dir, "include/linux/compiler-clang.h")
    undef_line = next(
        (line for line in ref if "#undef __no_sanitize_address" in line),
        "#undef __no_sanitize_address\n",
    )
    if not undef_line.endswith("\n"):
        undef_line += "\n"

    insertions = []
    for idx in defines:
        prev = idx - 1
        while prev >= 0 and not lines[prev].strip():
            prev -= 1
        if prev < 0 or "#undef __no_sanitize_address" not in lines[prev]:
            insertions.append(idx)
    if not insertions:
        return None

    for idx in reversed(insertions):
        lines.insert(idx, undef_line)
    write_lines(header, lines)
    return "compiler-clang: pulihkan '#undef __no_sanitize_address' (lineage-24.0)"


def main() -> int:
    report_dir = sys.argv[1] if len(sys.argv) > 1 else "diagnosis"
    fixes = [
        fix_bpf_owner(report_dir),
        fix_cpufreq_rate_limit(report_dir),
        fix_evdev_clock(report_dir),
        fix_kvm_mmap_unlock(report_dir),
        fix_usb_gadget_state(report_dir),
        fix_f2fs_msg(report_dir),
        fix_sched_post_fork(report_dir),
        fix_clang_undef(report_dir),
    ]
    applied = [fix for fix in fixes if fix]
    for fix in applied:
        print(f"FIXUP: {fix}")
    if not applied:
        print("FIXUP: tidak ada yang perlu diperbaiki")
    return 0


if __name__ == "__main__":
    sys.exit(main())
