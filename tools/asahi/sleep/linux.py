#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Observe one manually initiated suspend/resume through a private tracefs instance."""
import json
import os
import sys
import time
from contextlib import ExitStack
from pathlib import Path

TRACE = Path("/sys/kernel/tracing")
POWER = Path("/sys/class/power_supply")
# arm64 arguments checked against Fedora Asahi 7.2.12 BTF.
PROBES = {
    "pmgr": "apple_pmgr_ps_set domain=genpd->name:string state=%x1:u32 auto_en=%x2:u8",
    "misc_suspend": "apple_pmgr_misc_suspend_noirq",
    "misc_resume": "apple_pmgr_misc_resume_noirq",
    "smc_tx": "macsmc:apple_smc_cmd_locked cmd=%x1:x64 arg=%x2:x64 size=%x3:u64 wsize=%x4:u64",
    "smc_rx": "macsmc:apple_smc_rtkit_recv_early ep=%x1:u8 message=%x2:x64",
}


def snapshot():
    def number(path):
        return int(path.read_text())

    return dict(boot_ns=time.clock_gettime_ns(time.CLOCK_BOOTTIME),
                energy_uwh=number(POWER / "macsmc-battery/energy_now"),
                ac=number(POWER / "macsmc-ac/online"),
                success=number(Path("/sys/power/suspend_stats/success")),
                fail=number(Path("/sys/power/suspend_stats/fail")))


def append(path, line):
    with path.open("a") as stream:
        stream.write(line + "\n")


def capture(output):
    group = f"sleeplyboys_{os.getpid()}"
    instance = TRACE / "instances" / group
    probes = TRACE / "kprobe_events"
    with ExitStack() as cleanup:
        instance.mkdir()
        cleanup.callback(instance.rmdir)
        switch = instance / "tracing_on"
        switch.write_text("0")
        (instance / "trace_clock").write_text("boot")
        (instance / "buffer_size_kb").write_text("2048")
        for name, definition in PROBES.items():
            event = f"{group}/{name}"
            append(probes, f"p:{event} {definition}")
            cleanup.callback(append, probes, f"-:{event}")
        for event in [group, "power/suspend_resume", "power/wakeup_source_activate",
                      "power/wakeup_source_deactivate"]:
            enable = instance / "events" / event / "enable"
            enable.write_text("1")
            cleanup.callback(enable.write_text, "0")

        before = snapshot()
        switch.write_text("1")
        cleanup.callback(switch.write_text, "0")
        input("Armed. Suspend normally, then press Enter after waking. ")
        switch.write_text("0")
        after = snapshot()
        (output / "power.json").write_text(json.dumps(dict(before=before, after=after), indent=2) + "\n")
        trace = (instance / "trace").read_text()
        (output / "linux.trace").write_text(trace)
        stats = {p.parent.name: p.read_text() for p in (instance / "per_cpu").glob("cpu*/stats")}
        (output / "stats.json").write_text(json.dumps(stats, indent=2) + "\n")
        validate(before, after, trace, stats)


def validate(before, after, trace, stats):
    if after["success"] - before["success"] != 1 or after["fail"] != before["fail"]:
        raise ValueError("Expected one successful suspend and no failures")
    if "suspend_resume:" not in trace or "misc_suspend:" not in trace or "misc_resume:" not in trace:
        raise ValueError("Missing suspend or PMGR boundary events")
    if not stats:
        raise ValueError("Missing per-CPU buffer statistics")
    for cpu, data in stats.items():
        for line in data.splitlines():
            key, _, value = line.partition(":")
            if key.strip() in ("overrun", "commit overrun", "dropped events") and int(value):
                raise ValueError(f"{cpu} lost trace events ({line})")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: linux.py NEW_OUTPUT_DIRECTORY")
    output = Path(sys.argv[1])
    try:
        if b"apple,t6000" not in Path("/sys/firmware/devicetree/base/compatible").read_bytes().split(b"\0"):
            sys.exit("Expected T6000 (M1 Pro)")
        output.mkdir(mode=0o700)
        capture(output)
    except (OSError, ValueError, EOFError) as error:
        sys.exit(f"Capture failed: {error}")
    print(f"Saved one suspend cycle in {output}")
