<!-- SPDX-License-Identifier: GPL-2.0-only -->
# One-boot deep sleep trial on a J314s

These notes describe the original temporary trial. The
[persistent Deepsleep build and installation](../deepsleep/README.md)
keeps Aura installed, supports graphical login and uses a different
recovery procedure. Its initramfs has no loader restore hook.

The trial pairs an eight-core M1 Pro with a separate kernel and a loader
that can publish the resume mailbox. Fedora Asahi remains the saved GRUB
entry. The first stage stays installed.

| Component | Trial configuration |
| --- | --- |
| Original system | Fedora Asahi 44, kernel 7.2.12, 16 KiB pages, s2idle only |
| First stage | m1n1 v1.6.1 |
| Trial second stage | Aura 1.0.0b20, matching J314s device tree and U-Boot 2026.07 |
| Trial kernel | [Aurora Edge 7.3.0](https://github.com/aurora-silicon/linux/tree/2a26332f75b4cbea53255e4fb852742fe3d7018a), matching modules and a separate initramfs |
| First login | Text console with automatic systemd sleep blocked for this boot |

## Two separate rollback points

**GRUB selects a kernel after the second stage has already run.** This
version of m1n1 predates [Aura's automatic trial rollback](https://github.com/aurora-silicon/fedora-aurora/blob/main/docs/updates.md).
A one-time GRUB selection alone cannot recover a failed second stage.

Before activation the trial checks the EFI partition against the running
device tree and verifies the original `m1n1/boot.bin` by SHA-256. It keeps
two checked copies beside it. One is the recovery backup
(`sleeplyboys-fedora.bin`). The other (`sleeplyboys-return.bin`) is for the
trial initramfs. The trial uses the normal Fedora root options and a
separate boot entry. Only after checking the files and the one-time GRUB
selection does it replace `boot.bin`.

After mounting the root filesystem, a hook in the trial initramfs checks
the EFI partition, trial loader and both copies. It moves the return copy
over `boot.bin`, syncs and verifies the result before switching to Fedora.
The permanent backup stays in place. If verification fails, the hook
reports the failure and lets Linux continue so the operator can recover.

Before testing sleep, check that the loader hash matches the original,
the normal Fedora entry remains saved and the one-time choice has cleared.
Keep the recorded digest and recovery instructions accessible outside Linux.
Avoid kernel and bootloader updates while the trial is armed.

If Linux cannot start, boot macOS or Recovery. Identify the correct EFI
partition with `diskutil list internal` and mount it with `diskutil mount`
using its actual identifier. In its `m1n1` directory, follow the saved
`sleeplyboys-recovery.txt`. Verify the backup against the recorded digest,
copy it to a temporary file on the same volume, verify that copy, then
rename it over `boot.bin` and sync. Recheck the digest. On restart select
the original Fedora entry in GRUB if the one-time choice is still pending.

## Evidence of a successful wake

The [physical test](README.md#physical-test) can reset the Mac. Save work
first. Record the counters in `/sys/power/suspend_stats/{success,fail}`
before and after a single request. A successful cycle increases success
by one with no new failure. Check the new kernel messages in order.

1. `PM: suspend entry (deep)`
2. `back from sleep, boot object resumes` with an increased counter
3. `PM: suspend exit`
4. `sleeplyboys: deep request` with result zero and a positive suspended
   clock delta

If the machine cold-boots, inspect the previous boot with
`sudo journalctl -k -b -1 -g 'apple.sleep|sleeplyboys|PM: suspend'`.
An alarm firing or time passing alone cannot confirm a resume. Measure
battery use over longer, matched intervals after confirming wake.

## What was tested

QEMU booted the trial kernel and initramfs with a disposable Btrfs root
and FAT32 EFI image. With valid copies, the hook restored the original
loader byte for byte. With a damaged return copy, the hook reported the
failure, kept the trial image and recovery backup intact, and reached
the test root. A separate installer test used a private GRUB environment
and simulated failure immediately after replacing the loader.

These tests did not execute the Mac's boot chain or power down the SoC.
In a subsequent physical graphical trial with limited Secure Enclave attach,
the module returned zero after 59,825 ms of suspended time on a 60-second
alarm. A later lid-close test on the persistent entry resumed successfully
with the internal display. External display firmware stayed down until reboot.
The machine-specific installer, partition identifiers, boot images,
backups and capture logs stay outside the repository.
