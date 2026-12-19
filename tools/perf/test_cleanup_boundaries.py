"""Exercise the cleanup cutoff and connected scheduler recovery on fixtures."""

import importlib.util
import json
from pathlib import Path
import shlex
import signal
import sys
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("test_night_cleanup",
                                              Path(__file__).with_name("test_night_cleanup.py"))
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)


def fixture_capacity(clock_file, samples, *args):
    clock_path = Path(clock_file)
    clock = prior.Clock([int(value) for value in samples.split(",")])
    clock.now = int(clock_path.read_text())
    real_decision = prior.cleanup.decision

    def decide(*positional, **options):
        return real_decision(*positional, **options, wall=clock.time, monotonic=clock.time,
                             sleep=clock.sleep, read=clock.read, probe=clock.probe)

    with patch.object(prior.cleanup, "decision", decide):
        status = prior.cleanup.main(args)
    clock_path.write_text(str(clock.now))
    return status


class SchedulerBoundaries(unittest.TestCase):
    setUp = prior.SchedulerTests.setUp
    job = prior.SchedulerTests.job
    bash = prior.SchedulerTests.bash

    def capacity_fixture(self):
        script = shlex.quote(str(Path(__file__).resolve()))
        cleanup = shlex.quote(str(prior.PERF / "night_cleanup.py"))
        return f'''
printf '40' > "$NIGHT/clock"
date() {{
  case "$*" in +%s) cat "$NIGHT/clock" ;; -j*) echo 1000 ;; *) echo 00:01 ;; esac
}}
python3() {{
  case "$3" in
    validate|report) command python3 -IB {cleanup} "${{@:3}}" ;;
    *)
      local samples="${{SAMPLES:-50}}" rc unit="$3:$7:${{CLOSED:-0}}"
      if [ "$unit" = "${{BLOCK_UNIT:-}}" ] && [ "$3" = admit ]; then samples=10,50,50; fi
      command python3 -IB {script} --fixture-capacity "$NIGHT/clock" "$samples" "${{@:3}}"; rc=$?
      if [ "$unit" = "${{BLOCK_UNIT:-}}" ]; then
        printf '%s\n' "$BLOCK_REASON" > "$NIGHT/gate-block"
        [ "$BLOCK_REASON" != cutoff ] || printf '%s' "$STOP_EPOCH" > "$NIGHT/clock"
      fi
      return "$rc" ;;
  esac
}}
'''

    def records(self):
        records = []
        for line in (self.day / "capacity.log").read_text().splitlines():
            prefix, status, raw = line.split(" ", 2)
            self.assertEqual(prefix, "CAPACITY")
            records.append((status, json.loads(raw)))
        return records

    def test_gate_rechecks_environment_before_build_and_after_final_wait(self):
        output = self.bash(("capacity_check", "run_gate"), '''
PERF="$NIGHT/perf"; ROOT="$NIGHT"; mkdir -p "$PERF/out"
NOW=0; STOP_EPOCH=1000
printf 'original previous\n' > "$NIGHT/state/last-measured-sha"
for BLOCK_REASON in battery lock activity cutoff build healthy; do
  printf '' > "$NIGHT/gate-block"
  printf '40' > "$NIGHT/clock"
  RUN_LOG_SUFFIX=".$BLOCK_REASON"; CLOSED=0
  case "$BLOCK_REASON" in
    build) BLOCK_UNIT=once:gate-builds:0 ;;
    healthy) BLOCK_UNIT=none ;;
    *) BLOCK_UNIT=admit:gate-output:1 ;;
  esac
  run_gate
  printf '%s -> %s\n' "$BLOCK_REASON" "$GATE_VERDICT"
  if [ "$BLOCK_REASON" != healthy ]; then
    [ "$(cat "$NIGHT/state/last-measured-sha")" = 'original previous' ] || exit 20
  fi
done
''', prelude=self.capacity_fixture() + '''
power_ok() { [ "$(cat "$NIGHT/gate-block")" != battery ]; }
unlocked() { [ "$(cat "$NIGHT/gate-block")" != lock ]; }
claude_working() {
  case "$(cat "$NIGHT/gate-block")" in activity|build) echo 'Claude Code working'; return 0 ;; esac
  return 1
}
close_copies() { CLOSE_LINES=(); CLOSED=1; }
night_built() { [ "$BLOCK_REASON" != build ]; }
git() { case "$*" in *rev-parse*) echo candidate ;; esac; }
tar() { return 0; }
env() { echo 'GATE: exit=0 pass=1 fail=0 noisy=0 invalid=0 error=0'; }
''')
        for reason, message in (("battery", "on battery"), ("lock", "screen locked"),
                                ("activity", "Claude Code working"), ("cutoff", "stop time reached"),
                                ("build", "Claude Code working")):
            self.assertIn(f"{reason} -> SKIPPED — {message}", output)
        self.assertIn("healthy -> PASS", output)
        self.assertEqual([path.name for path in self.day.glob("gate.out.*")], ["gate.out.healthy"])
        self.assertFalse(list(self.day.glob("build.log.*")))
        self.assertEqual(len([record for _, record in self.records()
                              if record["stabilization"] == "stable"]), 4)

    def test_pending_report_counts_only_launchable_queue_and_preserves_truncated_evidence(self):
        report_date = "20261217"
        old = self.root / "runs" / report_date
        old.mkdir()
        (old / "started").write_text("00:00\n")
        (self.root / "state/first-check").write_text("1\n")
        truncated = []
        for i, extra in enumerate((f"started: {report_date} 00:01",
                                   f"started: {report_date} 00:01\nresult: DONE", ""), 1):
            job, original = self.job(i, extra=extra)
            body = original.rstrip("\n").encode()
            job.write_bytes(body)
            truncated.append((job, body))
        self.job(4)
        archived, _ = self.job(5)
        self.job(6)
        (old / "job-0004-fixture-4.out").write_text("partial log\n")
        (self.day / "job-0004-fixture-4.out").write_text("other date\n")
        (old / f"job-{archived.name}").write_text("existing archive\n")
        output = self.bash(("jf", "requeue_hint", "interrupted_jobs", "waiting_line", "pending_report",
                            "job_check", "job_admit", "run_jobs"), f'''
DRY=1; pending_report {report_date}; DRY=0
interrupted_jobs {report_date}
interrupted_jobs {report_date}
run_jobs
printf '%s\n' "${{REP[@]}}" "${{JOB_LINES[@]}}"
''', prelude='''
hold_line() { :; }
close_copies() { CLOSE_LINES=(); }
capacity_check() { [ "$3" = job-0006-log ] || exit 36; CAPACITY_WHY=""; }
run_one() { [ "$1" = "$NIGHT/queue/0006-fixture-6.job" ] || exit 37; }
''')
        self.assertIn("queue: 1 job(s) waiting: #0006", output)
        self.assertIn("queue: 5 job(s) held for review", output)
        self.assertIn(f"runs/{report_date}/job-0004-fixture-4.out", output)
        self.assertNotIn(f"runs/{self.date}/job-0004-fixture-4.out", output)
        self.assertIn(f"runs/{report_date}/job-{archived.name}", output)
        self.assertIn("HELD — unterminated job markers", output)
        self.assertIn("HELD — unterminated request", output)
        for job, body in truncated:
            self.assertEqual(job.read_bytes(), body)
            self.assertFalse((old / f"job-{job.name}").exists())

    def test_admission_restart_and_reports_use_the_scheduler_log(self):
        (self.day / "started").write_text("00:00\n")
        (self.root / "state/first-check").write_text("1\n")
        pending, _ = self.job(1)
        started = f"started: {self.date} 00:01\n"
        completed, terminal = self.job(2, extra=started + "result: DONE\n")
        interrupted, _ = self.job(3, extra=started)
        funcs = ("jf", "capacity_check", "requeue_hint", "interrupted_jobs", "waiting_line", "pending_report",
                 "job_check", "job_admit", "job_done", "run_one", "run_jobs", "write_report")
        output = self.bash(funcs, '''
STOP_EPOCH=1000; SAMPLES=10,50,50
capacity_check admit "$NIGHT" night-state "$STOP_EPOCH" || exit 21
SAMPLES=10,10,10,10,10,10,10,10,10,10
run_jobs
printf '%s\n' "${JOB_LINES[@]}"
[ ! -e "$NIGHT/launches" ] || exit 22
grep -q '^started:' "$NIGHT/queue/0001-fixture-1.job" && exit 23
pending_report "$DATE"
REPORT_STORAGE=0; write_report "$DATE" "NIGHT $DATE: SKIPPED — pre-admission"

NOTES=(); REP=(); JOB_LINES=()
SAMPLES=40
capacity_check admit "$NIGHT" night-state "$STOP_EPOCH" || exit 24
interrupted_jobs "$DATE"
printf '%s\n' "repeated recovery lines: ${#REP[@]}"
SAMPLES=35
run_jobs
REP=("NIGHT $DATE: PASS" "${JOB_LINES[@]}"); waiting_line "$DATE"
write_report "$DATE" "${REP[@]}"
''', prelude=self.capacity_fixture() + '''
hold_line() { :; }
hold_events() { echo "$NIGHT/unused-hold"; }
decide() { :; }
rm() { :; }
''')
        self.assertIn("NOT STARTED — storage job-0001-log: capacity time budget exhausted", output)
        self.assertIn("repeated recovery lines: 0", output)
        self.assertEqual(self.launches.read_text(), "1\n")
        self.assertEqual((self.day / f"job-{completed.name}").read_text(), terminal)
        self.assertIn("result: INTERRUPTED", (self.day / f"job-{interrupted.name}").read_text())
        self.assertIn("result: DONE", (self.day / f"job-{pending.name}").read_text())
        self.assertEqual([(status, record["mode"], record["unit"], record["total_elapsed"])
                          for status, record in self.records()],
                         [("allow", "admit", "night-state", 60), ("pause", "admit", "job-0001-log", 300),
                          ("allow", "admit", "night-state", 0), ("allow", "admit", "job-0001-log", 0),
                          ("allow", "after", "job-0001-log", 0)])
        reports = self.root / "reports"
        crashed = (reports / f"{self.date}.md").read_text()
        self.assertTrue(crashed.startswith(f"NIGHT {self.date}: INTERRUPTED"))
        self.assertIn("queue: 1 job(s) waiting: #0001", crashed)
        self.assertIn("#0002 fixture-2: DONE", crashed)
        self.assertIn("#0003 fixture-3: INTERRUPTED", crashed)
        self.assertIn("first 10000000000, minimum 10000000000, last 10000000000, net consumption 0", crashed)
        self.assertIn("worst band pause, 13 attempts, elapsed 360.000 s", crashed)
        skipped = (reports / f"{self.date}-2.md").read_text()
        self.assertIn("statistics unavailable for this invocation", skipped)
        normal = (reports / f"{self.date}-3.md").read_text()
        self.assertIn("#0001 fixture-1: DONE", normal)
        self.assertIn("queue: empty", normal)
        self.assertIn("first 40000000000, minimum 35000000000, last 35000000000, net consumption 5000000000", normal)
        self.assertIn("worst band warning, 3 attempts, elapsed 0.000 s", normal)
        for report in (crashed, normal):
            self.assertIn("Proposed logical bytes 0. Actually reclaimed by the program 0 bytes.", report)
        self.assertEqual((self.root / "latest.md").read_text(), normal)


class VerificationCutoff(prior.fixtures.ArchiveFixture):
    def test_timeout_interrupts_eligibility_hash_and_releases_locks(self):
        archive = prior.fixtures.archive
        run_id, source, revision = self.raw_gate()
        made = self.cli(run_id, revision, copy=True)
        attempt = Path(made["receipt"]).name.removesuffix(".json").rsplit("-", 1)[-1]
        args = self.out, self.night, run_id, revision, self.mount, prior.fixtures.VOLUME_UUID, attempt
        compared = []

        def slow_comparison(*_args):
            compared.append(True)
            time.sleep(5)
            self.fail("eligibility hash overran its budget")

        def remaining(_step=None):
            left = deadline - time.monotonic()
            if left <= 0:
                raise prior.cleanup.Expired("fixture cutoff")
            return left

        original = signal.signal(signal.SIGALRM, signal.SIG_IGN)
        original_timer = signal.setitimer(signal.ITIMER_REAL, 10)
        try:
            with patch.object(archive.protection, "comparison_files", slow_comparison):
                start = time.monotonic()
                deadline = start + 0.25
                with self.assertRaises(prior.cleanup.Expired):
                    prior.cleanup.verified_estimate(archive, args, source.stat().st_dev, remaining,
                                                    read=self.read, read_disk=self.read_disk,
                                                    volumes=self.volumes)
                self.assertLess(time.monotonic() - start, 2)
            self.assertEqual(compared, [True])
            self.assertEqual(signal.getsignal(signal.SIGALRM), signal.SIG_IGN)
            delay, interval = signal.getitimer(signal.ITIMER_REAL)
            self.assertTrue(0 < delay < 10)
            self.assertEqual(interval, 0)
            with self.verify(run_id, revision, attempt):
                pass
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, original)
            signal.setitimer(signal.ITIMER_REAL, *original_timer)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture-capacity"]:
        sys.exit(fixture_capacity(*sys.argv[2:]))
    unittest.main()
