#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On Fedora arm64. All module insertion and PM calls happen inside QEMU TCG.
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd)
image=$(realpath "${1:?uncompressed arm64 Image}")
module=$(realpath "${2:?sleeplyboys.ko}")
build=$(realpath "${3:?matching prepared kernel build tree}")
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir -p root/{lib,lib64,dev,sys}
cp -L /lib/ld-linux-aarch64.so.1 root/lib/
cp -L /lib64/libc.so.6 root/lib64/
cp "$module" root/sleeplyboys.ko
gcc -O2 -Wall -Werror "$src/init.c" -o root/init
vm=(qemu-system-aarch64 -machine virt,gic-version=3 -cpu max -accel tcg -smp 2 -m 1536M
    -display none -nodefaults -serial stdio -nic none -monitor none -no-reboot)
"${vm[@]}" -machine dumpdtb=raw.dtb
# Repack the dump without QEMU's padding before passing it back as an external DTB.
dtc -q -I dtb -O dts -o virt.dts raw.dtb
sed 's/compatible = "linux,dummy-virt";/compatible = "apple,j314s", "apple,t6000", "linux,dummy-virt";/' \
    virt.dts > j314s.dts
boards=(virt j314s)
# Only Fedora's kernel lacks the built-in apple-sleep driver. Use the
# virtual PL031 for the alarmtimer role and a driver that always refuses.
if ! grep -qx 'CONFIG_APPLE_SOC_SLEEP=y' "$build/.config"; then
    mkdir fixture
    cp "$src/refuse.c" fixture/
    echo 'obj-m := refuse.o' > fixture/Kbuild
    make -s -C "$build" M="$tmp/fixture" modules
    cp fixture/refuse.ko root/
    sed -e 's/"apple,t6000", "linux,dummy-virt"/"apple,t6000", "linux,dummy-virt", "test,sleeplyboys-only"/' \
        -e 's/"arm,pl031", "arm,primecell";/"arm,pl031", "arm,primecell", "apple,t6000-pmu-rtc"; wakeup-source;/' \
        -e 's/chosen {/sleep-fixture { compatible = "test,sleeplyboys", "apple,t6000-sleep"; }; chosen { aurora,s2r-mailbox = <0 1>;/' \
        j314s.dts > fixture.dts
    boards+=(fixture)
fi
(cd root && find . | cpio -o -H newc --quiet) > initramfs
for board in "${boards[@]}"; do
    dtc -q -I dts -O dtb -o guest.dtb "$board.dts"
    echo "Testing $board"
    timeout 60s "${vm[@]}" -kernel "$image" -dtb guest.dtb -initrd initramfs \
        -append "console=ttyAMA0 panic=-1 rdinit=/init -- $board" 2>&1 | tee console
    grep -q 'SLEEPLYBOYS PASS' console
    if [[ $board == fixture ]]; then
        [[ $(grep -c 'fixture reached platform entry' console) == 2 ]]
    fi
done
