<!-- SPDX-License-Identifier: GPL-2.0-only -->
# Build and install Deepsleep on Fedora Asahi 44

This is the experimental desktop configuration tested on an **eight-core
14-inch M1 Pro (J314s, T6000)**. It adds a separate GRUB entry named
**Fedora Linux Asahi Remix (7.3.0 Aurora) 44 (Workstation Edition) Deepsleep**.
The normal Fedora entry stays available. The
[Aurora kernel driver](https://github.com/aurora-silicon/linux/pull/3534)
handles suspend and wake. Closing the lid uses Fedora's normal desktop policy.
No hosted XNU, macOS disk, QEMU guest or out-of-tree module is needed at runtime.

[Build](#build-in-a-private-directory) · [Install](#prepare-a-separate-boot-entry) ·
[Verify](#verify-the-first-boot) · [Speakers](#speaker-audio) · [HDMI](#hdmi) ·
[Lid and default entry](#test-the-lid-and-choose-the-default) · [Recovery](#recovery)

**Read [recovery](#recovery) before installing.** Aura replaces the shared second
stage on the EFI system partition (ESP) **before GRUB**, including for stock
Fedora. m1n1 v1.6.1 has no automatic rollback here. A failed loader may require
macOS or Recovery. A failed suspend may reset the Mac or need a forced shutdown.
Keep backups off the machine. Never test with unsaved work.

**External displays stop working after deep sleep on this build.** Both external
display controllers lost firmware on the test machine. The internal screen
resumed. See [HDMI](#hdmi) before using a monitor or dock.

## Check the starting system

Use a fresh installation matching the tested layout. Skip the installation
steps if a trial or Deepsleep is already installed. For silent speakers on
an existing Deepsleep boot, go straight to [speaker audio](#speaker-audio).

```bash
uname -mr
getconf PAGESIZE
tr '\0' '\n' </proc/device-tree/compatible
for prop in asahi,m1n1-stage1-version asahi,os-fw-version asahi,system-fw-version; do
    tr -d '\0' <"/proc/device-tree/chosen/$prop"; echo
done
findmnt -no TARGET,FSTYPE,OPTIONS -M /
df -hT /boot /boot/efi /usr "$HOME"
grep -E '^GRUB_(DEFAULT|TIMEOUT|ENABLE_BLSCFG)=' /etc/default/grub
sudo grub2-editenv - list
```

The starting kernel was `7.2.12-402.asahi.fc44.aarch64+16k`, page size
16384, compatible strings `apple,j314s` and `apple,t6000`, first stage
v1.6.1, OS firmware 13.5 and system firmware 26.4. The unencrypted Btrfs
root uses `subvol=root`, with a separate ext4 /boot and FAT ESP.
GRUB uses BLS, a saved Fedora entry and a five-second menu. Check that
`/etc/m1n1.conf` contains only comments and blank lines. Stop if your setup
differs. These steps do not build an initramfs for LUKS, LVM or custom storage.

Allow a few GiB for the build and at least 1 GiB in /usr, 150 MiB in
/boot and 32 MiB on the ESP for installation. Use power during installation.
Keep the original loader hash, saved entry ID and previous `menu_auto_hide`
value somewhere accessible from Recovery. Keep machine IDs and root UUIDs private.

## Build in a private directory

Start in the repository root on Fedora Asahi Workstation 44. These commands
use Bash. Keep the same shell through installation. The tested toolchain was
LLVM 22 and dracut 108. Keep the Fedora Asahi desktop and audio packages.

```bash
sudo dnf install make clang llvm lld gcc glibc-devel elfutils-libelf-devel openssl-devel \
    dtc kmod dracut bubblewrap zstd cpio rpm gzip tar python3 policycoreutils \
    grub2-tools alsa-utils speakersafetyd asahi-audio alsa-ucm-asahi glx-utils
src="$PWD/tools/asahi/sleep/deepsleep"
work=$(mktemp -d "$HOME/deepsleep.XXXXXXXX")
b="$work/build"
k=7.3.0-2a26332f75b4-49337344392.1-aurora-edge
echo "$work"
bash "$src/build.sh" "$work"
```

The build needs HTTPS access with `curl`, a path without whitespace and
unprivileged Bubblewrap. Run it **without sudo**. It downloads the prebuilt
[Linux image, modules, DTBs and headers](https://github.com/aurora-silicon/linux/actions/runs/49337344392)
for [2a26332f75b4](https://github.com/aurora-silicon/linux/tree/2a26332f75b4cbea53255e4fb852742fe3d7018a)
and [Fedora Aurora testing RPMs](https://github.com/aurora-silicon/fedora-aurora/releases/tag/testing-20261211.2).
It checks [SHA-256 pins](inputs.sha256) and verifies each RPM against a
pinned key in a private database. The Linux release uses a rolling tag.
Keep verified downloads. If an asset disappears, copy the exact files into
`$work/downloads` in a fresh work directory. Never substitute a newer file
under an old name or disable verification.

The build compiles the optional [timed test module](../module/README.md),
runs depmod, stages a separate initramfs and isolates Mesa 26.3 under
`/usr/local/lib64/deepsleep`. The loader combines Aura 1.0.0b20, the matching
J314s DTB and U-Boot 2026.07. The dracut edits and RPM extraction stay in
the work directory. No new package repository or host key is installed.

```bash
(cd "$b/root" && sha256sum --check --quiet ../files.sha256)
(cd "$b" && sha256sum --check loader.sha256)
modinfo -F vermagic "$b/module/sleeplyboys.ko"
```

Expect the full release above in vermagic. The tested loader SHA-256 was
`25eb7724ea819dfff6c9a3cda47017f9a48f1e769a160865d2ac7985ab197ca4`.
Stop on a mismatch. Building the optional module with Clang 22.1.8
produced compiler and pahole version warnings. The headers lack vmlinux,
so module BTF was skipped. The module is locally built and unsigned.
For an optional diskless module test, run

```bash
sudo dnf install qemu-system-aarch64-core
bash "$src/../module/test/run.sh" "$b/root/boot/vmlinuz-$k" \
    "$b/module/sleeplyboys.ko" "$b/headers/usr/lib/modules/$k/build"
```

Both guests should print `SLEEPLYBOYS PASS`. They cannot exercise the Mac's
bootloader, speakers, display controllers or physical sleep.

## Prepare a separate boot entry

Run each block as a unit. **Stop on any error.** These steps assume that
you trust this checkout and control the private build directory. Never
copy the whole staging tree over / or install its top-level lib symlink.

```bash
(
    set -euo pipefail
    test "$(uname -r)" = '7.2.12-402.asahi.fc44.aarch64+16k'
    test "$(findmnt -rn -o FSTYPE -M /boot)" = ext4
    test "$(findmnt -rn -o FSTYPE -M /boot/efi)" = vfat
    dev=$(findmnt -rn -o SOURCE -M /boot/efi)
    esp=$(lsblk -ndo PARTUUID "$dev")
    chosen=$(tr -d '\0' </proc/device-tree/chosen/asahi,efi-system-partition)
    test -n "$esp" && test "${esp,,}" = "${chosen,,}" || exit 1
    sudo test -s /boot/efi/vendorfw/firmware.cpio
    sudo test -s /boot/efi/m1n1/boot.bin
    sudo grep -q blscfg /boot/grub2/grub.cfg
    sudo grep -q saved_entry /boot/grub2/grub.cfg
    sudo grep -Eq '^[[:space:]]*set timeout=[1-9][0-9]*[[:space:]]*$' /boot/grub2/grub.cfg
    sudo grub2-editenv - list >"$work/grub.before"
    if grep -Eq '^(next_entry|menu_show_once)=.' "$work/grub.before"; then
        echo 'Another boot selection is pending' >&2
        exit 1
    fi
    stock=$(sed -n 's/^saved_entry=//p' "$work/grub.before")
    [[ $stock =~ ^[0-9a-f]{32}-7\.2\.12-402\.asahi\.fc44\.aarch64\+16k$ ]]
    sudo cat "/boot/loader/entries/$stock.conf" |
        python3 -I "$src/entry.py" >"$b/deepsleep-enabled.conf"
    sudo sha256sum /boot/efi/m1n1/boot.bin | tee "$work/fedora.sha256"
    cat "$b/deepsleep-enabled.conf"
)
```

Inspect the generated title, kernel, initrd and options. Save the **original**
hash and stock ID off the ESP before proceeding. The entry keeps Fedora's
root, splash and tuning options and adds
`rd.deepsleep=1 mem_sleep_default=s2idle apple_sep.xart_guard=2`.

## Install the files and back up Fedora

The next block rejects existing destinations. It keeps the original saved
entry and loader in use while it installs and verifies the payload. Do not
run package updates, `kernel-install` or `update-m1n1` during these steps.

```bash
sudo bash -euo pipefail -s -- "$b" "$k" <<'INSTALL'
b=$1
k=$2
m=/boot/efi/m1n1
bls=/boot/loader/entries/deepsleep-enabled.conf
mods=/usr/lib/modules/$k
gpu=/usr/local/lib64/deepsleep
scripts=(/usr/local/sbin/deepsleep-check /usr/lib/systemd/system-generators/deepsleep
         /usr/lib/systemd/system-generators/deepsleep-audio
         /usr/lib/systemd/user-environment-generators/70-deepsleep)
images=("/boot/vmlinuz-$k" "/boot/config-$k" "/boot/initramfs-$k.img")
mountpoint -q /boot
mountpoint -q /boot/efi
for path in "$m/sleeplyboys-fedora.bin" "$m/deepsleep.next" "$m/boot.bin.next" \
            "$m/boot.bin.new" "$m/ctxr.pin" /boot/efi/aura-try "$bls" "$mods" "$gpu" \
            "${scripts[@]}" "${images[@]}"; do
    if [[ -e $path || -L $path ]]; then echo "Already exists: $path" >&2; exit 1; fi
done
test -s "$b/deepsleep-enabled.conf"
(cd "$b/root" && sha256sum --check --quiet ../files.sha256)
sha256sum --check "$b/../fedora.sha256"
cp "$m/boot.bin" "$m/sleeplyboys-fedora.bin"
sync -f "$m"
cmp "$m/boot.bin" "$m/sleeplyboys-fedora.bin"
umask 022
mkdir -p /usr/local/lib64
for path in "$mods" "$gpu"; do cp -R --no-preserve=ownership "$b/root$path" "$path"; done
for path in "${scripts[@]}"; do install -Dm755 "$b/root$path" "$path"; done
for path in "${images[@]}"; do
    mode=644
    if [[ $path == /boot/initramfs-* ]]; then mode=600; fi
    install -m"$mode" "$b/root$path" "$path"
done
restorecon -R "$mods" "$gpu" "${scripts[@]}" "${images[@]}"
(cd / && sha256sum --check --quiet "$b/files.sha256")
[[ $(modinfo -k "$k" -F vermagic sleeplyboys) == "$k "* ]]
install -m644 "$b/deepsleep-enabled.conf" "$bls"
restorecon "$bls"
cmp "$b/deepsleep-enabled.conf" "$bls"
sync
INSTALL
```

## Activate Aura

**This replaces the shared loader.** The persistent image has no automatic
restore hook. The original Fedora kernel remains selected until you choose
Deepsleep. Have [recovery](#recovery) available offline. If installation
stopped part way, inspect the files before continuing or rebooting.

```bash
sudo bash -euo pipefail -s -- "$b" <<'ACTIVATE'
b=$1
m=/boot/efi/m1n1
mountpoint -q /boot/efi
test ! -e "$m/deepsleep.next"
test ! -L "$m/deepsleep.next"
sha256sum --check "$b/../fedora.sha256"
cmp "$m/boot.bin" "$m/sleeplyboys-fedora.bin"
cmp "$b/deepsleep-enabled.conf" /boot/loader/entries/deepsleep-enabled.conf
grub2-editenv - list | cmp - "$b/../grub.before"
(cd "$b" && sha256sum --check loader.sha256)
echo "25eb7724ea819dfff6c9a3cda47017f9a48f1e769a160865d2ac7985ab197ca4  $b/boot.bin" | sha256sum -c -
cp "$b/boot.bin" "$m/deepsleep.next"
sync -f "$m"
cmp "$b/boot.bin" "$m/deepsleep.next"
grub2-editenv - unset menu_auto_hide
sync -f /boot
mv -f "$m/deepsleep.next" "$m/boot.bin"
sync -f "$m"
cmp "$b/boot.bin" "$m/boot.bin"
grub2-editenv - list
ACTIVATE
```

Restart when ready. Select **Fedora Linux Asahi Remix (7.3.0 Aurora) 44
(Workstation Edition) Deepsleep** in GRUB. Leave the lid open through login.
This installation uses the normal graphical target and GDM. No GRUB
regeneration, first-stage modification or XNU module load is involved.

## Verify the first boot

```bash
uname -r
echo "$XDG_SESSION_TYPE"
glxinfo -B | grep -E 'Accelerated:|OpenGL renderer string'
systemctl is-active deepsleep-ready.service speakersafetyd.service
sudo /usr/local/sbin/deepsleep-check verify
cat /sys/power/mem_sleep
cat /sys/power/suspend_stats/{success,fail}
sudo journalctl -b -u deepsleep-ready.service -u deepsleep-verify.service
```

Expect the pinned release, Wayland, an accelerated Apple M1 Pro renderer,
two active services, a successful verification and `s2idle [deep]`. The GPU
environment applies to GDM and the user session only on the marked kernel.
Check sound with a quiet clip and verify Wi-Fi before testing sleep.

The kernel starts with s2idle selected. The boot service checks the device
tree, resume mailbox, sleep driver, PMU RTC and PM test mode. It loads
`apple_sep` with `keystore_only=1 trusted_keys=0 filevault_api=0` after
checking that the command line supplies `xart_guard=2`. It requires an
open keystore, disabled xART and zero xART writes before selecting deep.
See the [limited attach](https://github.com/aurora-silicon/linux/blob/2a26332f75b4cbea53255e4fb852742fe3d7018a/drivers/soc/apple/sep.rs#L1355-L1367)
and [related reset reports](https://github.com/aurora-silicon/linux/issues/5923).
The sleep service checks the state again before systemd sleep.
If a check fails, inspect the journal. Do not force a full Secure Enclave
attach or bypass the checks with a direct write to /sys/power/state.

### Speaker audio

On this release, the [audio driver](https://github.com/aurora-silicon/linux/blob/2a26332f75b4cbea53255e4fb852742fe3d7018a/sound/soc/apple/macaudio.c#L2225-L2268)
needs an explicit privileged selection of Fedora's speaker protection
interface each time the sound card binds. The mixer can already display that
choice while the daemon still gets EPERM. Headphones can keep working.

The build includes [deepsleep-audio](deepsleep-audio). It adds a pre-start
command to Fedora's udev-activated [speakersafetyd](https://github.com/AsahiLinux/speakersafetyd)
only on the marked J314s kernel. The daemon retains its normal permissions,
thermal model and control of speaker volume. If upgrading an earlier
Deepsleep installation **only for audio**, pause playback, lower the volume
and run the following from the repository root on that boot.

```bash
sudo install -m755 tools/asahi/sleep/deepsleep/deepsleep-audio /usr/lib/systemd/system-generators/ &&
sudo restorecon /usr/lib/systemd/system-generators/deepsleep-audio &&
sudo systemctl daemon-reload &&
sudo systemctl restart speakersafetyd
systemctl show speakersafetyd -p ActiveState -p SubState -p NRestarts -p DropInPaths
sudo journalctl -b -u speakersafetyd -n 15
```

Expect `active`, `running`, a drop-in under /run/systemd/generator and no
restarts. Stop playback if protection fails. Never disable the speaker limits.

### HDMI

Test the built-in port on a fresh boot **before the first deep sleep**.
For a session that needs a monitor, block systemd sleep temporarily with
`sudo systemctl mask --runtime sleep.target`. This also blocks normal lid
sleep. Keep the lid open, and never put the awake Mac in a bag. Undo that
mask with `sudo systemctl unmask --runtime sleep.target` or restart.
Disconnect external displays and docks before testing deep sleep.

```bash
cat /sys/class/drm/card*-HDMI-A-*/status
sudo journalctl -b -k -g 'firmware down until reboot|DP2HDMI HPD|failed to validate DPTX'
```

After deep sleep on OS firmware 13.5 both external controllers reported
`firmware down until reboot`. The built-in HDMI port detected cable insertion
but failed DPTX validation with -5 and stayed disconnected in DRM.
The [13.5 restart path](https://github.com/aurora-silicon/linux/blob/2a26332f75b4cbea53255e4fb852742fe3d7018a/drivers/gpu/drm/apple/dcp.c#L16938-L16949)
excludes external controllers. Reboot before retrying with the same cable.
If it still fails before sleep, check the input and cable and compare the
stock Fedora entry. [USB-C display sleep failures](https://github.com/aurora-silicon/linux/issues/5638)
can also prevent wake. The [27.2 changes](https://github.com/aurora-silicon/linux/pull/6095)
target different firmware.

### Test the lid and choose the default

Save work, unplug, remove docks and external displays, and lock the session.
Check the two suspend counters above. Close the lid for a few minutes and
reopen it. Compare the counters and inspect the latest cycle.

```bash
cat /sys/power/suspend_stats/{success,fail}
sudo journalctl -b -k -g 'PM: suspend|apple-sleep|wake source|EDAC'
sudo journalctl -b -u deepsleep-verify.service -u systemd-suspend.service
```

Look for `PM: suspend entry (deep)`, an increase in `boot object resumes`,
and `PM: suspend exit`. Success should rise by one with no new failures.
If the lid did nothing, inspect `systemd-inhibit --list` and desktop lid
policy. If the Mac rebooted, inspect `sudo journalctl -b -1 -k` instead.

One physical lid test suspended for 364.959 seconds with one success, zero
failures and a 0 → 1 resume count. Battery stayed at 70%. The short test
cannot establish overnight drain. The [Aurora battery driver](https://github.com/aurora-silicon/linux/blob/2a26332f75b4cbea53255e4fb852742fe3d7018a/drivers/power/supply/macsmc-power.c#L743-L766)
already converts the counter to µAh. The original Fedora recorder's raw
mA·s calculation does not apply. PCIe resume warnings and EDAC source 19
messages also occurred. Check peripherals after waking.

To make the verified entry the default, check there is no pending
`next_entry`, then set its BLS file ID. Keep the menu visible.

```bash
sudo grub2-editenv - list
sudo grub2-editenv - set saved_entry=deepsleep-enabled
sudo grub2-editenv - list | grep -Fx saved_entry=deepsleep-enabled
```

This kernel and Mesa tree are outside Fedora's package update process.
Check the loader hash, fallback entry and audio after system updates.
A Fedora loader update can replace Aura. Revalidate the entire combination
before changing kernels, DTBs, firmware, headers or graphics libraries.

## Recovery

**Before GRUB** or if neither entry boots, use macOS or Recovery. Find
the correct Linux ESP with `diskutil list internal` and mount it with
`diskutil mount diskXsY` using the actual partition identifier. Locate its
`m1n1` directory. Confirm the partition and original SHA-256 against your
offline notes. In that directory, run the following with write permission,
substituting the original 64-character hash. Do not use the Aura hash here.

```bash
(
    set -eu
    original='REPLACE_WITH_ORIGINAL_FEDORA_SHA256'
    echo "$original  sleeplyboys-fedora.bin" | shasum -a 256 -c -
    test ! -e fedora.restore
    cp sleeplyboys-fedora.bin fedora.restore
    cmp sleeplyboys-fedora.bin fedora.restore
    sync
    mv -f fedora.restore boot.bin
    sync
    echo "$original  boot.bin" | shasum -a 256 -c -
)
```

Select the original Fedora kernel manually in GRUB. The recovery copy
remains on the ESP. Avoid starting the Aurora entry with the stock loader.

**From Linux**, to undo the fresh installation above, set `work` to the
private directory printed during the build. If either kernel or loader has
since been updated, reconcile the saved entry and hashes before rollback.
The following restores the original default, loader and menu setting.
It disables the added BLS file and leaves the separate kernel, libraries
and inactive generators in place. Do not remove files of a running kernel.

```bash
sudo bash -euo pipefail -s -- "$work" <<'RESTORE'
work=$1
m=/boot/efi/m1n1
bls=/boot/loader/entries/deepsleep-enabled.conf
mountpoint -q /boot/efi
stock=$(sed -n 's/^saved_entry=//p' "$work/grub.before")
[[ $stock =~ ^[0-9a-f]{32}-7\.2\.12-402\.asahi\.fc44\.aarch64\+16k$ ]]
test -s "/boot/loader/entries/$stock.conf"
cmp "$bls" "$work/build/deepsleep-enabled.conf"
test ! -e "$bls.disabled"
original=$(cut -d' ' -f1 "$work/fedora.sha256")
echo "$original  $m/sleeplyboys-fedora.bin" | sha256sum -c -
if ! cmp -s "$m/boot.bin" "$m/sleeplyboys-fedora.bin"; then
    cmp "$m/boot.bin" "$work/build/boot.bin"
fi
grubenv=$(grub2-editenv - list)
if grep -q '^next_entry=.' <<<"$grubenv"; then echo 'Pending GRUB selection' >&2; exit 1; fi
grub2-editenv - set "saved_entry=$stock"
grub2-editenv - list | grep -Fx "saved_entry=$stock"
if ! cmp -s "$m/boot.bin" "$m/sleeplyboys-fedora.bin"; then
    test ! -e "$m/fedora.restore"
    cp "$m/sleeplyboys-fedora.bin" "$m/fedora.restore"
    sync -f "$m"
    cmp "$m/fedora.restore" "$m/sleeplyboys-fedora.bin"
    mv -f "$m/fedora.restore" "$m/boot.bin"
    sync -f "$m"
fi
sha256sum --check "$work/fedora.sha256"
mv "$bls" "$bls.disabled"
if grep -q '^menu_auto_hide=' "$work/grub.before"; then
    grub2-editenv - set "$(grep '^menu_auto_hide=' "$work/grub.before")"
fi
sync
RESTORE
```

Reboot into stock Fedora and verify the running release. Once the stock
kernel is running, the Deepsleep generators produce no units or GPU settings.
