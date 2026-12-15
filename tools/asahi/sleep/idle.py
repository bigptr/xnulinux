#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Inspect the installed Fedora Asahi zboot image without accessing live registers."""
import platform
import re
import struct
import subprocess
import tempfile
from pathlib import Path


def payload(image):
    if len(image) < 16 or image[4:8] != b"zimg":
        raise ValueError("expected a Linux EFI zboot image")
    offset, size = struct.unpack_from("<II", image, 8)
    if offset < 16 or not size or offset + size > len(image):
        raise ValueError("invalid zboot payload bounds")
    return image[offset:offset + size]


def text_ranges(image, symbol_map):
    if image[56:60] != b"ARM\x64":
        raise ValueError("expected an uncompressed arm64 Linux Image")
    symbols = {}
    functions = []
    for line in symbol_map.splitlines():
        address, kind, name = line.split()[:3]
        if name in ("_text", "_etext", "apple_cpu_deep_wfi"):
            symbols[name] = int(address, 16)
        if kind in ("t", "T"):
            functions.append(int(address, 16))
    missing = {"_text", "_etext", "apple_cpu_deep_wfi"} - symbols.keys()
    if missing:
        raise ValueError(f"System.map lacks {', '.join(sorted(missing))}")
    start, end = symbols["_text"], symbols["_etext"]
    idle = symbols["apple_cpu_deep_wfi"]
    if not start <= idle < end <= start + len(image):
        raise ValueError("System.map ranges do not fit the arm64 image")
    limit = min((addr for addr in functions if idle < addr < end), default=end)
    return image[:end - start], idle - start, limit - start


def accesses(text):
    # MRS / MSR for S3_5_C15_C5_0 and S3_5_C15_C6_0. The low five
    # bits select the general-purpose register. Only count aligned words.
    for name, reg in (("CYC_OVRD", 0xF500), ("ACC_OVRD", 0xF600)):
        for op, base in (("read", 0xD53D0000), ("write", 0xD51D0000)):
            pattern = b"[\x00-\x1f]" + re.escape(struct.pack("<I", base | reg)[1:])
            yield name, op, [m.start() for m in re.finditer(pattern, text) if m.start() % 4 == 0]


def main():
    from compression import zstd  # Python 3.14 on Fedora Asahi

    release = platform.release()
    boot = Path("/boot")
    image = zstd.decompress(payload((boot / f"vmlinuz-{release}").read_bytes()))
    text, start, end = text_ranges(image, (boot / f"System.map-{release}").read_text())
    print(f"{release}, direct instruction matches in kernel text ({len(text)} bytes)")
    for name, op, offsets in accesses(text):
        count = sum(start <= offset < end for offset in offsets)
        print(f"{name} {op}  {len(offsets)} total, {count} in apple_cpu_deep_wfi")
    with tempfile.TemporaryDirectory() as directory:
        routine = Path(directory) / "apple_cpu_deep_wfi"
        routine.write_bytes(text[start:end])
        print("apple_cpu_deep_wfi, offsets relative to function entry", flush=True)
        subprocess.run(["objdump", "-D", "-b", "binary", "-m", "aarch64", routine.name],
                       cwd=directory, check=True)


if __name__ == "__main__":
    main()
