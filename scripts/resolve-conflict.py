#!/usr/bin/env python3
"""Auto-fix konservatif untuk blok konflik git.

Hanya blok yang jelas aman yang diselesaikan:
  * localversion-*            -> ambil nilai CIP (target: -cip137 / -st21)
  * satu sisi blok kosong     -> ambil sisi yang berisi (tambahan upstream/vendor)
  * beda whitespace saja      -> ambil sisi CIP
  * include / daftar objek / CONFIG / Kconfig -> union baris unik

Semua konflik lain (perubahan logika C code, struktur, KABI, dll.) DIBIARKAN
bermarker supaya workflow mencatatnya sebagai "perlu fix manual".

Exit 0 + rule di stdout => file sudah diperbaiki.
Exit 1                  => tetap perlu fix manual (file tidak diubah).
"""

import pathlib
import re
import sys

INCLUDE_RE = re.compile(r"^\s*#\s*include\b")
OBJECT_RE = re.compile(r"^\s*(?:[\w./+\-]+\.o\s*)+(?:\\\s*)?$")
CONFIG_RE = re.compile(r"^\s*(?:CONFIG_)?[A-Z][A-Z0-9_]*(?:\s*[+?:]?=|\s)")
KCONFIG_RE = re.compile(
    r"^\s*(?:config|menuconfig|choice|endchoice|select|depends on|"
    r"default|range|tristate|bool|string|int|hex|help|if|endif)\b"
)

UNION_PATHS = {
    "Makefile",
    "Kbuild",
}
UNION_SUFFIXES = {".h", ".c", ".S", ".dts", ".dtsi"}


def is_unionable(path: str) -> bool:
    p = pathlib.PurePosixPath(path)
    if p.name.startswith("Kconfig") or p.name.endswith("_defconfig"):
        return True
    if p.name in UNION_PATHS:
        return True
    if p.suffix in UNION_SUFFIXES:
        return True
    return False


def safe_line(line: str) -> bool:
    if not line.strip():
        return True
    return bool(
        INCLUDE_RE.match(line)
        or OBJECT_RE.match(line)
        or CONFIG_RE.match(line)
        or KCONFIG_RE.match(line)
    )


def dedupe(lines):
    seen = set()
    out = []
    for line in lines:
        key = line.strip()
        if not key:
            continue
        if key in seen:
            continue
        seen.add(key)
        out.append(line if line.endswith("\n") else line + "\n")
    return out


def normalized(lines):
    return re.sub(r"\s+", "", "".join(lines))


def resolve_block(path: str, ours, theirs):
    p = pathlib.PurePosixPath(path)

    if p.name.startswith("localversion"):
        return "take-theirs:version-metadata", list(theirs)

    ours_live = [line for line in ours if line.strip()]
    theirs_live = [line for line in theirs if line.strip()]

    if not ours_live and theirs_live:
        return "take-theirs:empty-ours", list(theirs)
    if ours_live and not theirs_live:
        return "take-ours:empty-theirs", list(ours)

    if normalized(ours_live) == normalized(theirs_live):
        return "take-theirs:whitespace-only", list(theirs)

    if is_unionable(path) and all(safe_line(l) for l in ours + theirs):
        merged = dedupe(list(ours) + list(theirs))
        # Makefile/Kbuild: daftar objek harus tetap satu baris logika.
        if p.name in UNION_PATHS and any(".o" in l for l in merged):
            for idx in range(len(merged) - 1):
                if not merged[idx].rstrip().endswith("\\"):
                    merged[idx] = merged[idx].rstrip("\n").rstrip() + " \\\n"
        return "union-lines:safe-declarations", merged

    return None, None


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: resolve-conflict.py PATH", file=sys.stderr)
        return 2

    path = sys.argv[1]
    source = pathlib.Path(path)
    lines = source.read_text(encoding="utf-8", errors="surrogateescape").splitlines(
        keepends=True
    )

    output = []
    rules = []
    manual = False
    i = 0
    while i < len(lines):
        if not lines[i].startswith("<<<<<<<"):
            output.append(lines[i])
            i += 1
            continue

        start = i
        i += 1
        ours = []
        while i < len(lines) and not lines[i].startswith("======="):
            ours.append(lines[i])
            i += 1
        i += 1  # =======
        theirs = []
        while i < len(lines) and not lines[i].startswith(">>>>>>>"):
            theirs.append(lines[i])
            i += 1
        i += 1  # >>>>>>>

        rule, replacement = resolve_block(path, ours, theirs)
        if rule is None:
            manual = True
            output.extend(lines[start:i])
        else:
            output.extend(replacement)
            rules.append(rule)

    if manual:
        # File tidak diubah: marker tetap ada untuk diagnosis manual.
        return 1

    source.write_text("".join(output), encoding="utf-8", errors="surrogateescape")
    print(";".join(dict.fromkeys(rules)) or "no-conflict-blocks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
