"""Exercise the shared snapshot deadline on stock macOS Python 3.9."""

from pathlib import Path
import runpy
import subprocess
from unittest import TestCase, main


ENGINE = Path(__file__).resolve().with_name("snapshot_engine.py")
PYTHON = "/usr/bin/python3"
WINDOW_NS = 300 * 1_000_000_000

PROBE = """\
import runpy
import sys
import time
from unittest import TestCase, mock

path, end, expired, window = sys.argv[1:]
end, expired, window = map(int, (end, expired, window))
engine = runpy.run_path(path)
bench = engine["B"]
admit = engine["require_family_selection_deadline"]
remaining = engine["deadline"]
test = TestCase()
offline = {"offline": True}

# Recreate the legacy parent and child clock origins at range admission.
legacy_parent_now, legacy_child_now = 40_000_000, 15_000_000
with mock.patch.object(bench, "deadline_now_ns", return_value=legacy_child_now):
    with test.assertRaisesRegex(bench.Invalid, "300-second ceiling"):
        admit("fresh", legacy_parent_now + window)

admit("fresh", end)
first = remaining(offline, end)
time.sleep(0.01)
second = remaining(offline, end)
test.assertGreater(second, 0)
test.assertLess(second, first)
test.assertLessEqual(first, window / 1_000_000_000)
with test.assertRaisesRegex(bench.Invalid, "hard deadline reached"):
    remaining(offline, expired)
with test.assertRaisesRegex(bench.Invalid, "300-second ceiling"):
    admit("fresh", bench.deadline_now_ns() + 2 * window)
"""


class SnapshotClock(TestCase):
    def test_stock_subprocess_deadline(self):
        bench = runpy.run_path(str(ENGINE))["B"]
        now = bench.deadline_now_ns()
        result = subprocess.run([PYTHON, "-IB", "-c", PROBE, str(ENGINE), str(now + WINDOW_NS), str(now), str(WINDOW_NS)],
                                env={}, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    main()
