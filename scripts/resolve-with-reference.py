#!/usr/bin/env python3
"""Selesaikan blok konflik git memakai kernel referensi (lineage-24.0).

Referensi dipakai untuk konflik yang TIDAK bisa diselesaikan oleh aturan
konservatif di resolve-conflict.py. Untuk setiap blok konflik, baris
sekitar konflik (anchor) dicari di file referensi; baris referensi di antara
anchor itulah yang dipakai sebagai resolusi. Kalau anchor tidak ketemu,
script mencocokkan blok "ours"/"theirs" secara persis di file referensi.

Pemakaian:
    resolve-with-reference.py PATH FILE_REFERENSI

Exit 0 + rule di stdout => file sudah diperbaiki (semua blok terselesaikan).
Exit 1                 => file tidak diubah, tetap perlu fix manual.
"""

import pathlib
import re
import sys

MAX_EXPANSION = 12  # pembatas heuristic: referensi tidak boleh jauh lebih panjang


def norm(line: str) -> str:
    return re.sub(r"\s+", "", line)


def read_lines(path):
    return path.read_text(encoding="utf-8", errors="surrogateescape").splitlines(
        keepends=True
    )


def parse_blocks(lines):
    """Kembalikan list (start, end, ours_lines, theirs_lines)."""
    blocks = []
    i = 0
    while i < len(lines):
        if not lines[i].startswith("<<<<<<<"):
            i += 1
            continue
        start = i
        i += 1
        ours = []
        while i < len(lines) and not lines[i].startswith("======="):
            ours.append(lines[i])
            i += 1
        if i >= len(lines):
            return []
        i += 1
        theirs = []
        while i < len(lines) and not lines[i].startswith(">>>>>>>"):
            theirs.append(lines[i])
            i += 1
        if i >= len(lines):
            return []
        i += 1
        blocks.append((start, i, ours, theirs))
    return blocks


def live_index(lines):
    """Indeks baris tidak kosong: (nomor baris asli, teks ternormalisasi)."""
    return [(i, norm(line)) for i, line in enumerate(lines) if line.strip()]


def find_seq(live, seq, start=0):
    """Cari urutan baris (abaikan whitespace & baris kosong) mulai dari start."""
    needle = [norm(line) for line in seq if line.strip()]
    n = len(needle)
    if not n:
        return None
    for j in range(len(live) - n + 1):
        if live[j][0] < start:
            continue
        if [item[1] for item in live[j : j + n]] == needle:
            return j
    return None


def reference_region(ref_lines, before, after):
    """Ambil baris referensi di antara anchor sebelum/sesudah konflik."""
    live = live_index(ref_lines)
    for n_before, n_after in ((4, 4), (3, 3), (2, 2), (1, 1)):
        pre = [line for line in before if line.strip()][-n_before:]
        post = [line for line in after if line.strip()][:n_after:]
        if not pre or not post:
            continue
        j = find_seq(live, pre)
        while j is not None:
            pre_start = live[j][0]
            pre_end = live[j + len(pre) - 1][0] + 1
            k = find_seq(live, post, start=pre_end)
            if k is not None:
                post_start = live[k][0]
                return ref_lines[pre_end:post_start], n_before
            # cari kemunculan anchor depan berikutnya
            j = find_seq(live, pre, start=pre_start + 1)
    return None, 0


def contains_block(ref_lines, block):
    needle = norm("".join(block))
    return bool(needle) and needle in norm("".join(ref_lines))


def resolve(path, ref_path) -> int:
    source = pathlib.Path(path)
    lines = read_lines(source)
    blocks = parse_blocks(lines)
    if not blocks:
        print("no-conflict-blocks")
        return 0

    ref_lines = read_lines(pathlib.Path(ref_path))
    out = []
    pos = 0
    details = []
    for start, end, ours, theirs in blocks:
        out.extend(lines[pos:start])
        pos = end

        replacement, anchor = reference_region(
            ref_lines,
            lines[max(0, start - 12) : start],
            lines[end : end + 12],
        )
        how = f"anchor{anchor}"
        if replacement is None:
            if contains_block(ref_lines, theirs):
                replacement = list(theirs)
                how = "exact-theirs-in-reference"
            elif contains_block(ref_lines, ours):
                replacement = list(ours)
                how = "exact-ours-in-reference"
            else:
                # Gagal: biarkan blok ini bermarker supaya dicatat manual.
                out.extend(lines[start:end])
                details.append(f"UNRESOLVED@{start}:{how}")
                continue

        if any(
            line.startswith("<<<<<<<")
            or line.startswith("=======")
            or line.startswith(">>>>>>>")
            for line in replacement
        ):
            out.extend(lines[start:end])
            details.append(f"UNRESOLVED@{start}:reference-has-markers")
            continue

        # Pengaman: resolusi referensi tidak boleh meledak jauh dari blok asal.
        if len(replacement) > max(12, MAX_EXPANSION * max(len(ours), len(theirs)) + 8):
            out.extend(lines[start:end])
            details.append(f"UNRESOLVED@{start}:reference-region-too-large")
            continue

        out.extend(replacement)
        details.append(how)

    # Sisa file setelah blok konflik terakhir harus tetap dipertahankan.
    out.extend(lines[pos:])

    if any(detail.startswith("UNRESOLVED") for detail in details):
        return 1

    source.write_text("".join(out), encoding="utf-8", errors="surrogateescape")
    print("take-reference:lineage-24.0:" + ";".join(details))
    return 0


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: resolve-with-reference.py PATH REF_FILE", file=sys.stderr)
        return 2
    return resolve(sys.argv[1], sys.argv[2])


if __name__ == "__main__":
    sys.exit(main())
