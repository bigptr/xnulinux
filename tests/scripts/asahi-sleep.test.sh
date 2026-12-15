#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
cd "$(dirname "$0")/../../tools/asahi/sleep" || exit 1
python3 -B - <<'PY'
import io
import json
import os
import runpy
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import linux
import macos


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

    def test_check(self):
        (self.root / "instances").mkdir()
        with patch.object(linux, "TRACE", self.root), patch.object(linux, "control") as control, \
             patch.object(linux, "append") as append, \
             patch.object(linux, "snapshot", side_effect=AssertionError("unexpected capture")):
            linux.capture(None)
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
             patch.object(linux, "control"), self.assertRaisesRegex(OSError, "refused"):
            linux.capture(self.root)
        self.assertEqual(list((self.root / "instances").iterdir()), [])
        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[2:], ["-" + s[1:] for s in reversed(calls[:2])])


unittest.main()
PY
