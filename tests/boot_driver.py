#!/usr/bin/env python3
"""Exercise the normal-boot driver's deadline and marker handling without QEMU."""
import argparse
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

import boot


class BootDriver(unittest.TestCase):
    def run_child(self, output, *, running=False, timeout=2):
        real_popen = subprocess.Popen
        children = []
        script = "import os, time; os.write(1, " + repr(output) + ")"
        if running:
            script += "; time.sleep(10)"

        def launch(_command, **kwargs):
            child = real_popen([sys.executable, "-c", script], **kwargs)
            children.append(child)
            return child

        with mock.patch.object(boot.subprocess, "Popen", side_effect=launch):
            result = boot.boot(Path("fixture.iso"), timeout)
        self.assertEqual(len(children), 1)
        self.assertIsNotNone(children[0].poll(), "driver left its child running")
        return result

    def test_marker_stops_a_still_running_guest(self):
        markers = b"\n".join(boot.MARKERS) + b"\n"
        output, reason = self.run_child(markers, running=True)
        self.assertIsNone(reason)
        self.assertIn(boot.MARKERS[-1], output)

    def test_eof_without_final_marker_fails(self):
        _, reason = self.run_child(b"\n".join(boot.MARKERS[:-1]) + b"\n")
        self.assertIn("EOF", reason)

    def test_unterminated_final_marker_fails(self):
        _, reason = self.run_child(b"\n".join(boot.MARKERS))
        self.assertIn("EOF", reason)

    def test_timeout_is_not_success(self):
        _, reason = self.run_child(b"\n".join(boot.MARKERS[:-1]) + b"\n",
                                   running=True, timeout=0.3)
        self.assertIn("timeout", reason)

    def test_missing_and_duplicate_markers_fail(self):
        for markers in (boot.MARKERS[1:], (boot.MARKERS[0],) + boot.MARKERS):
            with self.subTest(markers=markers):
                _, reason = self.run_child(b"\n".join(markers) + b"\n")
                self.assertIn("occurrences", reason)

    def test_panic_and_selftest_failure_override_final_marker(self):
        for failure in (b"Kernel panic: bad", b"UBIK SELFTEST FAIL: bad"):
            with self.subTest(failure=failure):
                _, reason = self.run_child(failure + b"\n" + b"\n".join(boot.MARKERS) + b"\n")
                self.assertIn("panic or SELFTEST FAIL", reason)

    def test_launch_failure_is_actionable(self):
        with mock.patch.object(boot.subprocess, "Popen", side_effect=OSError("missing QEMU")):
            output, reason = boot.boot(Path("fixture.iso"), 1)
        self.assertEqual(output, b"")
        self.assertIn("ensure qemu-system-x86_64", reason)

    def test_deadlines_must_be_finite_and_positive(self):
        for value in ("nan", "inf", "-inf", "0", "-1", "bad"):
            with self.subTest(value=value):
                with self.assertRaises(argparse.ArgumentTypeError):
                    boot.positive_timeout(value)
        self.assertEqual(boot.positive_timeout("0.5"), 0.5)


if __name__ == "__main__":
    unittest.main()
