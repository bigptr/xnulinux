#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Inspect installed Fedora Asahi code without accessing live registers."""
import argparse
import lzma
import platform
import re
import struct
import subprocess
import tempfile
from pathlib import Path

M1N1 = Path("/usr/lib64/m1n1/m1n1.bin")
UBOOT = Path("/usr/share/uboot/apple_m1/u-boot-nodtb.bin")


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


def installed_kernel():
    from compression import zstd  # Python 3.14 on Fedora Asahi

    release = platform.release()
    boot = Path("/boot")
    image = zstd.decompress(payload((boot / f"vmlinuz-{release}").read_bytes()))
    text, start, end = text_ranges(image, (boot / f"System.map-{release}").read_text())
    return image, text, start, end


def module_image(name, path):
    if path.name.replace("-", "_") != f"{name}.ko.xz":
        raise ValueError(f"expected a matching Fedora .ko.xz for {name}, got {path}")
    try:
        data = lzma.decompress(path.read_bytes())
    except lzma.LZMAError as error:
        raise ValueError(f"cannot decompress {path}: {error}") from error
    # ELF64, little-endian, relocatable, AArch64
    if len(data) < 64 or data[:6] != b"\x7fELF\x02\x01" or data[16:20] != b"\x01\x00\xb7\x00":
        raise ValueError(f"expected an arm64 kernel module in {path}")
    return data


def scan_files(label, files):
    matches = []
    count = size = 0
    for path, data in files:
        if not data:
            raise ValueError(f"empty image: {path}")
        count += 1
        size += len(data)
        for reg, op, offsets in accesses(data):
            for offset in offsets:
                matches.append(f"  {path} +{offset:#x}  {reg} {op}")
    print(f"{label} ({count} {'file' if count == 1 else 'files'}, {size} bytes)  {len(matches)} matches")
    for match in matches:
        print(match)


def boot_chain(image, config, sys=Path("/sys"), modules=Path("/proc/modules")):
    tree = sys / "firmware/devicetree/base"
    print("Live boot information")
    for prop in ("compatible", "chosen/asahi,iboot2-version", "chosen/asahi,os-fw-version",
                 "chosen/asahi,m1n1-stage1-version",
                 "chosen/asahi,m1n1-stage2-version", "chosen/u-boot,version"):
        value = (tree / prop).read_text().rstrip("\0").replace("\0", " ")
        print(f"  {prop}  {value}")
    for prop in ("power/mem_sleep", "devices/system/cpu/cpuidle/current_driver"):
        print(f"  {prop}  {(sys / prop).read_text().strip()}")
    cpus = sorted((tree / "cpus").glob("cpu@*"))
    if not cpus or any((cpu / "enable-method").read_bytes() != b"spin-table\0" for cpu in cpus):
        raise ValueError("expected Asahi spin-table CPUs")
    empty = []
    for cpu in cpus:
        address = (cpu / "cpu-release-addr").read_bytes()
        if len(address) != 8:
            raise ValueError(f"invalid cpu-release-addr for {cpu.name}")
        if not any(address):
            empty.append(cpu.name)
    print(f"  spin-table CPUs  {len(cpus)}, zero cpu-release-addr  {', '.join(empty) or 'none'}")
    print("Aurora T6000 suspend-to-RAM prerequisites")
    print("  aurora,s2r-mailbox present ", (tree / "chosen/aurora,s2r-mailbox").is_file())
    nodes = [prop.parent for prop in tree.rglob("compatible")
             if b"apple,t6000-sleep" in prop.read_bytes().split(b"\0")]
    enabled = any(not (node / "status").exists() or
                  (node / "status").read_bytes().rstrip(b"\0") in (b"okay", b"ok") for node in nodes)
    print("  apple,t6000-sleep node enabled ", enabled)
    print("  CONFIG_APPLE_SOC_SLEEP=y in installed config ", "CONFIG_APPLE_SOC_SLEEP=y" in config.splitlines())

    print("Installed candidates, aligned words in whole files including data")
    for path in (M1N1, UBOOT):
        scan_files(str(path), [(path.name, path.read_bytes())])
    scan_files("Decompressed Linux Image", [("Image", image)])

    def loaded():
        return sorted(line.split()[0] for line in modules.read_text().splitlines())

    names = loaded()
    if names:
        paths = subprocess.check_output(["modinfo", "-F", "filename", *names], text=True).splitlines()
        if len(paths) != len(names):
            raise ValueError("modinfo did not return one file per loaded module")
        files = ((name, module_image(name, Path(path))) for name, path in zip(names, paths))
        scan_files("Decompressed modules", files)
    else:
        print("No loaded modules")
    if names != loaded():
        raise ValueError("loaded modules changed during inspection, discard the results")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--boot-chain", action="store_true",
                        help="include boot information, m1n1, U-Boot, whole Image and loaded module files")
    args = parser.parse_args()
    image, text, start, end = installed_kernel()
    if args.boot_chain:
        boot_chain(image, Path(f"/boot/config-{platform.release()}").read_text())
    print(f"{platform.release()}, direct instruction matches in kernel text ({len(text)} bytes)")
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
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Inspection failed: {error}") from error
