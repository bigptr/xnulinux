#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Observe one manually initiated suspend/resume through a private tracefs instance."""
import json
import os
import re
import select
import sys
import time
from contextlib import ExitStack
from pathlib import Path
from statistics import median

TRACE = Path("/sys/kernel/tracing")
POWER = Path("/sys/class/power_supply")
AOP = Path("/sys/bus/platform/devices/293c00000.aop")
# arm64 arguments checked against Fedora Asahi 7.2.12 BTF.
PROBES = {
    "pmgr": "apple_pmgr_ps_set domain=genpd->name:string state=%x1:u32 auto_en=%x2:u8",
    "misc_suspend": "apple_pmgr_misc_suspend_noirq",
    "misc_resume": "apple_pmgr_misc_resume_noirq",
    "smc_tx": "macsmc:apple_smc_cmd_locked cmd=%x1:x64 arg=%x2:x64 size=%x3:u64 wsize=%x4:u64",
    "smc_rx": "macsmc:apple_smc_rtkit_recv_early ep=%x1:u8 message=%x2:x64",
    # struct apple_mbox_msg is passed by value, msg0 in x1, msg1 in x2.
    "aop_rx": "apple_rtkit_rx irq=mbox->irq_recv_not_empty:s32 ep=%x2:u8 opcode=%x1:b16@48/64",
}


def snapshot():
    def number(path):
        return int(path.read_text())

    return dict(boot_ns=time.clock_gettime_ns(time.CLOCK_BOOTTIME),
                mono_ns=time.monotonic_ns(),
                energy_uwh=number(POWER / "macsmc-battery/energy_now"),
                charge_counter_raw=number(POWER / "macsmc-battery/charge_counter"),
                voltage_uv=number(POWER / "macsmc-battery/voltage_now"),
                ac=number(POWER / "macsmc-ac/online"),
                success=number(Path("/sys/power/suspend_stats/success")),
                fail=number(Path("/sys/power/suspend_stats/fail")))


def wait_for_cycle():
    # Only poll while userspace runs. A normal select timeout cannot wake the Mac.
    samples = [snapshot()]
    print("Armed. Suspend normally, then press Enter after waking. ", end="", flush=True)
    while True:
        ready, _, _ = select.select([sys.stdin], [], [], 1)
        samples.append(snapshot())
        if ready:
            if not sys.stdin.readline():
                raise EOFError("Terminal closed while waiting for resume")
            return samples


def power_window(samples):
    # BOOTTIME advances in suspend while MONOTONIC stops. Choose the pair
    # bracketing sleep even when Enter was pressed long after waking.
    def asleep(pair):
        a, b = pair
        return (b["boot_ns"] - a["boot_ns"]) - (b["mono_ns"] - a["mono_ns"])

    a, b = max(zip(samples, samples[1:]), key=asleep)
    elapsed = (b["boot_ns"] - a["boot_ns"]) / 1e9
    awake = (b["mono_ns"] - a["mono_ns"]) / 1e9
    print(f"Battery window: {elapsed:.2f} s including {awake:.2f} s awake")
    # This M1 Pro's BAAC delta tracks integrated mA*s, unlike the nominal
    # charge_counter sysfs unit. Keep raw values for independent checks.
    delta = a["charge_counter_raw"] - b["charge_counter_raw"]
    if a["ac"] or b["ac"] or delta <= 0 or elapsed <= awake:
        print("No discharge estimate: check AC, counter and suspend interval")
        return
    volts = (a["voltage_uv"] + b["voltage_uv"]) / 2e6
    print(f"Estimated average over that window: {delta * volts / (1000 * elapsed):.2f} W")


def control(path, value):
    try:
        with path.open("w") as stream:
            stream.write(value + "\n")
    except OSError as error:
        raise OSError(error.errno, f"{path} rejected {value!r}: {error.strerror}") from error


def append(path, line):
    # Python open("a") seeks to EOF. tracefs seq_files reject SEEK_END.
    data = (line + "\n").encode()
    fd = os.open(path, os.O_WRONLY | os.O_APPEND)
    try:
        if os.write(fd, data) != len(data):
            raise OSError("short tracefs write")
    except OSError as error:
        raise OSError(f"{path} rejected {line!r}: {error}") from error
    finally:
        os.close(fd)


def aop_irq():
    if not (AOP / "supplier:platform:293408000.mbox").is_symlink():
        raise ValueError("Missing T6000 AOP mailbox supplier")
    irqs = re.findall(r"^\s*(\d+):.*\s293408000\.mbox-recv\s*$",
                      Path("/proc/interrupts").read_text(), re.M)
    if len(irqs) != 1:
        raise ValueError(f"Expected one AOP receive IRQ, found {irqs}")
    return int(irqs[0])


def service_map(trace, devices):
    services = {}
    for dev, ep, channel in re.findall(r'aop_service: .*?device="([^"]+)" ep=(\d+) channel=(\d+)', trace):
        if dev not in devices:
            continue
        if not 0x20 <= int(ep) <= 0x2e:
            raise ValueError(f"Unexpected AOP service endpoint for {dev}: {ep}")
        services[dev] = dict(ep=int(ep), channel=int(channel))
    if not services or set(services) != set(devices):
        raise ValueError(f"AOP service discovery failed: expected {sorted(devices)}, got {sorted(services)}")
    return services


def discover_services(instance, group):
    # AOP passes EPICService (u32 channel, u8 endpoint) to each child as
    # platform_data. Read only our own sysfs requests, then remove the probe.
    devices = sorted(p.name for p in AOP.glob("*.auto") if p.name.split(".")[0] in ("als", "las", "audio"))
    event = f"{group}/aop_service"
    directory = instance / "events" / event
    switch = instance / "tracing_on"
    probes = TRACE / "kprobe_events"
    with ExitStack() as cleanup:
        append(probes, f"p:{event} of_device_modalias device=dev->kobj.name:string "
               "ep=+4(dev->platform_data):u8 channel=+0(dev->platform_data):u32")
        cleanup.callback(append, probes, f"-:{event}")
        control(directory / "filter", f"common_pid == {os.getpid()}")
        control(directory / "enable", "1")
        cleanup.callback(control, directory / "enable", "0")
        control(switch, "1")
        cleanup.callback(control, switch, "0")
        for dev in devices:
            (AOP / dev / "modalias").read_text()
        control(switch, "0")
        trace = (instance / "trace").read_text()
        control(instance / "trace", "")
    services = service_map(trace, devices)
    for name, service in services.items():
        # Firmware can announce a service even if its Linux driver never loads.
        service["bound"] = (AOP / name / "driver").is_symlink()
    return services


def report_aop(trace, services, irq):
    windows = re.findall(r"machine_suspend\[1\] begin(.*?)machine_suspend\[1\] end", trace, re.S)
    if len(windows) != 1:
        raise ValueError(f"Expected one s2idle interval, found {len(windows)}")
    window = windows[0]
    interrupts = window.count(f"irq_handler_entry: irq={irq} ")
    messages = {}
    for ts, ep, op in re.findall(
            rf"(\d+\.\d+): aop_rx: .*?irq={irq} ep=(\d+) opcode=(0x[0-9a-f]+|\d+)", window):
        messages.setdefault((int(ep), int(op, 0)), []).append(float(ts))
    print(f"AOP during suspend: IRQs {interrupts}, messages {sum(map(len, messages.values()))}")
    if interrupts and not messages:
        raise ValueError("AOP IRQs seen without RTKit messages. Check the probe and filter")
    for (ep, op), times in sorted(messages.items()):
        names = [dev for dev, data in services.items() if data["ep"] == ep]
        interval = ""
        if len(times) > 1:
            gap = median(b - a for a, b in zip(times, times[1:]))
            interval = f", median interval {gap * 1000:.1f} ms"
        print(f"  endpoint {ep:#04x}, opcode {op:#04x}: {len(times)} ({', '.join(names) or 'unmapped'}){interval}")


def capture(output):
    group = f"sleeplyboys_{os.getpid()}"
    instance = TRACE / "instances" / group
    probes = TRACE / "kprobe_events"
    with ExitStack() as cleanup:
        instance.mkdir()
        cleanup.callback(instance.rmdir)
        switch = instance / "tracing_on"
        control(switch, "0")
        control(instance / "trace_clock", "boot")
        control(instance / "buffer_size_kb", "2048")
        irq = aop_irq()
        services = discover_services(instance, group)
        print(f"AOP receive IRQ {irq}, services: {services}")
        for name, definition in PROBES.items():
            event = f"{group}/{name}"
            append(probes, f"p:{event} {definition}")
            cleanup.callback(append, probes, f"-:{event}")
        control(instance / "events" / group / "aop_rx/filter", f"irq == {irq}")
        for event in [group, "power/suspend_resume", "power/wakeup_source_activate",
                      "power/wakeup_source_deactivate"]:
            enable = instance / "events" / event / "enable"
            control(enable, "1")
            cleanup.callback(control, enable, "0")

        # Keep normal desktop interrupts out of the per-CPU buffers. Only the
        # kernel can switch tracing on and off while user processes are frozen.
        for marker, action in (("misc_suspend", "enable_event"), ("misc_resume", "disable_event")):
            trigger = instance / "events" / group / marker / "trigger"
            for target in ("irq:irq_handler_entry", "timer:hrtimer_expire_entry"):
                command = f"{action}:{target}"
                append(trigger, command)
                cleanup.callback(append, trigger, "!" + command)

        if output is None:
            return
        output.mkdir(mode=0o700)
        (output / "aop.json").write_text(json.dumps(dict(irq=irq, services=services), indent=2) + "\n")
        control(switch, "1")
        cleanup.callback(control, switch, "0")
        samples = wait_for_cycle()
        control(switch, "0")
        before, after = samples[0], samples[-1]
        power = dict(before=before, after=after, samples=samples)
        (output / "power.json").write_text(json.dumps(power, indent=2) + "\n")
        trace = (instance / "trace").read_text()
        (output / "linux.trace").write_text(trace)
        stats = {p.parent.name: p.read_text() for p in (instance / "per_cpu").glob("cpu*/stats")}
        (output / "stats.json").write_text(json.dumps(stats, indent=2) + "\n")
        validate(before, after, trace, stats)
        report_aop(trace, services, irq)
        power_window(samples)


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
        sys.exit("usage: linux.py --check | NEW_OUTPUT_DIRECTORY")
    output = None if sys.argv[1] == "--check" else Path(sys.argv[1])
    try:
        if b"apple,t6000" not in Path("/sys/firmware/devicetree/base/compatible").read_bytes().split(b"\0"):
            sys.exit("Expected T6000 (M1 Pro)")
        capture(output)
    except (OSError, ValueError, EOFError) as error:
        sys.exit(f"Capture failed: {error}")
    print("Trace setup and cleanup passed" if output is None else f"Saved one suspend cycle in {output}")
