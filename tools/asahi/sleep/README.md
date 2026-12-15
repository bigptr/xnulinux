<!-- SPDX-License-Identifier: GPL-2.0-only -->
# Observing sleep on an M1 Pro (T6000)

For native lid sleep, GPU rendering, speaker protection and recovery, see
[Build and install Deepsleep on Fedora Asahi 44](deepsleep/README.md).
That guide covers the J314s and its external display limitation after wake.

The Linux and m1n1 recorders observe requests on separate boots. Neither initiates suspend
or replays commands. The QEMU experiment below requests sleep inside hosted macOS.
Keep captures private. They can include device identifiers, SMC replies and guest console output.

The separate [sleeplyboys kernel module](module/README.md) can request timed
**physical suspend-to-RAM** on a J314s boot with native T6000 sleep support.
It refuses the request on a stock s2idle-only boot.

## Fedora Asahi

From the checkout in an interactive terminal, with the Mac unplugged and work saved, run

    sudo python3 tools/asahi/sleep/linux.py --check
    sudo python3 tools/asahi/sleep/linux.py sleep-01

The first command briefly traces its own reads of AOP service metadata and checks probe
registration, filters, triggers and cleanup. It does not suspend or create an output directory.
If a tracefs write fails, the error identifies the control and
value. The second command takes a new directory name for the capture.

Wait for “Armed”, suspend normally, wake the Mac and press Enter. Stay unplugged throughout.
The output directory must be new. Root is needed for tracefs. The script uses a private instance
and temporarily registers global kprobe definitions with a process-specific group. It removes
them on exit, including Ctrl-C. Keep the terminal open until it finishes.

The probes target Fedora Asahi's arm64 7.2.12 kernel with BTF argument support, macsmc and
the AOP driver loaded. The recorder checks the T6000 mailbox supplier and looks up its receive
IRQ on each boot.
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
* `aop.json` maps the AOP receive IRQ and the firmware services announced to Linux. The
  [Asahi AOP driver](https://github.com/AsahiLinux/linux/blob/201be96df5654336bdcbe1da2103f193d7a0b940/drivers/soc/apple/aop.rs)
  puts a channel (u32) and endpoint (u8) in each child's platform data. A temporary probe
  reads these during the recorder's own `modalias` reads. The `bound` field records whether a
  Linux driver is attached. The `aop_rx` probe records only the IRQ, endpoint and upper 16 bits of
  each RTKit message. Opcode `0x85` means receive-buffer notification. One notification can
  cover several reports. When services share an endpoint, the summary lists all candidates.
  Only messages between the `machine_suspend` markers enter the count and median intervals.
* `stats.json` records per-CPU buffer statistics. A reported overrun, missing PMGR boundary
  or unsuccessful cycle makes the command fail, leaving the files for diagnosis.
* `power.json` includes the full-run snapshots and one sample per second while userspace runs.
  The pair with the largest difference between elapsed boot time and monotonic time brackets
  sleep. The reported average includes the awake time printed alongside it. No polling runs
  while userspace is frozen.

### Check the installed CPU idle code

On Fedora Asahi with Python 3.14 and binutils, run the following as a normal user.

    python3 tools/asahi/sleep/idle.py

This reads the matching zstd EFI zboot image and System.map in `/boot`. It counts
direct ARM64 read and write instructions for the two registers named in
[m1n1's CPU register definitions](https://github.com/AsahiLinux/m1n1/blob/1c6e5d8914628250709350418546f6bdc426f8cd/src/cpu_regs.h)
and disassembles `apple_cpu_deep_wfi`. Counts cover aligned words in the built-in
kernel text. They exclude modules, runtime patching, firmware and coprocessors.
An instruction match does not establish execution during suspend.

To include the boot chain and the files corresponding to currently loaded
modules, run the extended check on a Fedora Asahi spin-table boot.

    python3 tools/asahi/sleep/idle.py --boot-chain

It reads the live device tree and suspend choices, then checks the installed
kernel configuration, Fedora's `/usr/lib64/m1n1/m1n1.bin`,
`/usr/share/uboot/apple_m1/u-boot-nodtb.bin`, the entire decompressed Image
and the `.ko.xz` files resolved by `modinfo`. Whole files include data, so
inspect any matches in disassembly. These files may differ from the bytes
used at boot. The check cannot see other firmware or live register values.

On J314s the [Aurora T6000 port](https://github.com/aurora-silicon/linux/pull/3534)
provides a useful comparison. The tool checks for its [kernel option](https://github.com/aurora-silicon/linux/blob/main/drivers/soc/apple/Kconfig),
an enabled `apple,t6000-sleep` device and the loader's
[`aurora,s2r-mailbox` property](https://github.com/aurora-silicon/linux/blob/main/drivers/soc/apple/sleep.c).
The mailbox gives the boot CPU a route back into Linux on wake. These are
specific to this implementation. Presence alone cannot validate a mailbox
or prove that suspend works. A zero `cpu-release-addr` for the boot CPU
is expected in [m1n1's secondary CPU startup](https://github.com/AsahiLinux/m1n1/blob/v1.9.9/src/kboot.c#L595-L624).

### Interpreting the Fedora Asahi 7.2.12 battery estimate

The [Aurora 7.3.0 driver](https://github.com/aurora-silicon/linux/blob/2a26332f75b4cbea53255e4fb852742fe3d7018a/drivers/power/supply/macsmc-power.c#L743-L766)
already converts the counter into µAh. Do not apply the Fedora recorder's
raw mA·s calculation to that kernel.

On this M1 Pro, the remaining-capacity estimate (`energy_now`) repeatedly rose after unplugged
sleep. The [macsmc power driver](https://github.com/torvalds/linux/blob/master/drivers/power/supply/macsmc-power.c)
uses a different SMC key, BAAC, for `charge_counter`. Over one minute awake, its raw decrease
matched integrated discharge current in mA·s within 0.2%. The recorder therefore multiplies
the raw decrease by the mean endpoint voltage in volts and divides by 1000 and elapsed seconds.
This is a machine-specific estimate. The units have only been checked while awake.
A counter reset, power connected during sleep or large changes in voltage can invalidate it.
Compare matched intervals and check for repeatability before attributing watts to a device.

### One-boot comparison without the ambient-light driver

This is an optional experiment. It disables automatic brightness for that boot. It leaves
the lid-angle driver, SMC, audio and AOP mailbox alone. The
[light sensor driver](https://github.com/AsahiLinux/linux/blob/201be96df5654336bdcbe1da2103f193d7a0b940/drivers/iio/common/aop_sensors/aop_als.rs)
configures reporting when it probes. Unbinding after startup would not establish whether
firmware stopped sending reports.

1. On a normal boot, capture a few minutes with the lid closed. Note the kernel release,
   battery window, awake time, watts, AOP IRQ count and message counts by endpoint.
2. When ready to restart, save work. At the [GRUB menu](https://www.gnu.org/software/grub/manual/grub/grub.pdf#page=72)
   select the same Fedora kernel and press **e**. Append a space and
   [`module_blacklist=aop_als`](https://docs.kernel.org/admin-guide/kernel-parameters.html)
   to the kernel line starting with `linux` or `linuxefi`. Leave all other arguments intact.
   **Ctrl-X** boots the temporary edit. **Esc** cancels it. No permanent configuration change
   or installation is needed.
3. Verify the argument, the kernel release and which drivers loaded.

       uname -r
       grep -ow 'module_blacklist=aop_als' /proc/cmdline
       lsmod | grep -E '^(aop|aop_als|aop_las|macsmc_input) '

   Expect `aop` and `aop_las` but no `aop_als`. The ALS service may still be announced.
   Check that its `bound` field is false if present. Run the recorder again with a fresh
   directory, the same peripherals, lid position and sleep duration, on battery.
4. Compare notifications per second and average watts separately. Fewer interrupts alone
   do not prove a battery saving. Boot normally to restore the driver and repeat the baseline.

## Hosted macOS under QEMU on one Mac

Use the [prepared Asahi guest](../README.md) with its own macOS disk. Stop any other
user of those disks first. Start a disposable guest from the host checkout.

    umask 077
    CPUSET=2-7 tools/asahi/guest/run-vm.sh --snapshot

The snapshot puts writable drives under temporary overlays in `~/xnuvm`. Allow space
there for the build. Networking is restricted to local forwarding. Disk changes go away
when QEMU exits. The host console and `~/xnuvm/qemu-snapshot.log` persist. The latter logs
QEMU guest errors and unimplemented operations. It cannot show every KVM instruction.

Once SSH is up, copy the experimental patch into the guest's active patch directory.
It lives in a subdirectory on the host to keep it out of regular builds. Use a prepared
guest with the matching checkout. The commands here use the macOS 15 disk with the k27
collection and rebuild for the guest's page size.

    vm=tools/dgx-spark/guest/vm.sh
    "$vm" -put xnu-patches/sleep/0026-linux64-sleep-trace.patch xnulinux/xnu-patches/
    "$vm" 'cd xnulinux && AMFI_PLATFORM=15 JOBS=6 bash scripts/vm-xnu-rebuild.sh'

Follow the kernel log from a separate host terminal before starting XNU. Choose a fresh
file for each VM. The timestamps are seconds on the guest Linux clock.

    umask 077
    tools/dgx-spark/guest/vm.sh 'sudo dmesg -w' |
      grep --line-buffered -aE 'PMRD:|IOCPUSleepKernel|XnuCPU:|HOSTED-|ProductVersion:|panic\(cpu|XNU panic|XNU assert|the hosted system halted|panic caller|frame 0x|fki: [^:]+ @' |
      tee hosted-sleep.log

From the original host terminal, use the guest's boot script with `io=0x20000`
(`kIOLogPMRootDomain`). Wait for the hosted console to answer `sw_vers` before requesting sleep.

    "$vm" 'cd xnulinux && sudo env DISK=/dev/disk/by-id/virtio-macimg CPUS=2 XNU_ARGS=ecpus=1 RAM_MB=3072 GPU=off \
      BOOTARGS="amfi_get_out_of_my_way=1 lp-sip0=2050 bt-transport-override=10 linux64_sandbox_lax=1 iomfb_set_block_debug=1 linux64_uc_pad=1 xnuinput_fixed_axes=1 io=0x20000" \
      bash scripts/xnulinux-boot.sh'
    echo 'sw_vers; echo HOSTED-READY' | "$vm" 'sudo tee -a /dev/xnu-chan0 >/dev/null'

The `ecpus` bitmask advertises CPU 0 as an efficiency core and CPU 1 as a performance
core to the hosted scheduler. The QEMU threads still run on the same physical cores.
When both virtual CPUs were P cores, the AMP scheduler tried to select a missing
E group during the last processor shutdown (`sched_amp_choose_processor`).

After the separate `HOSTED-READY` reply, send the request. An early request can
coincide with a startup wake event from the hosted desktop.

    echo '/usr/bin/pmset sleepnow; echo HOSTED-SLEEP-RESULT=$?' | "$vm" 'sudo tee -a /dev/xnu-chan0 >/dev/null'

In `PMRD: linux64 sleep` messages, reason 103 means a software request. Follow the
phases from `IOPMPrivate.h` in the guest build. A zero exit status from `pmset` only
confirms submission. An activity event can still cancel sleep, and a CPU assertion
(`prevented=5`) can delay it. Look for a new request after the assertion clears.

| Phase | Meaning |
| --- | --- |
| `0x31`, `0x32` | DarkWake entry and exit |
| `0x10`–`0x16` | Sleep begins, applications and drivers receive notifications, capability clients finish |
| `0x17`, `0x18`, `0x19` | Platform actions, CPU shutdown, platform driver |
| `0x1f` | XNU's system sleep trace point |

On the tested 4 KiB build, `override=0 parents=1` at the end of the state change
meant IOService skipped the root domain's `powerChangeDone` callback. For a second
run **only in the disposable guest**, stop hosted XNU with the command below, add
`linux64_sleep_force=1` alongside `io=0x20000` in its boot arguments and repeat the
request. The hosted kernel can panic or stop responding. Keep this option out of
regular boots and any system with live disks.

The force option calls `ml_cpu_init_completed()` after all hosted processors have
booted. Check for `scheduler ready cpus=2` with the two-CPU command above. With
root-domain logging enabled, the option also requests the callback on a downward
root state change even when override detection returned false. It leaves policy,
parent and driver checks in place.

After the hosted driver's empty `quiesceCPU()` returns, the experiment runs platform
quiesce actions on the boot CPU, broadcasts CPU_DOWN and enters `ml_arm_sleep()`.
At the generic ARM64 assembly entry, it passes the original `deep_sleep` argument
to a logger before the WFI loop. Secondary threads yield to Linux. The boot CPU
ends the hosted run through the existing halt call. This deliberately ends XNU
without a resume path. Ubuntu should stay responsive.

Look for a `handoff` line for each CPU. Both of our forced runs with the E/P
pair recorded CPU 1, then CPU 0, with `token=0x50535553 deep=1`. The token is
XNU's `ARM_CPU_ON_SLEEP_PATH` in memory. Neither value is a PMGR command.
The diagnostic supplies the missing platform callback, so this tests an explicit
path in the hosted build. It cannot identify which path a native Mac took.

### Inspecting the virtual CPU at a hang

Before the forced run, save the disassembly on the host. The addresses can change
with every build. Use the exact kernel installed in the guest.

    "$vm" 'llvm-objdump-21 -d --disassemble-symbols=__ZN16IOPlatformExpert11sleepKernelEv,__Z16IOCPUSleepKernelv,_processor_sleep,_cpu_sleep,_CleanPoC_Dcache,_PE_cpu_machine_quiesce,_ml_arm_sleep,_arm64_prepare_for_sleep,_linux64_sleep_handoff /lib/firmware/xnu/kernel.macho' > hosted-sleep.asm

If SSH stops responding, use QEMU's monitor on the host. The guest serial console
in `~/xnuvm/console.log` may also have the panic reason.

    socat - UNIX-CONNECT:"$HOME/xnuvm/mon.sock"

Use `info cpus`, then `cpu 1` and `info registers` for the second virtual CPU.
Check the others too. QEMU's CPU index need not match XNU's. Use `x /16i $pc-16`
to disassemble around the selected CPU's program counter. Compare repeated samples
and the link register (`X30`) with the saved build. This samples a running guest.
It does not record every executed instruction.

Before the cache fix the last marker was `processor_sleep cpu=1` during `0x18`.
XNU reported a timeout waiting for `ARM_CPU_ON_SLEEP_PATH`. The link register
pointed just past the call to `CleanPoC_Dcache` in `cpu_sleep`. In the cache
loop `X11` was `0x100000000`, so `adds w2, w2, w11` added zero without carry.
The following `b.lo` kept branching back. The patch now ends a one-way cache
pass at the existing `dsb sy` barrier after cleaning all its sets.

### Comparing the CPU paths

The generic guest assembly has a barrier and WFI loop. The
[T6000 board configuration](https://github.com/apple-oss-distributions/xnu/blob/main/pexpert/pexpert/arm64/board_config.h)
selects H13 and AppleARMSMP. In [Apple's sleep assembly](https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/arm64/machine_routines_asm.s),
the H13 deep branch updates ACC_OVRD, selects CPU power-down and disables
WFI retention before waiting. The installed Fedora Asahi 7.2.12 kernel's
`apple_cpu_deep_wfi` sets the WFI mode in CYC_OVRD, leaving the retention
bit unchanged. There were no direct ACC_OVRD matches in that kernel's text.
This comparison cannot establish the live values or the cause of battery drain.

### Trace the final register accesses under software emulation

With the prepared k27 Ubuntu snapshot running and SSH ready, run these commands
on Fedora. Choose an unused capture directory. This step needs the XNU build
tree in the guest, GNU arm64 binutils on both sides, and QEMU with TCG on
the host. No hosted macOS boot or root access is needed for this comparison.

    mkdir -m 700 sleep-08
    tools/dgx-spark/guest/vm.sh -s tools/asahi/sleep/t6000.sh > sleep-08/t6000.bin
    python3 tools/asahi/sleep/replay.py sleep-08/t6000.bin > sleep-08/replay.txt
    cat sleep-08/replay.txt

Keep the extracted bytes local. The extractor preprocesses the build tree's
committed `arm64_prepare_for_sleep` with the T6000 board headers, drops the
prologue and assembles through the first WFI. It maps Apple's CPU_OVRD and
ACC_OVRD names to [m1n1's CYC_OVRD and ACC_OVRD encodings](https://github.com/AsahiLinux/m1n1/blob/v1.9.9/src/cpu_regs.h#L530-L541).
This reconstructs the published source branch. A native macOS trace would
also be needed to verify which instructions ran on a particular machine.

The comparison accepts only the reviewed instruction sequences from k27,
Fedora m1n1 v1.9.9 and the Fedora Asahi 7.2.12 idle routine. A digest
mismatch stops the run because the guest reserves scratch registers and
depends on the branch targets. The m1n1 case enters the selected
[`SLEEP_GLOBAL` block](https://github.com/AsahiLinux/m1n1/blob/v1.9.9/src/utils.c#L249-L283)
with system register access enabled. Linux starts at its first CYC_OVRD read.

Each case runs on a separate software-emulated CPU without disks or network.
The guest catches undefined register accesses, reads and writes synthetic
values, and sends offsets, instructions and values over a virtual serial
port. Each WFI becomes a branch to the guest exit. The tool checks the
event order, readback and agreement between the two deep paths for three
inputs. The XNU shallow case selects the other branch of that function.
Linux calls its light system suspend state [suspend-to-idle](https://docs.kernel.org/admin-guide/pm/sleep-states.html).
These labels refer to different interfaces.

This experiment stops before hardware sleep. Apple's
[CPU coordination](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.121.6/osfmk/arm64/cpu.c)
and [reset handler](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.121.6/osfmk/arm64/start.s)
are outside the extracted instructions, as are device power, clocks and
wake sources. Never forward these accesses to the live host. A global sleep
change while other cores are idling can hang the machine or corrupt memory.

### Guest address space and shutdown

The 10 GiB QEMU virt guest maps `0x40000000` through `0x2bfffffff` as RAM. For
example, the M1 Pro fabric address `0x28e20c000` falls in that RAM. Accesses to it
cannot be identified as unknown device requests by QEMU. Hosted XNU uses the
[virtual CPU driver](../../../kexts/XnuCPU/XnuCPU.cpp), whose `haltCPU` sets a software
state and whose `quiesceCPU` is empty. Do not forward guest addresses to physical
controllers owned by Asahi. No guest trace point establishes physical power draw.

When SSH works, stop XNU and shut down the disposable VM.

    "$vm" 'cd xnulinux && sudo bash scripts/xnulinux-boot.sh stop'
    "$vm" 'sudo poweroff'

If the VM is unresponsive, verify the monitor belongs to the disposable `--snapshot`
run with `info block` before using `quit`. This ends QEMU and discards the overlays.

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
