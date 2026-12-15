<!-- SPDX-License-Identifier: GPL-2.0-only -->
# Observing sleep on an M1 Pro (T6000)

These two experimental recorders observe requests. Neither initiates suspend or replays commands.
They run on different boots. Hosted XNU in xnulinux does not own the Mac's power controller.
Keep captures private. They can include device identifiers, SMC replies and guest console output.

## Fedora Asahi

From the checkout in an interactive terminal, with the Mac unplugged and work saved, run

    sudo python3 tools/asahi/sleep/linux.py --check
    sudo python3 tools/asahi/sleep/linux.py sleep-01

The first command registers, enables and removes the events with recording off. It does not
create an output directory. If a tracefs write fails, the error identifies the control and
value. The second command takes a new directory name for the capture.

Wait for “Armed”, suspend normally, wake the Mac and press Enter. Stay unplugged throughout.
The output directory must be new. Root is needed for tracefs. The script uses a private instance
and temporarily registers global kprobe definitions with a process-specific group. It removes
them on exit, including Ctrl-C. Keep the terminal open until it finishes.

The probes target Fedora Asahi's arm64 7.2.12 kernel with BTF argument support and macsmc loaded.
Registration failures stop the capture. The script never clears the default tracer.
Collect a short cycle first to check for buffer loss. The private buffer is 2 MiB per CPU.

* `linux.trace` records suspend phases, wakeup source changes, PMGR domain requests, entry
  into the fabric/DCS suspend and resume callbacks, SMC command arguments and early replies.
  Between the PMGR suspend and resume callbacks, tracefs triggers also record IRQ handlers
  and high-resolution timer expirations. Look immediately after each `timekeeping_freeze`
  end for a recurring interrupt or timer. These brief exits from idle are distinct from
  the wakeup source that ends system suspend.
  The callbacks are markers. For the actual fabric and DCS requests check
  `journalctl -k -b -g 'set [01] ps to pstate'` for this cycle (0 is fabric, 1 is DCS).
* `stats.json` records per-CPU buffer statistics. A reported overrun, missing PMGR boundary
  or unsuccessful cycle makes the command fail, leaving the files for diagnosis.
* `power.json` records energy in µWh and boot time in ns including suspend. For a long
  unplugged run, approximate average watts as
  `(before.energy_uwh - after.energy_uwh) * 3600000 / (after.boot_ns - before.boot_ns)`.
  Discard the estimate if energy rises while unplugged or the readings have not settled.
  This includes time spent awake at either end. AC samples only cover those two instants.

## Native macOS with one computer

Boot the normal macOS installation from startup options. There is no need to change the default
boot volume. From Terminal, unplugged, record the battery before closing the lid.

    umask 077
    mkdir ~/sleep-mac-01 && cd ~/sleep-mac-01
    date -u > before.txt
    pmset -g batt >> before.txt

After waking, in the same terminal, record the battery again and save the power log.

    date -u > after.txt
    pmset -g batt >> after.txt
    pmset -g log > power.log

Compare the Sleep, DarkWake and Wake entries for that interval with the Linux run. Use the
same peripherals and similar durations. This measures symptoms. It cannot show raw register
writes. The hosted macOS disk running inside Linux cannot control this Mac's physical suspend.

## macOS under m1n1

Use a second computer with an already working [m1n1 hypervisor setup](https://asahilinux.org/docs/sw/m1n1-hypervisor/)
and a guest you can afford to restart. Save work first. A sleep attempt can hang the guest or
drop the debug link. The script uses the proxyclient API at
[m1n1 1c6e5d8](https://github.com/AsahiLinux/m1n1/tree/1c6e5d8914628250709350418546f6bdc426f8cd/proxyclient).

On the second computer, from the xnulinux checkout, set up a fresh capture directory.

    umask 077
    mkdir mac-01
    export SLEEP_TRACE="$PWD/mac-01/mmio.jsonl"
    export SLEEP_SCRIPT="$PWD/tools/asahi/sleep/macos.py"

Add these arguments **before the payload** in the usual `proxyclient/tools/run_guest.py` invocation.
Use a new log path each run as m1n1 truncates its log.

    -m "$SLEEP_SCRIPT" -l "${SLEEP_TRACE%/*}/guest.log"

Check for the recorder's startup message and incoming rows before requesting sleep in macOS.
If m1n1 reports a script exception, stop the run. Capture starts at guest boot.
Each JSON line is one access with the receiving computer's monotonic timestamp, CPU,
access direction, byte width, multi-access flag, physical address and data in hex.
Use the block labels to isolate the fabric and DCS writes and compare the low four bits
at the base of each block with Linux's requested states. SMC TX and RX rows are individual
mailbox words, not decoded transactions. Shared memory payloads are outside this capture.

The PMGR ranges come from the T6000 device tree and the SMC offsets from m1n1's ASC register map.
Async delivery can delay or lose records. Existing m1n1 reserved mappings take precedence.
The hypervisor [traps some CYC_OVRD writes](https://github.com/AsahiLinux/m1n1/blob/1c6e5d8914628250709350418546f6bdc426f8cd/src/hv/hv_exc.c)
and its [proxy can stop a guest CPU](https://github.com/AsahiLinux/m1n1/blob/1c6e5d8914628250709350418546f6bdc426f8cd/proxyclient/m1n1/hv/__init__.py).
Look for `Skip: msr` and `Guest is shutting down CPU` in the guest log. A trace ending there
does not establish that the physical Mac entered deep sleep or that the sequence is complete.
