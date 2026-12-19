"""Exercise same-date invocation reporting with bounded shell fixtures."""

import importlib.util
from pathlib import Path
import unittest


spec = importlib.util.spec_from_file_location("test_cleanup_boundaries",
                                              Path(__file__).with_name("test_cleanup_boundaries.py"))
boundaries = importlib.util.module_from_spec(spec)
spec.loader.exec_module(boundaries)


class RepeatRecovery(unittest.TestCase):
    setUp = boundaries.SchedulerBoundaries.setUp
    job = boundaries.SchedulerBoundaries.job
    bash = boundaries.SchedulerBoundaries.bash
    capacity_fixture = boundaries.SchedulerBoundaries.capacity_fixture

    def report_fixture(self, body):
        functions = ("jf", "start_invocation", "capacity_check", "write_report", "pending_report",
                     "requeue_hint", "interrupted_jobs", "waiting_line")
        return self.bash(functions, body, prelude=self.capacity_fixture() + '''
hold_line() { :; }
hold_events() { echo "$NIGHT/unused-hold"; }
decide() { :; }
rm() { :; }
''')

    def assert_invocation(self, report, marker):
        hm, identity, offset = marker.read_text().splitlines()
        self.assertEqual(hm, "00:01")
        self.assertRegex(offset, r"^capacity-offset: [0-9]+$")
        invocation = identity.removeprefix("invocation-id: ")
        self.assertRegex(invocation, r"^[0-9A-Fa-f-]{36}$")
        self.assertEqual(report.splitlines()[-1], f"<!-- Invocation: {invocation} -->")
        return invocation

    def test_repeat_crashes_and_completions_keep_their_own_report(self):
        job, terminal = self.job(1, extra=f"started: {self.date} 00:01\nresult: DONE\n")
        job.rename(job.with_suffix(".fixture"))
        output = self.report_fixture('''
day="$NIGHT/runs/$DATE"; reports="$NIGHT/reports"; STOP_EPOCH=1000
start_invocation check || exit 11
cp "$day/started" "$NIGHT/initial-marker"
start_invocation automatic || exit 12
cmp "$day/started" "$NIGHT/initial-marker" || exit 13
SAMPLES=83; capacity_check admit "$NIGHT" night-state "$STOP_EPOCH" || exit 14
SAMPLES=81; capacity_check after "$NIGHT" first-output "$STOP_EPOCH" || exit 15
write_report "$DATE" "NIGHT $DATE: PASS (first)" || exit 16
cp "$reports/$DATE.md" "$NIGHT/initial-report"
pending_report "$DATE" || exit 17
[ ! -e "$reports/$DATE-2.md" ] || exit 18

offset="$(wc -c < "$day/capacity.log")"
start_invocation hand || exit 21
[ "$REPORT_CAPACITY_OFFSET" -eq "$offset" ] || exit 22
cp "$day/started" "$NIGHT/crashed-marker"
SAMPLES=43; capacity_check admit "$NIGHT" night-state "$STOP_EPOCH" || exit 23
SAMPLES=38; capacity_check after "$NIGHT" repeat-output "$STOP_EPOCH" || exit 24
mv "$NIGHT/queue/0001-fixture-1.fixture" "$NIGHT/queue/0001-fixture-1.job"
DRY=1; pending_report "$DATE" || exit 25
[ -f "$NIGHT/queue/0001-fixture-1.job" ] && [ ! -e "$reports/$DATE-2.md" ] || exit 26
cmp "$NIGHT/latest.md" "$NIGHT/initial-report" || exit 27
DRY=0; pending_report "$DATE" || exit 28
cp "$reports/$DATE-2.md" "$NIGHT/crashed-report"
pending_report "$DATE" || exit 29
[ ! -e "$reports/$DATE-3.md" ] || exit 30

start_invocation hand || exit 31
cp "$day/started" "$NIGHT/pre-admission-marker"
start_invocation hand || exit 32  # preserves the interrupted invocation before replacing its marker
cp "$day/started" "$NIGHT/final-marker"
SAMPLES=64; capacity_check admit "$NIGHT" night-state "$STOP_EPOCH" || exit 33
SAMPLES=63; capacity_check after "$NIGHT" final-output "$STOP_EPOCH" || exit 34
write_report "$DATE" "NIGHT $DATE: PASS (repeat)" || exit 35
pending_report "$DATE" || exit 36
''')
        reports = sorted((self.root / "reports").glob("*.md"))
        self.assertEqual({path.name for path in reports},
                         {f"{self.date}{suffix}.md" for suffix in ("", "-2", "-3", "-4")})
        first = self.root / "reports" / f"{self.date}.md"
        crashed, pre_admission, final = reports[:3]
        self.assertEqual(first.read_bytes(), (self.root / "initial-report").read_bytes())
        self.assertEqual(crashed.read_bytes(), (self.root / "crashed-report").read_bytes())
        self.assertFalse(job.exists())
        self.assertEqual((self.day / f"job-{job.name}").read_text(), terminal)
        self.assertIn(f"would write report {self.date}", output)
        self.assertIn("recovered terminal result", output)
        self.assertFalse(self.launches.exists())

        invocations = set()
        for path, marker in ((first, "initial"), (crashed, "crashed"),
                             (pre_admission, "pre-admission"), (final, "final")):
            invocations.add(self.assert_invocation(path.read_text(), self.root / f"{marker}-marker"))
        self.assertEqual(len(invocations), 4)
        self.assertIn("first 83000000000, minimum 81000000000, last 81000000000", first.read_text())
        self.assertTrue(crashed.read_text().startswith(f"NIGHT {self.date}: INTERRUPTED — the run started at 00:01"))
        self.assertIn("first 43000000000, minimum 38000000000, last 38000000000", crashed.read_text())
        self.assertIn("#0001 fixture-1: DONE", crashed.read_text())
        self.assertIn("recovered terminal result", crashed.read_text())
        self.assertIn("queue: empty", crashed.read_text())
        self.assertTrue(pre_admission.read_text().startswith(f"NIGHT {self.date}: INTERRUPTED"))
        self.assertIn("Capacity statistics unavailable for this invocation.", pre_admission.read_text())
        self.assertNotIn("Device", pre_admission.read_text())
        self.assertTrue(final.read_text().startswith(f"NIGHT {self.date}: PASS (repeat)"))
        self.assertIn("first 64000000000, minimum 63000000000, last 63000000000", final.read_text())
        self.assertEqual((self.root / "latest.md").read_bytes(), final.read_bytes())

    def test_legacy_marker_keeps_date_only_recovery(self):
        marker = self.day / "started"
        marker.write_text("00:01\n")
        (self.root / "state/first-check").write_text("1\n")
        output = self.report_fixture('''
SAMPLES=70; capacity_check admit "$NIGHT" night-state 1000 || exit 41
DRY=1; pending_report "$DATE" || exit 42
[ ! -e "$NIGHT/latest.md" ] || exit 43
DRY=0; pending_report "$DATE" || exit 44
pending_report "$DATE" || exit 45
''')
        report, = (self.root / "reports").glob("*.md")
        self.assertEqual(report.name, f"{self.date}.md")
        self.assertEqual(marker.read_text(), "00:01\n")
        self.assertIn(f"would write report {self.date}", output)
        self.assertTrue(report.read_text().startswith(f"NIGHT {self.date}: INTERRUPTED — the run started at 00:01"))
        self.assertIn("first 70000000000", report.read_text())
        self.assertNotIn("<!-- Invocation:", report.read_text())


if __name__ == "__main__":
    unittest.main()
