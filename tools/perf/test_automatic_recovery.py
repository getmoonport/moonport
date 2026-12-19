"""Exercise automatic start reservations with bounded shell fixtures."""

import importlib.util
from pathlib import Path
import unittest


spec = importlib.util.spec_from_file_location("test_repeat_recovery",
                                              Path(__file__).with_name("test_repeat_recovery.py"))
repeat = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repeat)


class AutomaticRecovery(unittest.TestCase):
    setUp = repeat.RepeatRecovery.setUp
    job = repeat.RepeatRecovery.job
    bash = repeat.RepeatRecovery.bash
    capacity_fixture = repeat.RepeatRecovery.capacity_fixture
    report_fixture = repeat.RepeatRecovery.report_fixture
    assert_invocation = repeat.RepeatRecovery.assert_invocation

    def test_automatic_start_claims_only_the_check_reservation(self):
        marker = self.day / "started"
        log = self.day / "capacity.log"
        reports = self.root / "reports"
        self.report_fixture('start_invocation check || exit 11')
        reserved = self.root / "reserved-marker"
        reserved.write_bytes(marker.read_bytes())
        self.report_fixture('''
start_invocation automatic || exit 21
SAMPLES=83; capacity_check admit "$NIGHT" night-state 1000 || exit 22
SAMPLES=81; capacity_check after "$NIGHT" first-output 1000 || exit 23
''')
        self.assertEqual(marker.read_bytes(), reserved.read_bytes())
        first_segment = log.read_bytes()
        self.assertEqual(list(reports.iterdir()), [])

        self.report_fixture('''
mktemp() {
  case "$1" in "$NIGHT/reports/"*) return 1 ;; esac
  command mktemp "$@"
}
if start_invocation automatic; then exit 24; fi
''')
        self.assertEqual(marker.read_bytes(), reserved.read_bytes())
        self.assertEqual(log.read_bytes(), first_segment)
        self.assertEqual(list(reports.iterdir()), [])

        job, started = self.job(1, extra=f"started: {self.date} 00:01\n")
        self.report_fixture('''
offset="$(wc -c < "$NIGHT/runs/$DATE/capacity.log")"
start_invocation automatic || exit 31
[ "$REPORT_CAPACITY_OFFSET" -eq "$offset" ] || exit 32
SAMPLES=72; capacity_check admit "$NIGHT" night-state 1000 || exit 33
SAMPLES=69; capacity_check after "$NIGHT" second-output 1000 || exit 34
write_report "$DATE" "NIGHT $DATE: PASS (automatic restart)" || exit 35
pending_report "$DATE" || exit 36
''')
        restarted = self.root / "restarted-marker"
        restarted.write_bytes(marker.read_bytes())
        automatic_reports = {path: path.read_bytes() for path in reports.glob("*.md")}
        self.assertEqual({path.name for path in automatic_reports},
                         {f"{self.date}.md", f"{self.date}-2.md"})
        self.assertFalse(job.exists())
        archived = self.day / f"job-{job.name}"
        expected_job = started + "result: INTERRUPTED (the night run ended while it ran)\n"
        self.assertEqual(archived.read_text(), expected_job)

        self.report_fixture('''
start_invocation hand || exit 41
SAMPLES=62; capacity_check admit "$NIGHT" night-state 1000 || exit 42
SAMPLES=59; capacity_check after "$NIGHT" hand-output 1000 || exit 43
''')
        hand = self.root / "hand-marker"
        hand.write_bytes(marker.read_bytes())
        self.report_fixture('''
offset="$(wc -c < "$NIGHT/runs/$DATE/capacity.log")"
start_invocation automatic || exit 51
[ "$REPORT_CAPACITY_OFFSET" -eq "$offset" ] || exit 52
SAMPLES=52; capacity_check admit "$NIGHT" night-state 1000 || exit 53
SAMPLES=50; capacity_check after "$NIGHT" last-output 1000 || exit 54
write_report "$DATE" "NIGHT $DATE: PASS (automatic after hand)" || exit 55
pending_report "$DATE" || exit 56
pending_report "$DATE" || exit 57
''')
        last = self.root / "last-marker"
        last.write_bytes(marker.read_bytes())
        self.assertEqual({path.name for path in reports.glob("*.md")},
                         {f"{self.date}{suffix}.md" for suffix in ("", "-2", "-3", "-4")})
        for path, original in automatic_reports.items():
            self.assertEqual(path.read_bytes(), original)
        self.assertEqual(archived.read_text(), expected_job)
        self.assertFalse(self.launches.exists())

        invocations = set()
        for suffix, saved, verdict, first, last_reading in (
                ("", reserved, "INTERRUPTED", 83, 81),
                ("-2", restarted, "PASS (automatic restart)", 72, 69),
                ("-3", hand, "INTERRUPTED", 62, 59),
                ("-4", last, "PASS (automatic after hand)", 52, 50)):
            report = (reports / f"{self.date}{suffix}.md").read_text()
            self.assertTrue(report.startswith(f"NIGHT {self.date}: {verdict}"))
            self.assertIn(f"first {first}000000000, minimum {last_reading}000000000, "
                          f"last {last_reading}000000000", report)
            invocations.add(self.assert_invocation(report, saved))
        self.assertEqual(len(invocations), 4)
        self.assertEqual((self.root / "latest.md").read_bytes(), (reports / f"{self.date}-4.md").read_bytes())


if __name__ == "__main__":
    unittest.main()
