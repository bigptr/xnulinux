#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
cd "$(dirname "$0")/../../tools/asahi/sleep" || exit 1
python3 -B - <<'PY'
import io
import json
import lzma
import os
import runpy
import struct
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import idle
import linux
import macos
import replay


class IdleTest(unittest.TestCase):
    def test_zboot_bounds(self):
        header = b"MZ\0\0zimg" + struct.pack("<II", 16, 4)
        self.assertEqual(idle.payload(header + b"dataextra"), b"data")
        for image in (header[:-1], header + b"bad", bytes(16)):
            with self.assertRaises(ValueError):
                idle.payload(image)

    def test_text_and_idle_offsets(self):
        image = bytes(56) + b"ARM\x64" + bytes(20)
        symbols = ("1000 T _text\n1010 t apple_cpu_deep_wfi\n"
                   "1020 t apple_enter_idle\n1040 D _etext\n")
        self.assertEqual(idle.text_ranges(image, symbols), (image[:64], 16, 32))
        with self.assertRaises(ValueError):
            idle.text_ranges(image, symbols.replace("1040", "1080"))
        with self.assertRaises(ValueError):
            idle.text_ranges(bytes(80), symbols)

    def test_register_accesses(self):
        # Different operand registers, an unrelated register and an unaligned match.
        text = struct.pack("<5I", 0xd53df500, 0xd51df51f, 0xd53df605, 0xd51df60a, 0xd51df520)
        text += b"\0" + text[:4]
        self.assertEqual(list(idle.accesses(text)), [
            ("CYC_OVRD", "read", [0]), ("CYC_OVRD", "write", [4]),
            ("ACC_OVRD", "read", [8]), ("ACC_OVRD", "write", [12]),
        ])


    def test_boot_chain(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tree = root / "firmware/devicetree/base"
            for prop in ("compatible", "chosen/asahi,iboot2-version", "chosen/asahi,os-fw-version",
                         "chosen/asahi,m1n1-stage1-version",
                         "chosen/asahi,m1n1-stage2-version", "chosen/u-boot,version"):
                (tree / prop).parent.mkdir(parents=True, exist_ok=True)
                (tree / prop).write_bytes(b"one\0two\0")
            for prop in ("power/mem_sleep", "devices/system/cpu/cpuidle/current_driver"):
                (root / prop).parent.mkdir(parents=True, exist_ok=True)
                (root / prop).write_text("test\n")
            for i in (0, 1):
                cpu = tree / f"cpus/cpu@{i}"
                cpu.mkdir(parents=True)
                (cpu / "enable-method").write_bytes(b"spin-table\0")
                (cpu / "cpu-release-addr").write_bytes(i.to_bytes(8, "big"))
            modules = root / "modules"
            modules.write_text("test_module 1 0 - Live 0\n")
            module = root / "test-module.ko.xz"
            data = bytearray(64)
            data[:6] = b"\x7fELF\x02\x01"
            data[16:20] = b"\x01\x00\xb7\x00"
            module.write_bytes(lzma.compress(data + struct.pack("<I", 0xd51df600)))
            output = io.StringIO()
            with patch.object(idle, "M1N1", modules), patch.object(idle, "UBOOT", modules), \
                 patch.object(idle.subprocess, "check_output", return_value=f"{module}\n") as lookup, \
                 redirect_stdout(output):
                idle.boot_chain(b"data", "", root, modules)
                lookup.assert_called_once_with(["modinfo", "-F", "filename", "test_module"], text=True)
                self.assertIn("compatible  one two", output.getvalue())
                self.assertIn("zero cpu-release-addr  cpu@0\n", output.getvalue())
                self.assertIn("test_module +0x40  ACC_OVRD write", output.getvalue())
                self.assertIn("apple,t6000-sleep node enabled  False", output.getvalue())
                (tree / "sleep").mkdir()
                (tree / "sleep/compatible").write_bytes(b"apple,t6000-sleep\0")
                (tree / "chosen/aurora,s2r-mailbox").write_bytes(bytes(8))
                idle.boot_chain(b"data", "CONFIG_APPLE_SOC_SLEEP=y\n", root, modules)
                self.assertIn("aurora,s2r-mailbox present  True", output.getvalue())
                self.assertIn("apple,t6000-sleep node enabled  True", output.getvalue())
                self.assertIn("in installed config  True", output.getvalue())
                module.write_bytes(lzma.compress(bytes(64)))
                with self.assertRaisesRegex(ValueError, "arm64 kernel module"):
                    idle.boot_chain(b"data", "", root, modules)
                lookup.return_value = ""
                with self.assertRaisesRegex(ValueError, "one file per loaded module"):
                    idle.boot_chain(b"data", "", root, modules)
                (cpu / "cpu-release-addr").write_bytes(b"")
                with self.assertRaisesRegex(ValueError, "cpu-release-addr"):
                    idle.boot_chain(b"data", "", root, modules)


class ReplayTest(unittest.TestCase):
    def test_unknown_code(self):
        with self.assertRaisesRegex(ValueError, "unrecognized XNU"):
            replay.fragments(bytes(108), b"", b"")

    def test_traps(self):
        words = [0xd53df509, 0xd51df509, 0xd53df500]
        records = [struct.pack("<IIQ", i * 4, word, value)
                   for i, (word, value) in enumerate(zip(words, (0, 17, 17)))]
        trace = b"".join(records) + replay.DONE
        self.assertEqual(replay.decode(trace, words, 0, 0), [
            (0, "CYC_OVRD", "read", 0), (4, "CYC_OVRD", "write", 17),
            (8, "CYC_OVRD", "read", 17),
        ])
        for bad in (trace[:-1], bytes(8) + trace, records[2] + replay.DONE,
                    struct.pack("<IIQ", 4, words[0], 0) + replay.DONE):
            with self.assertRaises(ValueError):
                replay.decode(bad, words, 0, 0)

    def test_tcg_only(self):
        words = [0xd53df601, replay.WFI]
        data = struct.pack("<IIQ", 0, words[0], 19) + replay.DONE
        with patch.object(replay.subprocess, "run") as build, \
             patch.object(replay.subprocess, "check_output", return_value=data) as qemu:
            self.assertEqual(replay.run(words, 0, 1, 0, 19), [(0, "ACC_OVRD", "read", 19)])
        source = build.call_args_list[0][1]["input"]
        self.assertTrue(source.endswith(".inst 0xd53df601\nb done\n"))
        command = qemu.call_args[0][0]
        self.assertEqual(command[command.index("-accel") + 1], "tcg")
        self.assertNotIn("-drive", command)

    def test_compare(self):
        cases = [("XNU deep", [0xd53df601, 0xd51df601, 0xd53df509, 0xd51df509], 0, 1),
                 ("m1n1 deep", [0xd53df600, 0xd51df600, 0xd53df500, 0xd51df500], 0, 1)]
        events = [(0, "ACC_OVRD", "read", 0), (4, "ACC_OVRD", "write", 2),
                  (8, "CYC_OVRD", "read", 0), (12, "CYC_OVRD", "write", 1)]
        with patch.object(replay, "run", return_value=events) as run, redirect_stdout(io.StringIO()):
            replay.compare(cases, 0, 0)
            run.side_effect = [events, events[:3] + [(12, "CYC_OVRD", "write", 0)]]
            with self.assertRaisesRegex(ValueError, "events differ"):
                replay.compare(cases, 0, 0)
            run.side_effect = [events[1:]]
            with self.assertRaisesRegex(ValueError, "unexpected register events"):
                replay.compare(cases, 0, 0)


class SleepTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.hv = Mock(adt={"/chosen": SimpleNamespace(chip_id=0x6000),
                            "/arm-io/smc": SimpleNamespace(get_reg=lambda i: (0x290400000, 0x10000))})

    def test_macos(self):
        path = self.root / "capture"
        with patch.dict("os.environ", SLEEP_TRACE=str(path)):
            script = runpy.run_path("macos.py", init_globals={"hv": self.hv}, run_name="<hv_script>")
            self.addCleanup(script["sleep_trace"].close)
            with self.assertRaises(FileExistsError):
                runpy.run_path("macos.py", init_globals={"hv": self.hv}, run_name="<hv_script>")
        self.assertEqual(self.hv.add_tracer.call_count, 5)
        for call in self.hv.add_tracer.call_args_list:
            zone, ident = call.args
            write = zone.start != 0x290408830
            self.assertIsNone(call.kwargs["read" if write else "write"])
            callback = call.kwargs["write" if write else "read"]
            flags = SimpleNamespace(CPU=3, WRITE=write, MULTI=0, WIDTH=2)
            callback(SimpleNamespace(flags=flags, addr=zone.start, data=7), block=call.kwargs["block"])
        rows = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual([r["block"] for r in rows], ["pmgr", "fabric", "dcs", "smc_tx", "smc_rx"])
        self.assertEqual(rows[-1]["op"], "read")
        self.assertEqual(rows[2]["width"], 4)
        self.assertEqual(rows[2]["addr"], "0x28e20c800")

    def test_other_chip(self):
        self.hv.adt["/chosen"].chip_id = 0x8103
        with self.assertRaises(ValueError):
            macos.install(self.hv, io.StringIO())
        self.hv.add_tracer.assert_not_called()

    def test_invalid_captures(self):
        before = dict(success=0, fail=0)
        after = dict(success=1, fail=0)
        trace = "suspend_resume: misc_suspend: misc_resume:"
        stats = {"cpu0": "overrun: 0"}
        linux.validate(before, after, trace, stats)
        for end, text, counters in [(before, trace, stats), (after, "", stats),
                                    (after, trace, {"cpu0": "overrun: 2"})]:
            with self.assertRaises(ValueError):
                linux.validate(before, end, text, counters)

    def test_control_error(self):
        with patch.object(Path, "open", side_effect=OSError(22, "Invalid argument")):
            with self.assertRaisesRegex(OSError, "trace_clock rejected 'boot'"):
                linux.control(self.root / "trace_clock", "boot")

    def test_probe_append_without_seek(self):
        read_fd, write_fd = os.pipe()
        self.addCleanup(os.close, read_fd)
        with patch.object(os, "open", return_value=write_fd) as opened:
            linux.append(self.root / "kprobe_events", "-:group/event")
        opened.assert_called_once_with(self.root / "kprobe_events", os.O_WRONLY | os.O_APPEND)
        self.assertEqual(os.read(read_fd, 128), b"-:group/event\n")

    def test_discover_services(self):
        for name in ("las.0.auto", "als.1.auto"):
            device = self.root / name
            device.mkdir()
            (device / "modalias").write_text("of:N" + name.split(".")[0])
        (self.root / "las.0.auto/driver").symlink_to(self.root)
        (self.root / "trace").write_text(
            'aop_service: (of_device_modalias+0x0/0x10) device="las.0.auto" ep=36 channel=11\n'
            'aop_service: (of_device_modalias+0x0/0x10) device="als.1.auto" ep=35 channel=4\n')
        with patch.object(linux, "AOP", self.root), patch.object(linux, "control") as control, \
             patch.object(linux, "append") as append:
            self.assertEqual(linux.discover_services(self.root, "test"),
                             {"las.0.auto": {"ep": 36, "channel": 11, "bound": True},
                              "als.1.auto": {"ep": 35, "channel": 4, "bound": False}})
        self.assertEqual(append.call_args.args[1], "-:test/aop_service")
        control.assert_any_call(self.root / "events/test/aop_service/filter", f"common_pid == {os.getpid()}")
        control.assert_any_call(self.root / "events/test/aop_service/enable", "0")

    def test_invalid_services(self):
        with self.assertRaisesRegex(ValueError, "discovery failed"):
            linux.service_map("", ["als.1.auto"])
        with self.assertRaisesRegex(ValueError, "Unexpected AOP"):
            linux.service_map('aop_service: (probe) device="als.1.auto" ep=0 channel=0', ["als.1.auto"])

    def test_suspend_only(self):
        start, end = "machine_suspend[1] begin\n", "machine_suspend[1] end\n"
        irq = "irq_handler_entry: irq=72 name=293408000.mbox-recv\n"
        msg = "88.2: aop_rx: (apple_rtkit_rx+0x0/0xf0) irq=72 ep=35 opcode=0x85\n"
        services = {"als.1.auto": {"ep": 35, "channel": 5}}
        with redirect_stdout(io.StringIO()) as out:
            linux.report_aop(msg + start + irq + msg + msg.replace("88.2", "88.581").replace("0x85", "133") + end + irq, services, 72)
        self.assertIn("IRQs 1, messages 2", out.getvalue())
        self.assertIn("endpoint 0x23, opcode 0x85: 2 (als.1.auto)", out.getvalue())
        self.assertIn("median interval 381.0 ms", out.getvalue())
        with self.assertRaisesRegex(ValueError, "without RTKit"), redirect_stdout(io.StringIO()):
            linux.report_aop(start + irq + end, services, 72)

    def test_shared_or_unmapped_endpoint(self):
        services = {"als.1.auto": {"ep": 35, "channel": 5}, "las.0.auto": {"ep": 35, "channel": 6}}
        trace = """machine_suspend[1] begin
          88.2: aop_rx: (apple_rtkit_rx+0x0/0xf0) irq=72 ep=35 opcode=133
          88.3: aop_rx: (apple_rtkit_rx+0x0/0xf0) irq=72 ep=42 opcode=133
          machine_suspend[1] end"""
        with redirect_stdout(io.StringIO()) as out:
            linux.report_aop(trace, services, 72)
        self.assertIn("(als.1.auto, las.0.auto)", out.getvalue())
        self.assertIn("endpoint 0x2a, opcode 0x85: 1 (unmapped)", out.getvalue())

    def test_power_window(self):
        def sample(boot, mono, counter):
            return dict(boot_ns=boot * 10**9, mono_ns=mono * 10**9,
                        charge_counter_raw=counter, voltage_uv=12000000, ac=0)
        samples = [sample(0, 0, -500), sample(1, 1, -1500),
                   sample(101, 2, -11500), sample(102, 3, -12500)]
        with patch.object(linux, "snapshot", side_effect=samples), \
             patch.object(linux.select, "select", side_effect=[([], [], []), ([], [], []), ([1], [], [])]), \
             patch.object(linux.sys, "stdin", io.StringIO("\n")), redirect_stdout(io.StringIO()) as out:
            linux.power_window(linux.wait_for_cycle())
        self.assertIn("100.00 s including 1.00 s awake", out.getvalue())
        self.assertIn("1.20 W", out.getvalue())
        for updated in (dict(ac=1), dict(charge_counter_raw=-10)):
            with redirect_stdout(io.StringIO()) as out:
                linux.power_window([samples[1], dict(samples[2], **updated)])
            self.assertIn("No discharge estimate", out.getvalue())

    def test_check(self):
        (self.root / "instances").mkdir()
        with patch.object(linux, "TRACE", self.root), patch.object(linux, "control") as control, \
             patch.object(linux, "append") as append, \
             patch.object(linux, "aop_irq", return_value=72), \
             patch.object(linux, "discover_services", return_value={}), \
             patch.object(linux, "snapshot", side_effect=AssertionError("unexpected capture")):
            linux.capture(None)
        self.assertIn("irq == 72", [c.args[1] for c in control.call_args_list if c.args[0].name == "filter"])
        self.assertEqual(list((self.root / "instances").iterdir()), [])
        writes = [c.args[1] for c in control.call_args_list if c.args[0].name == "tracing_on"]
        self.assertEqual(writes, ["0"])
        triggers = [(c.args[0].parent.name, c.args[1]) for c in append.call_args_list
                    if c.args[0].name == "trigger"]
        expected = [("misc_suspend", "enable_event:irq:irq_handler_entry"),
                    ("misc_suspend", "enable_event:timer:hrtimer_expire_entry"),
                    ("misc_resume", "disable_event:irq:irq_handler_entry"),
                    ("misc_resume", "disable_event:timer:hrtimer_expire_entry")]
        self.assertEqual(triggers, expected + [(m, "!" + cmd) for m, cmd in reversed(expected)])
        probes = [c.args[1] for c in append.call_args_list if c.args[0].name == "kprobe_events"]
        self.assertEqual(len(probes), 2 * len(linux.PROBES))
        self.assertEqual(probes[len(linux.PROBES):],
                         ["-" + s.split()[0][1:] for s in reversed(probes[:len(linux.PROBES)])])

    def test_partial_registration_cleanup(self):
        (self.root / "instances").mkdir()
        calls = []
        def register(path, line):
            if "misc_resume " in line:
                raise OSError("probe refused")
            calls.append(line.split()[0])

        # Model tracefs virtual files, which disappear when the instance is removed.
        with patch.object(linux, "TRACE", self.root), patch.object(linux, "append", register), \
             patch.object(linux, "aop_irq", return_value=72), patch.object(linux, "discover_services"), \
             patch.object(linux, "control"), self.assertRaisesRegex(OSError, "refused"):
            linux.capture(self.root)
        self.assertEqual(list((self.root / "instances").iterdir()), [])
        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[2:], ["-" + s[1:] for s in reversed(calls[:2])])


unittest.main()
PY
