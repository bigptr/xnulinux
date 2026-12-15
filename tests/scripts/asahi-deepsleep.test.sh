#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
cd "$(dirname "$0")/../../tools/asahi/sleep/deepsleep" || exit 1
python3 -B - <<'PY'
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import entry
import stage

ROOT = "root=UUID=aaaaaaaa-0000-4000-8000-aaaaaaaaaaaa"
STOCK = f"""title Fedora Linux Asahi Remix ({entry.FEDORA}) 44 (Workstation Edition)
version {entry.FEDORA}
linux /vmlinuz-{entry.FEDORA}
initrd /initramfs-{entry.FEDORA}.img $tuned_initrd
options {ROOT} ro rootflags=subvol=root rhgb quiet rootflags=subvol=root $tuned_params
grub_users $grub_users
grub_arg --unrestricted
"""


class EntryTest(unittest.TestCase):
    def test_clone(self):
        result = entry.render(STOCK, ROOT)
        self.assertIn("title Fedora Linux Asahi Remix (7.3.0 Aurora) 44 (Workstation Edition) Deepsleep\n", result)
        self.assertIn(f"initrd /initramfs-{entry.KERNEL}.img $tuned_initrd\n", result)
        self.assertIn(f"linux /vmlinuz-{entry.KERNEL}\n", result)
        self.assertNotIn(entry.FEDORA, result)
        self.assertIn(STOCK.splitlines()[4] + " " + entry.EXTRA + "\n", result)
        self.assertEqual(result.splitlines()[-2:], STOCK.splitlines()[-2:])

    def test_refuse_changed_boot(self):
        for bad in ("initrd /other", "devicetree /override", "options ro", "efi /other"):
            with self.assertRaises(ValueError):
                entry.render(STOCK + bad, ROOT)
        for bad in ("quiet rd.deepsleep=1", "systemd.mask=sleep.target", "rd.luks.uuid=custom"):
            with self.assertRaises(ValueError):
                entry.render(STOCK.replace("quiet", bad), ROOT)
        with self.assertRaises(ValueError):
            entry.render(STOCK, "root=other")

    def test_dracut_edits_require_unique_match(self):
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "module"
            for text in ("other", "old old"):
                file.write_text(text)
                with self.assertRaises(SystemExit):
                    stage.replace_once(file, "old", "new")
                self.assertEqual(file.read_text(), text)
            file.write_text("old")
            stage.replace_once(file, "old", "new")
            self.assertEqual(file.read_text(), "new")


class BootTest(unittest.TestCase):
    def test_generators(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "env").write_text("TEST=1\n")
            for name in ("deepsleep", "70-deepsleep", "deepsleep-audio"):
                script = Path(name).read_text()
                for path, fake in (("/proc/cmdline", "cmdline"), ("/proc/device-tree/compatible", "model"),
                                   ("/etc/initrd-release", "initrd"), ("/usr/local/lib64/deepsleep/graphics.env", "env")):
                    script = script.replace(path, fake)
                script = script.replace("uname -r", "cat release")
                # Use a text fixture for the NUL-delimited device tree on non-GNU grep.
                script = script.replace("grep -zFxq", "grep -Fxq")
                (work / "model").write_text("apple,j314s\n")
                out = work / "out"
                out.mkdir(exist_ok=True)
                def run(kernel, args):
                    (work / "release").write_text(kernel)
                    (work / "cmdline").write_text(args)
                    return subprocess.run(["sh", "-c", script, name, "out"], cwd=work, check=True,
                                          text=True, stdout=subprocess.PIPE).stdout
                for kernel, args in ((entry.FEDORA, entry.EXTRA), (entry.KERNEL, "rd.deepsleep=10"),
                                     (entry.KERNEL, "xrd.deepsleep=1"), (entry.KERNEL, "quiet")):
                    self.assertEqual(run(kernel, args), "")
                    self.assertFalse(list(out.iterdir()))
                if name == "deepsleep-audio":
                    (work / "model").write_text("apple,j316s\n")
                    run(entry.KERNEL, entry.EXTRA)
                    self.assertFalse(list(out.iterdir()))
                    (work / "model").write_text("apple,j314s\n")
                env = run(entry.KERNEL, "ro " + entry.EXTRA)
                if name == "70-deepsleep":
                    self.assertEqual(env, "TEST=1\n")
                elif name == "deepsleep-audio":
                    unit = (out / "speakersafetyd.service.d/70-deepsleep.conf").read_text()
                    self.assertIn('ExecStartPre=+/usr/bin/amixer -q -c AppleJ314 cset '
                                  '"name=Speaker Protection Interface" "Speaker Volume Unlock"', unit)
                else:
                    self.assertTrue((out / "multi-user.target.wants/deepsleep-ready.service").is_file())
                    self.assertTrue((out / "sleep.target.requires/deepsleep-verify.service").is_file())
                    self.assertTrue((out / "gdm.service.d/70-deepsleep.conf").is_file())
                out.rename(work / name)

    def test_sleep_guard(self):
        main = runpy.run_path("deepsleep-check")["main"]
        with patch.dict(main.__globals__) as scope:
            self.assertEqual(scope["KERNEL"], entry.KERNEL)
            with tempfile.TemporaryDirectory() as tmp:
                mode = Path(tmp) / "mem_sleep"
                mode.write_text("[s2idle] deep")
                scope.update(MODE=mode, platform=lambda: None, prepare_sep=lambda: None,
                             read=lambda p: entry.EXTRA if p == "/proc/cmdline" else p.read_text())
                scope["limited"] = lambda: scope["check"](False, "policy denied")
                with self.assertRaisesRegex(RuntimeError, "policy denied"):
                    main(["prepare"])
                self.assertEqual(mode.read_text(), "[s2idle] deep")
                scope["limited"] = lambda: None
                with self.assertRaisesRegex(RuntimeError, "not selected"):
                    main(["verify"])
                mode.write_text("s2idle [deep]")
                main(["verify"])

    def test_no_sep_load_with_unexpected_policy(self):
        prepare = runpy.run_path("deepsleep-check")["prepare_sep"]
        with patch.object(Path, "exists", return_value=False), \
                patch.object(subprocess, "check_output", return_value="insmod /apple-sep.ko xart_guard=0"), \
                patch.object(subprocess, "run") as load:
            with self.assertRaisesRegex(RuntimeError, "settings"):
                prepare()
            load.assert_not_called()


unittest.main()
PY
