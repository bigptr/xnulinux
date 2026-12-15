# SPDX-License-Identifier: GPL-2.0-only
"""Prepare the private dracut tree and validate the uninstalled J314s loader."""
import gzip
from pathlib import Path
import sys


def replace_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"Unexpected dracut input in {path}. Review the staging paths.")
    path.write_text(text.replace(old, new))


def main(release):
    sys.path.insert(0, str(Path("packages/usr/libexec/aurora").resolve()))
    import bootchain

    updater = bootchain.Update()
    if updater.board() != "apple,j314s":
        raise SystemExit("This build only covers the J314s.")
    if any(line.partition("#")[0].strip() for line in Path("/etc/m1n1.conf").read_text().splitlines()):
        raise SystemExit("Review /etc/m1n1.conf overrides before composing the loader.")
    parts = Path("packages/usr/lib/aurora-boot")
    aura = (parts / "aura.bin").read_bytes()
    dtb = (Path("root/usr/lib/modules") / release / "dtb/apple/t6000-j314s.dtb").read_bytes()
    uboot = (parts / "u-boot-nodtb.bin").read_bytes()
    payload = aura + dtb + gzip.compress(uboot, mtime=0)
    updater.verify_stage2(payload, len(aura))
    if bootchain.stage2_dtbs(payload) != [dtb] or gzip.decompress(payload[len(aura) + len(dtb):]) != uboot:
        raise SystemExit("Stage 2 read-back failed")
    Path("boot.bin").write_bytes(payload)

    # Dracut 108 resolves /lib/modules before checking --kmoddir. This kernel
    # is deliberately absent from the host while preparing the new image.
    replace_once(Path("dracut/dracut-init.sh"),
                 'srcmods="$(realpath -e "${dracutsysrootdir-}/lib/modules/$kernel")"',
                 'srcmods="${drivers_dir:?missing --kmoddir}"')
    replace_once(Path("dracut/modules.d/99aurora-firmware/module-setup.sh"),
                 '${dracutsysrootdir}${aurorafwdir}', '${SLEEP_STAGE}${aurorafwdir}')


if __name__ == "__main__":
    main(sys.argv[1])
