#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Build the J314s payload in an existing private working directory.
set -euo pipefail
src=$(realpath "$(dirname "$0")")
work=$(realpath "${1:?usage: build.sh WORKDIR}")
[[ $EUID != 0 ]] || { echo "Build as an ordinary user." >&2; exit 1; }
[[ $work != *[[:space:]]* ]] || { echo "Use a work path without whitespace." >&2; exit 1; }
cd "$work"
umask 022
k=7.3.0-2a26332f75b4-49337344392.1-aurora-edge
linux=https://github.com/aurora-silicon/linux/releases/download/aurora-edge
fedora=https://github.com/aurora-silicon/fedora-aurora/releases/download/testing-20261211.2
key=https://raw.githubusercontent.com/aurora-silicon/fedora-aurora/3f4ce5ecb5c3ed313380159cdb77535706db735b/keys
mkdir -p downloads
(
    cd downloads
    while read -r digest file; do
        [[ $digest == '#' ]] && continue
        case "$file" in
            RPM-GPG-KEY-aurora) base=$key ;;
            *.rpm) base=$fedora ;;
            *) base=$linux ;;
        esac
        if [[ ! -e $file ]]; then
            curl --proto '=https' --fail --location --show-error --silent -o "$file.part" "$base/$file"
            mv "$file.part" "$file"
        fi
    done < "$src/inputs.sha256"
    sha256sum --check --strict "$src/inputs.sha256"
)

# Never import the testing key into the host RPM database. Only unpack pinned inputs.
mkdir build
cd build
mkdir rpmdb packages headers module root root/boot root/usr tmp conf
export TMPDIR=$PWD/tmp
input=$work/downloads
rpmkeys --dbpath "$PWD/rpmdb" --import "$input/RPM-GPG-KEY-aurora"
while read -r digest file; do
    [[ $file == *.rpm ]] || continue
    rpmkeys --dbpath "$PWD/rpmdb" --checksig --verbose "$input/$file" > "$file.check"
    grep -F 'key fingerprint: d6c974933c41aace00ae3c4591b639b8c6a77ac1: OK' "$file.check"
    rpm2cpio "$input/$file" | (cd packages && cpio -id --quiet --no-absolute-filenames)
done < "$src/inputs.sha256"

mods=usr/lib/modules/$k
tar --zstd -xf "$input/modules-$k.tar.zst" -C root/usr
ln -s usr/lib root/lib
mkdir -p "root/$mods/dtb" "root/$mods/extra"
tar --zstd -xf "$input/dtbs-$k.tar.zst" -C "root/$mods/dtb"
gzip -dc "$input/Image-$k.gz" > "root/boot/vmlinuz-$k"
cp "$input/config-$k" "root/boot/config-$k"
tar --zstd -xf "$input/linux-aurora-edge-bin-headers-7.3.0_aurora_edge-1797266293-aarch64.pkg.tar.zst" -C headers
kdir=$PWD/headers/$mods/build
grep -Fx "$k" "$kdir/include/config/kernel.release"
make -C "$kdir" M="$src/../module" MO="$PWD/module" LLVM=1 W=1 modules
[[ $(modinfo -F vermagic module/sleeplyboys.ko) == "$k "* ]] || { echo "Wrong module release" >&2; exit 1; }
install -m644 module/sleeplyboys.ko "root/$mods/extra/"
depmod -b "$PWD/root" "$k"
modprobe -d "$PWD/root" -S "$k" --show-depends sleeplyboys

# Keep the GPU stack out of the normal search path and of the stock Fedora session.
lib=packages/usr/lib64
gpu=root/usr/local/lib64/deepsleep
mkdir -p "$gpu"/{dri,gbm}
for so in libEGL_mesa.so.0 libGLX_mesa.so.0 libgbm.so.1 libgallium-26.3.0-devel.so libvulkan_asahi.so; do
    install -m755 "$lib/$so" "$gpu/$so"
done
install -m755 "$lib/gbm/dri_gbm.so" "$gpu/gbm/"
for driver in apple aurora asahi swrast kms_swrast zink; do
    install -m755 "$lib/dri/${driver}_dri.so" "$gpu/dri/"
done
sed 's|/usr/lib64/libvulkan_asahi.so|/usr/local/lib64/deepsleep/libvulkan_asahi.so|' \
    packages/usr/share/vulkan/icd.d/asahi_icd.aarch64.json > "$gpu/asahi.json"
grep -F '/usr/local/lib64/deepsleep/libvulkan_asahi.so' "$gpu/asahi.json"
cat > "$gpu/graphics.env" <<'ENV'
LD_LIBRARY_PATH=/usr/local/lib64/deepsleep
GBM_BACKENDS_PATH=/usr/local/lib64/deepsleep/gbm
LIBGL_DRIVERS_PATH=/usr/local/lib64/deepsleep/dri
VK_ADD_DRIVER_FILES=/usr/local/lib64/deepsleep/asahi.json
ENV
install -Dm755 "$src/deepsleep-check" root/usr/local/sbin/deepsleep-check
install -Dm755 "$src/deepsleep" root/usr/lib/systemd/system-generators/deepsleep
install -Dm755 "$src/deepsleep-audio" root/usr/lib/systemd/system-generators/deepsleep-audio
install -Dm755 "$src/70-deepsleep" root/usr/lib/systemd/user-environment-generators/70-deepsleep

# Use a private dracut tree, including only Aurora's vendor firmware hooks.
cp -a /usr/lib/dracut dracut
cp -a packages/usr/lib/dracut/modules.d/{91kernel-modules-aurora,99aurora-firmware} dracut/modules.d/
export dracutbasedir=$PWD/dracut SLEEP_STAGE=$PWD/packages DRACUT_LDCONFIG=$src/init-ldconfig
python3 -I "$src/stage.py" "$k"
dracut --no-hostonly --no-hostonly-cmdline --no-hostonly-i18n \
    --conf /dev/null --confdir "$PWD/conf" --tmpdir "$TMPDIR" \
    --kmoddir "$PWD/root/$mods" --kver "$k" --zstd \
    --omit 'asahi-firmware kernel-modules-asahi' \
    --modules 'systemd systemd-initrd systemd-journald systemd-modules-load systemd-tmpfiles systemd-udevd dracut-systemd base bash fs-lib kernel-modules-aurora aurora-firmware rootfs-block btrfs udev-rules initqueue shutdown terminfo' \
    --add-drivers 'nvme-apple apple-sart vfat nls_iso8859-1 nls_cp437 macsmc-power macsmc-input rtc-macsmc' \
    "$PWD/root/boot/initramfs-$k.img"
lsinitrd "root/boot/initramfs-$k.img" > initramfs.list
for part in nvme-apple.ko apple-sart.ko load-aurora-firmware.sh install-aurora-firmware.sh ld.so.cache; do
    grep -F "$part" initramfs.list
done
if grep -F 'load-asahi-firmware.sh' initramfs.list; then
    echo 'Conflicting firmware hooks' >&2
    exit 1
fi
(cd root && find boot usr -type f -print0 | sort -z | xargs -0 sha256sum) > files.sha256
sha256sum boot.bin > loader.sha256
echo "Staged $k under $PWD. No boot files installed."
