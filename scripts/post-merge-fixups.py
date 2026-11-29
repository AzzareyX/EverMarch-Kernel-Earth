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
        fix_usb_gadget_state(report_dir),
        fix_f2fs_msg(report_dir),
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
