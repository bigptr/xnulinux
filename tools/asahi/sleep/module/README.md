<!-- SPDX-License-Identifier: GPL-2.0-only -->
# Timed deep sleep on an M1 Pro

`sleeplyboys.ko` requests one suspend-to-RAM cycle with a wake alarm on the
14-inch MacBook Pro J314s (T6000). It uses Linux's existing platform driver.
Loading it leaves the machine awake and preserves normal lid and desktop
power management.

**This module cannot add deep sleep to stock Fedora Asahi.** On the tested
7.2.12 build only suspend-to-idle is available. Linux exports
`suspend_set_ops`, but the ARM64 CPU suspend and resume entry points are
internal. The current m1n1 loader also lacks the boot CPU's resume mailbox.
Replacing the suspend callbacks or forwarding a guest register write would
leave the machine without a verified return path.

## Required platform

The [Aurora J314s port](https://github.com/aurora-silicon/linux/pull/3534)
implements device power sequencing, CPU shutdown and wake. Its
[platform driver](https://github.com/aurora-silicon/linux/blob/2a26332f75b4cbea53255e4fb852742fe3d7018a/drivers/soc/apple/sleep.c)
uses a matching kernel, device tree and loader. This module checks for a
nonzero `/chosen/aurora,s2r-mailbox`, an enabled `apple,t6000-sleep` device
bound to `apple-sleep`, a sleep selection other than s2idle, and Linux
alarmtimer using the wake-enabled T6000 PMU RTC. Verify that
`cat /sys/power/mem_sleep` shows **[deep]** before a test. An s2idle-only
boot cannot be converted by setting a module parameter.

The [J314s trial notes](trial.md) cover the initial one-boot test. For the
daily boot entry, matching headers, limited Secure Enclave attach and
recovery steps, see [Build and install Deepsleep](../deepsleep/README.md).
Physical wake succeeded with the timer and separately on lid open. Normal
lid sleep requires no timed module. Long-term battery savings remain unverified.

## Build and inspect

Use the prepared build tree for the target release and its compiler family.
From the repository root on Fedora arm64 with matching kernel-devel installed,
build outside the source tree.

    out=$(mktemp -d)
    kdir=/lib/modules/$(uname -r)/build
    make -C "$kdir" M="$PWD/tools/asahi/sleep/module" MO="$out" W=1 modules
    modinfo "$out/sleeplyboys.ko"
    uname -r

For a Clang-built Aurora kernel, use its matching headers and add `LLVM=1`
to make. Compare the full vermagic release with the running kernel. Follow
the kernel's module signing policy. Keep each binary with its own kernel.

To inspect the running boot without starting a suspend, load the matching
module and read its first unmet prerequisite.

    sudo insmod "$out/sleeplyboys.ko"
    cat /sys/kernel/sleeplyboys/status

An unrelated model returns ENODEV at load. A J314s with incomplete boot
support reports the blocker and refuses requests with EOPNOTSUPP.
`ready` means that the initial checks passed. The kernel still has to accept
the transition.

## Physical test

**Writing to deep_seconds immediately requests physical sleep.** Save work
and lock the session first. A direct kernel request bypasses desktop hooks,
inhibitors and automatic screen locking. Use a setup with a recovery path.
The alarm cannot recover a hung SoC or a broken bootloader handoff.

The module's `ready` status does not check Secure Enclave policy or
external displays. Disconnect monitors and docks first. On the documented
Deepsleep boot with `ready` status, verify the limited attach before
requesting a 60-second alarm.

    sudo /usr/local/sbin/deepsleep-check verify && echo 60 | sudo tee /sys/kernel/sleeplyboys/deep_seconds
    sudo dmesg | grep -E 'sleeplyboys|PM: suspend|apple-sleep'

The write requires CAP_SYS_ADMIN and CAP_WAKE_ALARM. The accepted interval
is 10 to 86400 seconds. Linux may wake earlier. The timer starts in device
preparation, after freezing userspace. If the platform switches the request
to s2idle, the module refuses it before arming the timer. It cancels its
alarm on return, including after other devices abort suspend. Concurrent
requests return EBUSY. A successful PM return without an armed alarm or
a measurable suspend clock interval returns EAGAIN.

The reported clock delta excludes awake time. Verify sleep mode and
resume in the kernel log, then measure energy over matched intervals.
A clock delta alone cannot establish SoC state or battery savings.
Unload after testing with `sudo rmmod sleeplyboys`.

## Diskless QEMU checks

On Fedora arm64 with GCC, glibc, dtc, cpio, GNU timeout and QEMU, supply the
uncompressed arm64 kernel Image, its module and its prepared build directory.
The script uses software emulation. All module loading and PM calls run
inside disposable guests with no host disks, network or device passthrough.

    bash tools/asahi/sleep/module/test/run.sh "$image" "$out/sleeplyboys.ko" "$kdir"

A plain virt guest must reject the module. A guest with only the J314s
identifiers checks loading, invalid durations, absent mailbox and unload.
On the Fedora kernel without the Apple sleep driver, a third guest uses a
PL031 RTC and a test-only provider. It rejects two platform entries with
EIO and reports a no-platform transition between them. This checks that
the real module rejects the fallback and handles repeated aborts. The
fixture cannot perform a hardware suspend. Never install the test provider.
