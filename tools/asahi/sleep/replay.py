#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Compare known T6000 sleep and Asahi idle fragments under QEMU TCG."""
import argparse
import hashlib
import struct
import subprocess
import tempfile
from pathlib import Path

import idle

# The trap handler reserves registers and assumes a particular control flow.
# Pin only the inspected instruction windows, independent of load addresses.
XNU = "fa0709186c542a7d342f97f2e4eaef6b1310af956a294075666450e37d549ab1"
M1N1 = "1bbb0a39ec970c5761ea1e1de07eaaa2be9052f3313a8b2bbabb35bb3e3d9de9"
LINUX = "e4f9eda7fea5961523feffff0d2f029ccd61b9c03d624ecde7d9e78c87fe25b6"
WFI = 0xD503207F
DONE = b"DONE" + bytes(4)


def window(name, data, digest):
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"unrecognized {name} instructions, inspect the disassembly before replay")
    return [word for (word,) in struct.iter_unpack("<I", data)]


def read_offsets(data, register):
    return next(hits for reg, op, hits in idle.accesses(data) if reg == register and op == "read")


def fragments(xnu, firmware, routine):
    apple = window("XNU", xnu, XNU)
    # m1n1 v1.9.9 has one ACC_OVRD read. Its SLEEP_GLOBAL block branches
    # backwards to CYC_OVRD setup, then back again to the first WFI.
    reads = read_offsets(firmware, "ACC_OVRD")
    if len(reads) != 1 or reads[0] < 68:
        raise ValueError("expected one m1n1 ACC_OVRD read with preceding WFI code")
    pos = reads[0]
    entry = 68
    loader = window("m1n1", firmware[pos - entry:pos + 48], M1N1)
    # Linux starts with a stack frame. Only take the first read through WFI.
    reads = read_offsets(routine, "CYC_OVRD")
    if not reads:
        raise ValueError("apple_cpu_deep_wfi has no CYC_OVRD read")
    linux = window("apple_cpu_deep_wfi", routine[reads[0]:reads[0] + 20], LINUX)
    return [
        ("XNU deep", apple, 0, 1),
        ("XNU shallow", apple, 0, 0),
        ("m1n1 deep", loader, entry, 1),
        ("Asahi idle", linux, 0, 0),
    ]


def decode(data, words, cyc, acc):
    if not data.endswith(DONE) or len(data) % 16 != len(DONE):
        raise ValueError("incomplete TCG trace or unexpected guest exception")
    state = {"CYC_OVRD": cyc, "ACC_OVRD": acc}
    events = []
    for offset, insn, value in struct.iter_unpack("<IIQ", data[:-len(DONE)]):
        if offset % 4 or offset >= 4 * len(words) or words[offset // 4] != insn:
            raise ValueError(f"guest instruction mismatch at {offset:#x}")
        matches = [(reg, op) for reg, op, hits in idle.accesses(struct.pack("<I", insn)) if hits]
        if len(matches) != 1:
            raise ValueError(f"unexpected guest instruction {insn:#x}")
        reg, op = matches[0]
        if op == "read" and state[reg] != value:
            raise ValueError(f"unexpected {reg} read at {offset:#x}")
        state[reg] = value
        events.append((offset, reg, op, value))
    return events


def run(words, entry, deep, cyc, acc):
    source = (f".equ CYC,{cyc}\n.equ ACC,{acc}\n.equ DEEP,{deep}\n.equ ENTRY,{entry}\n"
              + Path(__file__).with_name("probe.S").read_text())
    # Keep all relative branch offsets. End at the wait instruction.
    source += "".join("b done\n" if word == WFI else f".inst {word:#x}\n" for word in words)
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["as", "-o", "guest.o", "-"], input=source, text=True, cwd=tmp, check=True)
        subprocess.run(["ld", "-Ttext=0x40080000", "-o", "guest.elf", "guest.o"], cwd=tmp, check=True)
        subprocess.run(["objcopy", "-O", "binary", "-j", ".text", "guest.elf", "guest.bin"],
                       cwd=tmp, check=True)
        data = subprocess.check_output([
            "qemu-system-aarch64", "-M", "virt", "-accel", "tcg", "-cpu", "cortex-a72",
            "-smp", "1", "-m", "128M", "-nodefaults", "-display", "none", "-nic", "none",
            "-serial", "stdio", "-monitor", "none", "-no-reboot", "-kernel", "guest.bin",
        ], cwd=tmp, timeout=5)
    return decode(data, words, cyc, acc)


def compare(cases, cyc, acc):
    print(f"Synthetic CYC_OVRD={cyc:#018x} ACC_OVRD={acc:#018x}")
    cpu = [("CYC_OVRD", "read"), ("CYC_OVRD", "write")]
    deep_path = [("ACC_OVRD", "read"), ("ACC_OVRD", "write")] + cpu
    expected = {"XNU deep": deep_path, "m1n1 deep": deep_path,
                "XNU shallow": cpu + cpu, "Asahi idle": cpu}
    traces = {}
    for name, words, entry, deep in cases:
        events = run(words, entry, deep, cyc, acc)
        if [event[1:3] for event in events] != expected[name]:
            raise ValueError(f"{name} produced unexpected register events: {events}")
        print(f"  {name}")
        for offset, reg, op, value in events:
            print(f"    +{offset:03x} {words[offset // 4]:08x} {op:5} {reg} {value:#018x}")
        traces[name] = [event[1:] for event in events]
    if traces["XNU deep"] != traces["m1n1 deep"]:
        raise ValueError("XNU and m1n1 deep register events differ")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("xnu", type=Path, help="output of t6000.sh in the build VM")
    args = parser.parse_args()
    _, text, start, end = idle.installed_kernel()
    cases = fragments(args.xnu.read_bytes(), idle.M1N1.read_bytes(), text[start:end])
    for cyc, acc in [(0x02000000, 0), (2**64 - 1, 2**64 - 1), (0, 0xAAAAAAAAAAAAAAAA)]:
        compare(cases, cyc, acc)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Comparison failed: {error}") from error
