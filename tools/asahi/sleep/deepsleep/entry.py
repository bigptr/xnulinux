# SPDX-License-Identifier: GPL-2.0-only
"""Derive a separate BLS entry from the tested Fedora Asahi Workstation entry."""
from pathlib import Path
import re
import sys

FEDORA = "7.2.12-402.asahi.fc44.aarch64+16k"
KERNEL = "7.3.0-2a26332f75b4-49337344392.1-aurora-edge"
EXTRA = "rd.deepsleep=1 mem_sleep_default=s2idle apple_sep.xart_guard=2"


def render(source, cmdline):
    fields = {}
    for line in source.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        key, _, value = line.partition(" ")
        if key not in {"title", "version", "linux", "initrd", "options", "grub_users",
                       "grub_arg", "grub_class", "class"}:
            raise ValueError(f"Review custom BLS field {key!r}")
        if key in fields or not value.strip():
            raise ValueError(f"Unexpected BLS field {key!r}")
        fields[key] = value.strip()

    if (fields.get("version") != FEDORA or fields.get("linux") != f"/vmlinuz-{FEDORA}"
            or fields.get("title") != f"Fedora Linux Asahi Remix ({FEDORA}) 44 (Workstation Edition)"):
        raise ValueError("Expected the stock Fedora Asahi 44 Workstation kernel and title")
    initrd = fields.get("initrd", "").split()
    if initrd[:1] != [f"/initramfs-{FEDORA}.img"] or initrd[1:] not in ([], ["$tuned_initrd"]):
        raise ValueError("Unexpected Fedora initramfs")
    options = fields.get("options", "").split()
    roots = [opt for opt in options if re.fullmatch(r"root=UUID=[a-fA-F0-9-]+", opt)]
    if len(roots) != 1 or roots[0] not in cmdline.split():
        raise ValueError("Fedora root does not match this boot")
    if not {"ro", "rootflags=subvol=root"} <= set(options):
        raise ValueError("Expected the Fedora Btrfs root subvolume")
    if set(options) - {roots[0], "ro", "rootflags=subvol=root", "rhgb", "quiet", "$tuned_params"}:
        raise ValueError("Review custom Fedora kernel options first")

    fields["title"] = fields["title"].replace(FEDORA, "7.3.0 Aurora") + " Deepsleep"
    fields["version"] = KERNEL
    fields["linux"] = f"/vmlinuz-{KERNEL}"
    fields["initrd"] = fields["initrd"].replace(FEDORA, KERNEL)
    fields["options"] += " " + EXTRA
    return "".join(f"{key} {value}\n" for key, value in fields.items())


if __name__ == "__main__":
    try:
        sys.stdout.write(render(sys.stdin.read(), Path("/proc/cmdline").read_text()))
    except ValueError as error:
        sys.exit(str(error))
