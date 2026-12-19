"""Exercise read-only recovery and scheduler restart on isolated fixtures."""

from contextlib import redirect_stderr, redirect_stdout
import io
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


PERF = Path(__file__).resolve().parent


def sibling(name):
    source = importlib.util.spec_from_file_location(name, PERF / (name + ".py"))
    module = importlib.util.module_from_spec(source)
    source.loader.exec_module(module)
    return module


cleanup = sibling("night_cleanup")
fixtures = sibling("test_night_archive")
shell_tests = sibling("test_night_capacity")
G = 1_000_000_000


class Clock:
    def __init__(self, samples, *, probe=(None, "nil")):
        self.now = 0
        self.samples = iter(samples)
        self.reading = None
        self.probe_again = False
        self.important = probe
        self.events = []

    def time(self):
        return self.now

    def sleep(self, duration):
        self.events.append(("wait", self.now, duration))
        self.now += duration

    def read(self, path):
        if not self.probe_again:
            self.reading = next(self.samples)
        else:
            self.probe_again = False
        reading = self.reading
        if isinstance(reading, Exception):
            raise reading
        free, device = reading if isinstance(reading, tuple) else (reading, 7)
        self.events.append(("read", self.now, free, device))
        return path, device, 100 * G, free * G

    def probe(self, _path, timeout):
        self.events.append(("probe", self.now, timeout))
        self.probe_again = True
        return self.important

    def proof(self, index, _device, _time_left):
        self.events.append(("step", self.now, index))
        return dict(reason="fixture only", estimated_logical_bytes=100 * G)

    def run(self, *, mode="admit", deadline=1000, budget=None, proof=None):
        return cleanup.decision(mode, "/fixture", "test", str(deadline), budget,
                                wall=self.time, monotonic=self.time, sleep=self.sleep,
                                read=self.read, probe=self.probe, proof=proof or self.proof)


class RecoveryTests(unittest.TestCase):
    def test_demo_is_exact_and_offline(self):
        with patch.object(cleanup.subprocess, "run", side_effect=AssertionError("external process")), \
                patch.object(cleanup.capacity.os, "stat", side_effect=AssertionError("filesystem read")):
            copies = []
            for _ in range(2):
                output = io.StringIO()
                with redirect_stdout(output):
                    self.assertEqual(cleanup.main(["--demo"]), 0)
                copies.append(output.getvalue())
        self.assertEqual(*copies)
        demo = json.loads(copies[0])
        self.assertEqual((demo["synthetic"], demo["status"], demo["stabilization"],
                          demo["total_elapsed"]), (True, "allow", "stable", 180))
        self.assertEqual([row["epoch"] for row in demo["observations"]], list(range(0, 181, 30)))
        self.assertEqual([row["physical_bytes"] for row in demo["observations"]],
                         [10 * G] * 5 + [16 * G] * 2)
        self.assertTrue(all(row["budget_bytes"] is None and row["important_bytes"] is None
                            for row in demo["observations"]))
        self.assertEqual([step["category"] for step in demo["steps"]],
                         [category for category, _ in cleanup.PRIORITIES])
        self.assertEqual([step["estimated_logical_bytes"] for step in demo["steps"]], [G] * 5)
        device, = demo["devices"]
        self.assertEqual((device["proposed_bytes"], device["actual_reclaimed_bytes"],
                          device["net_consumption"]), (5 * G, 0, -6 * G))
        self.assertEqual(demo["observed_increase_bytes"], 6 * G)
        self.assertEqual(demo["queue"], [
            dict(id=1, outcome="completed request skipped", launches=0),
            dict(id=2, outcome="interrupted request held", launches=0),
            dict(id=3, outcome="pending request progressed", launches=1)])

    def test_usage_rejects_bad_modes_deadlines_and_archive_options(self):
        prefix = ["--path", "/fixture", "--unit", "fixture", "--deadline"]
        for args in (["simulate", *prefix, "300", "--out-root", "/fixture"],
                     ["simulate", *prefix, "3.0"], ["simulate", *prefix, "300", "--apply"],
                     ["admit", *prefix, "300", "--demo"],
                     ["once", *prefix, "300", "--attempt-id", "a" * 32]):
            with self.subTest(args=args), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                cleanup.main(args)
            self.assertEqual(error.exception.code, 2)

    def test_initial_allow_and_early_recovery(self):
        clock = Clock([50])
        status, record = clock.run()
        self.assertEqual((status, record["steps"], clock.events), ("allow", [], [("read", 0, 50, 7)]))
        clock = Clock([10, 50, 50])
        status, record = clock.run()
        self.assertEqual((status, record["stabilization"], record["total_elapsed"]), ("allow", "stable", 60))
        self.assertEqual(clock.events, [("read", 0, 10, 7), ("probe", 0, 10), ("read", 0, 10, 7),
                                        ("step", 0, 0), ("wait", 0, 30), ("read", 30, 50, 7),
                                        ("wait", 30, 30), ("read", 60, 50, 7)])

    def test_relapse_continues_priority_and_observations_are_one_shot(self):
        clock = Clock([10, 50, 10, 50, 50])
        status, record = clock.run()
        self.assertEqual((status, record["total_elapsed"]), ("allow", 120))
        self.assertEqual([event for event in clock.events if event[0] == "step"],
                         [("step", 0, 0), ("step", 60, 1)])
        self.assertEqual([step["observation_index"] for step in record["steps"]], [0, 2])
        for mode in ("once", "after", "continuous"):
            clock = Clock([10])
            status, record = clock.run(mode=mode)
            self.assertEqual((status, record["steps"], record["total_elapsed"]), ("pause", [], 0))
            self.assertEqual(any(event[0] == "probe" for event in clock.events), mode != "continuous")

    def test_pressure_cannot_be_released_by_estimates_demand_or_important_capacity(self):
        clock = Clock([4] + [20] * 9, probe=(30 * G, "valid"))
        status, record = clock.run(budget=str(16 * G))
        self.assertEqual((status, record["total_elapsed"], record["attempts"], record["stabilization"]),
                         ("pause", 300, 10, "unconfirmed"))
        self.assertEqual([step["estimated_logical_bytes"] for step in record["steps"]], [100 * G] * 5)
        self.assertEqual([event for event in clock.events if event[0] == "step"],
                         [("step", index * 30, index) for index in range(5)])
        self.assertEqual(record["observations"][0]["reason"], "physical capacity below 5 GB")
        self.assertEqual((record["headroom_bytes"], record["reason"]),
                         (14 * G, "capacity time budget exhausted"))

    def test_changed_device_failed_read_and_cutoffs(self):
        for readings, reason in (([10, (50, 8)], "output volume changed"),
                                 ([10, OSError("fixture read failed")], "fixture read failed")):
            clock = Clock(readings)
            status, record = clock.run()
            self.assertEqual((status, record["total_elapsed"], len(record["steps"])), ("error", 30, 1))
            self.assertIn(reason, record["reason"])
        clock = Clock([10, 50])
        status, record = clock.run(deadline=60)
        self.assertEqual((status, record["total_elapsed"], record["attempts"], record["stabilization"]),
                         ("pause", 60, 2, "unconfirmed"))

        def late_proof(index, device, check):
            if index == 2:
                clock.now = 80
                check()

        clock = Clock([10, 10, 10])
        status, record = clock.run(mode="simulate", deadline=80, proof=late_proof)
        self.assertEqual((status, record["total_elapsed"], record["attempts"]), ("pause", 80, 3))
        self.assertEqual(record["steps"][-1]["reason"], "deadline reached")
        self.assertIsNone(record["steps"][-1]["estimated_logical_bytes"])

        clock = Clock([10])

        def late_probe(directory, timeout):
            clock.now += timeout
            return None, "timeout"

        clock.probe = late_probe
        status, record = clock.run(deadline=4)
        self.assertEqual((status, record["total_elapsed"], record["steps"]), ("pause", 4, []))
        self.assertEqual(record["observations"][0]["band"], "pause")


class ArchivePreviewTests(fixtures.ArchiveFixture):
    def test_preview_releases_verified_receipt_and_rejects_stale_or_wrong_proof(self):
        run_id, source, revision = self.raw_gate()
        made = self.cli(run_id, revision, copy=True)
        attempt = Path(made["receipt"]).name.removesuffix(".json").rsplit("-", 1)[-1]

        def preview(device, *, rev=revision):
            args = (self.out, self.night, run_id, rev, self.mount, fixtures.VOLUME_UUID, attempt)
            clock = Clock([(10, device)] * 3 + [(50, device)] * 2)

            def proof(index, pressured, check):
                if index == 2:
                    return cleanup.verified_estimate(fixtures.archive, args, pressured, check,
                                                     read=self.read, read_disk=self.read_disk,
                                                     volumes=self.volumes)

            result, record = clock.run(mode="simulate", proof=proof)
            self.assertEqual(result, "allow")  # capacity alone releases the pause
            return record["steps"][2]

        def tree():
            return {str(p.relative_to(self.root)): p.read_bytes() for p in self.root.rglob("*") if p.is_file()}

        before = tree()
        device = source.stat().st_dev
        proof = preview(device)
        self.assertEqual((proof["disposition"], proof["run_id"], proof["attempt_id"],
                          proof["file_count"], proof["estimated_logical_bytes"]),
                         ("proposed", run_id, attempt, 2, len(fixtures.DATA) + len(b"<toc/>")))
        self.assertEqual(tree(), before)
        with fixtures.archive.directory(source) as fd:
            fixtures.fcntl.flock(fd, fixtures.fcntl.LOCK_EX | fixtures.fcntl.LOCK_NB)
            self.assertEqual(preview(device)["reason"], "result archive is busy")
        with self.verify(run_id, revision, attempt):
            pass
        self.assertIn("pressured device", preview(device + 1)["reason"])
        gone = self.mount.with_name("not mounted")
        self.mount.rename(gone)
        self.assertIsNone(preview(device)["estimated_logical_bytes"])
        gone.rename(self.mount)
        copied = self.attempt(run_id, attempt) / "payload" / fixtures.TRACE / "nested space/data.bin"
        copied.write_bytes(fixtures.DATA[:-1] + b"\0")
        self.assertIsNone(preview(device)["estimated_logical_bytes"])
        copied.write_bytes(fixtures.DATA)
        pin = self.night / "queue/1-pin.job"
        pin.write_text(f"dir: {source}\n")
        self.assertIn("referenced by", preview(device)["reason"])
        pin.unlink()
        row = fixtures.protection.update_review(self.out, self.night, run_id, revision)
        self.assertIn("permanent keep", preview(device, rev=row["revision"])["reason"])
        self.assertIn("stale registry revision", preview(device)["reason"])


class SchedulerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="cleanup fixture ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.date = "20261218"
        self.day = self.root / "runs" / self.date
        for directory in ("queue", "standing", "reports", "state", "builds", str(self.day)):
            (self.root / directory).mkdir(parents=True)
        self.launches = self.root / "launches"

    def job(self, index, *, kind="queue", extra="", exit_code=0):
        name = f"fixture-{index}"
        path = self.root / kind / f"{index:04d}-{name}.job"
        body = (f"id: {index:04d}\nname: {name}\nminutes: 2\ndir: {self.root}\n"
                f"cmd: echo {index} >> {shlex.quote(str(self.launches))}; exit {exit_code}\n"
                f"added: 2026-12-18 00:00\n{extra}")
        path.write_text(body)
        return path, body

    def bash(self, names, body, *, prelude=""):
        source = "".join(shell_tests.excerpt(shell_tests.NIGHT, name + "() {", "}") for name in names)
        result = shell_tests.shell(source + f'''
NIGHT={shlex.quote(str(self.root))}; PERF={shlex.quote(str(PERF))}; DATE={self.date}
STOP_EPOCH=200; STOP_HM=stop; CLOCK=40; NOW=1; DRY=0
HALT=""; WHY=""; RAN_NAMES=" "; JPID=""; SIGNAME=""
NOTES=(); REP=(); JOB_LINES=(); STAND_LINES=(); GATE_LINES=()
NDONE=0; NFAILED=0; NSTOPPED=0; NINT=0; NNOT=0
SDONE=0; SFAILED=0; SSTOPPED=0; SINT=0; SNOT=0; SSKIP=0
date() {{ case "$*" in +%s) echo "$CLOCK" ;; -j*) echo 1000 ;; *) echo 00:01 ;; esac; }}
sleep() {{ /bin/sleep 0.02; }}
power_ok() {{ [ "${{POWER:-1}}" = 1 ]; }}
unlocked() {{ return 0; }}
close_copies() {{ CLOSE_LINES=(); }}
standing_diff() {{ printf 'compared %s\n' "$1"; }}
{prelude}
{body}
''')
        self.assertEqual((result.returncode, result.stderr), (0, ""), result.stdout)
        return result.stdout

    def test_queue_completed_interrupted_and_held_then_pending_in_order(self):
        started = f"started: {self.date} 00:01\n"
        completed, complete_body = self.job(1, extra=started + "result: DONE\n")
        interrupted, _ = self.job(2, extra=started)
        conflicting, conflict_body = self.job(3, extra=started + started + "result: DONE\n")
        collision, collision_body = self.job(4)
        log = self.day / "job-0004-fixture-4.out"
        log.write_text("older log\n")
        archived, archived_body = self.job(5, extra=started)
        prior_archive = self.day / ("job-" + archived.name)
        prior_archive.write_text("older archive\n")
        refused, _ = self.job(6)
        self.job(7)
        self.job(8)
        self.job(9)
        arrival, _ = self.job(10)
        staged = arrival.with_suffix(".pending")
        arrival.rename(staged)
        output = self.bash(("jf", "requeue_hint", "interrupted_jobs", "job_done", "job_check",
                            "job_admit", "run_one", "run_jobs"), '''
DRY=1; interrupted_jobs '[0-9]{8}'; DRY=0
[ -e "$NIGHT/queue/0001-fixture-1.job" ] || exit 20
REP=(); interrupted_jobs '[0-9]{8}'
printf '%s\n' "${REP[@]}"
REP=(); interrupted_jobs '[0-9]{8}'
printf '%s\n' "${REP[@]}"
run_jobs
printf '%s\n' "${JOB_LINES[@]}"
''', prelude='''
capacity_check() {
  CAPACITY_WHY=""; CAPACITY_PRESSURE=0
  if [ "$1:$3" = admit:job-0006-log ]; then
    CAPACITY_WHY="fixture storage pressure"; CAPACITY_PRESSURE=1; return 75
  fi
}
close_copies() {
  CLOSE_LINES=()
  if [ -f "$NIGHT/queue/0010-fixture-10.pending" ]; then
    mv "$NIGHT/queue/0010-fixture-10.pending" "$NIGHT/queue/0010-fixture-10.job"
  fi
}
echo() {
  case "$*:${JF:-}:${f:-}" in
    'started: '*:*:*/0007-fixture-7.job|'result: '*:*/0008-fixture-8.job:*) return 1 ;;
    *) builtin echo "$@" ;;
  esac
}
''')
        self.assertEqual((self.day / ("job-" + completed.name)).read_text(), complete_body)
        self.assertIn("result: INTERRUPTED", (self.day / ("job-" + interrupted.name)).read_text())
        self.assertEqual(conflicting.read_text(), conflict_body)
        self.assertEqual(log.read_text(), "older log\n")
        self.assertEqual(collision.read_text(), collision_body)
        self.assertEqual(prior_archive.read_text(), "older archive\n")
        self.assertEqual(archived.read_text(), archived_body)
        self.assertNotIn("started:", refused.read_text())
        self.assertEqual(self.launches.read_text(), "8\n9\n10\n")
        self.assertIn("could not record started marker", output)
        self.assertIn("could not record result", output)
        self.assertIn("fixture storage pressure", output)
        self.assertEqual(output.count("recovered terminal result"), 1)
        self.assertEqual(output.count("on night 20261218 — it was running"), 1)
        output = self.bash(("jf", "requeue_hint", "interrupted_jobs", "job_done", "job_check",
                            "job_admit", "run_one", "run_jobs"), '''
interrupted_jobs '[0-9]{8}'
run_jobs
printf '%s\n' "${REP[@]}" "${JOB_LINES[@]}"
''', prelude='capacity_check() { CAPACITY_WHY=""; }')
        self.assertIn("#0008 fixture-8: INTERRUPTED", output)
        self.assertEqual(self.launches.read_text(), "8\n9\n10\n6\n")

    def test_pressure_prevents_exact_fit_and_wait_rechecks_time_power_and_request(self):
        for index in range(1, 6):
            self.job(index)
        output = self.bash(("jf", "job_check", "job_admit", "run_jobs"), '''
for CASE in exact pressure late power changed; do
  CLOCK=40; HALT=""; WHY=""; POWER=1
  [ "$CASE" != exact ] || CLOCK=80
  case "$CASE" in exact) INDEX=1 ;; pressure) INDEX=2 ;; late) INDEX=3 ;; power) INDEX=4 ;; changed) INDEX=5 ;; esac
  f="$NIGHT/queue/000$INDEX-fixture-$INDEX.job"
  job_admit "$f" "$NIGHT" "$CASE"
  printf '%s -> %s\n' "$CASE" "$WHY"
done
''', prelude='''
capacity_check() {
  echo "guard $1 $3"
  CAPACITY_WHY=""; CAPACITY_PRESSURE=0
  case "$3" in
    pressure) CLOCK=80; CAPACITY_PRESSURE=1; CAPACITY_WHY="unconfirmed"; return 75 ;;
    late) CLOCK=81 ;;
    power) POWER=0 ;;
  esac
  return 0
}
''')
        self.assertIn("guard continuous exact\nexact -> \n", output)
        self.assertNotIn("guard continuous pressure", output)
        self.assertIn("pressure -> unconfirmed", output)
        self.assertIn("late -> needs 2 min", output)
        self.assertIn("power -> on battery", output)
        changed = self.root / "queue/0005-fixture-5.job"
        actual = self.bash(("jf", "run_one"), f'''
f={shlex.quote(str(changed))}; snapshot="$(cat "$f" && printf '.')"
printf 'last: changed\n' >> "$f"
if run_one "$f" queue 200 "$snapshot"; then exit 29; fi
printf '%s\n' "$WHY"
''')
        self.assertEqual(actual, "request missing or changed\n")
        self.assertFalse(self.launches.exists())

    def test_standing_and_gate_partial_logs_keep_original_and_done_only(self):
        self.job(1, kind="standing", exit_code=75)
        self.job(2, kind="standing")
        output = self.bash(("jf", "job_done", "job_check", "job_admit", "run_one", "run_standing"), '''
run_standing
run_standing
printf '%s\n' "${STAND_LINES[@]}"
''', prelude='capacity_check() { echo "$1 $3"; CAPACITY_WHY=""; }')
        self.assertEqual(self.launches.read_text(), "1\n2\n")
        self.assertIn("after standing-fixture-1-output", output)
        self.assertIn("FAILED exit 75", output)
        self.assertNotIn("compared fixture-1", output)
        self.assertIn("compared fixture-2", output)
        self.assertIn("SKIPPED — prior log", output)
        original = self.day / "standing-fixture-1.out"
        original.rename(self.day / "standing-fixture-1.out.2")
        output = self.bash(("jf", "run_standing"), '''
NOW=0
run_standing
printf '%s\n' "${STAND_LINES[@]}"
''')
        self.assertIn("SKIPPED — prior log runs/20261218/standing-fixture-1.out.2", output)
        (self.day / "standing-fixture-1.out.2").rename(original)

        (self.root / "state/last-measured-sha").write_text("old previous\n")
        dispatch = shell_tests.excerpt(shell_tests.NIGHT, 'RUN_LOG_SUFFIX=""; repeat=2;', 'exit 0')
        prelude = '''
capacity_check() { CAPACITY_WHY=""; }
git() { case "$*" in *rev-parse*) echo candidate ;; esac; }
night_built() { return 0; }
env() {
  [ "$GATE_RC" = 0 ] || echo 'CAPACITY pause {"reason":"fixture pressure"}'
  printf 'GATE: exit=%s pass=0 fail=0 noisy=0 invalid=0 error=0\n' "$GATE_RC"
  return "$GATE_RC"
}
'''
        script = '''
ROOT="$NIGHT"; PERF="$NIGHT"; NO_GATE=0; JOBS=0; STANDING=0; LIST=""; N=""
NOW=1; GATE_RC=75
''' + dispatch + '''
printf '%s\n' "$GATE_VERDICT" "${GATE_LINES[@]}"
NOW=0; GATE_RC=0
''' + dispatch + '''
printf '%s\n' "$GATE_VERDICT"
[ "$(cat "$NIGHT/state/last-measured-sha")" = 'old previous' ] || exit 21
NOW=1; GATE_RC=0
''' + dispatch + '''
printf '%s\n' "$GATE_VERDICT" "${GATE_LINES[@]}"
'''
        output = self.bash(("jf", "run_gate"), script, prelude=prelude)
        self.assertIn("STOPPED", output)
        self.assertIn("SKIPPED — prior gate output", output)
        self.assertIn("PASS", output)
        self.assertIn("gate.out.3", output)
        self.assertIn("exit=75", (self.day / "gate.out.2").read_text())
        self.assertIn("exit=0", (self.day / "gate.out.3").read_text())
        self.assertIn("candidate", (self.root / "state/last-measured-sha").read_text())

    def test_reports_use_current_segment_and_do_not_combine_devices(self):
        log = self.day / "capacity.log"

        def saved(unit, mode, reads):
            clock = Clock(reads)
            status, record = clock.run(mode=mode)
            record.update(unit=unit, path=str(self.root))
            return f"CAPACITY {status} {json.dumps(record, separators=(',', ':'))}\n"

        old = saved("night-state", "admit", [90])
        initial = saved("night-state", "admit", [10, 50, 50])
        other = saved("standing-output", "after", [(70, 8)]) + saved("standing-output", "after", [(65, 8)])
        one_reading = saved("one-observation", "after", [(80, 9)])
        declined = saved("job-log", "after", [40])
        log.write_text(old + initial + other + one_reading + declined + "bad record\n")
        (self.day / "started").write_text("00:00\n")
        (self.root / "state/first-check").write_text("100\n")
        self.job(1)
        self.bash(("jf", "write_report", "waiting_line", "pending_report", "interrupted_jobs"), '''
pending_report "$DATE"
REPORT_STORAGE=0; write_report "$DATE" "NIGHT $DATE: SKIPPED — pre-admission"
REPORT_STORAGE=1; write_report "$DATE" "NIGHT $DATE: PASS"
''', prelude='''
hold_line() { :; }
hold_events() { echo "$NIGHT/hold"; }
decide() { :; }
rm() { :; }
''')
        report = (self.root / "reports" / f"{self.date}.md").read_text()
        self.assertTrue(report.startswith(f"NIGHT {self.date}: INTERRUPTED"))
        self.assertIn("queue: 1 job(s) waiting", report)
        self.assertIn("first 10000000000, minimum 10000000000, last 40000000000, "
                      "net consumption -30000000000", report)
        self.assertIn("first 70000000000, minimum 65000000000, last 65000000000, "
                      "net consumption 5000000000", report)
        self.assertIn("first 80000000000, minimum 80000000000, last 80000000000, "
                      "net consumption unavailable", report)
        self.assertIn("worst band pause, 4 attempts", report)
        self.assertIn("Some capacity statistics are unavailable", report)
        self.assertIn("Proposed logical bytes 100000000000.", report)
        self.assertIn("Actually reclaimed by the program 0 bytes.", report)
        self.assertNotIn("90000000000", report)
        skipped = (self.root / "reports" / f"{self.date}-2.md").read_text()
        self.assertIn("statistics unavailable for this invocation", skipped)
        self.assertNotIn("Device", skipped)
        normal = (self.root / "reports" / f"{self.date}-3.md").read_text()
        self.assertEqual((self.root / "latest.md").read_text(), normal)
        self.assertTrue(normal.startswith(f"NIGHT {self.date}: PASS"))

    def test_scheduler_saves_and_rejects_records_on_the_real_shell_boundary(self):
        clock = Clock([10, 50])
        status, record = clock.run(deadline=60)
        record.update(unit="night-state", path=str(self.root))
        fixture = self.root / "helper-output"
        fixture.write_text(f"CAPACITY {status} {json.dumps(record, separators=(',', ':'))}\n")
        log = self.day / "capacity.log"
        output = self.bash(("capacity_check",), '''
REPORT_STORAGE=0
capacity_check admit "$NIGHT" night-state 60; result=$?
printf '%s %s %s\n' "$result" "$CAPACITY_PRESSURE" "$REPORT_STORAGE"
printf '%s\n' "$CAPACITY_WHY" "${NOTES[@]}"
''', prelude='''
python3() {
  if [ "$3" = validate ]; then command python3 "$@"
  else cat "$NIGHT/helper-output"; return 75; fi
}
''')
        self.assertEqual(log.read_text(), fixture.read_text())
        self.assertIn("75 1 1", output)
        self.assertIn("Storage night-state: pause — deadline reached", output)
        fixture.write_text(f'CAPACITY allow {json.dumps(record | dict(simulation=True))}\n')
        output = self.bash(("capacity_check",), '''
capacity_check admit "$NIGHT" night-state 60
printf '%s %s\n' "$?" "$CAPACITY_WHY"
''', prelude='''
python3() {
  if [ "$3" = validate ]; then command python3 "$@"
  else cat "$NIGHT/helper-output"; fi
}
''')
        self.assertIn("70 storage night-state: capacity helper missing or invalid response", output)
        self.assertTrue(log.read_text().splitlines()[-1].startswith("CAPACITY error "))
        log.rename(self.day / "saved-capacity.log")
        log.mkdir()
        fixture.write_text(f"CAPACITY {status} {json.dumps(record)}\n")
        output = self.bash(("capacity_check",), '''
REPORT_STORAGE=0
capacity_check admit "$NIGHT" night-state 60 2>/dev/null
printf '%s %s %s\n' "$?" "$REPORT_STORAGE" "$CAPACITY_WHY"
''', prelude='''
python3() {
  if [ "$3" = validate ]; then command python3 "$@"
  else cat "$NIGHT/helper-output"; return 75; fi
}
''')
        self.assertIn("70 0 storage night-state: cannot write capacity.log", output)


def inspect():
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="cleanup inspection ") as path:
        status, record = cleanup.decision("continuous", path, "inspection")
        expected = int(subprocess.check_output(["/usr/bin/stat", "-f", "%d", path], text=True))
        device, total, free = (record[key] for key in ("device", "volume_bytes", "physical_bytes"))
        print(f"device {device}, stat device {expected}, total bytes {total}, physical free bytes {free}")
        if status == "error" or device != expected or not 0 <= free <= total or total <= 0:
            return 1
        headroom, band = cleanup.capacity.classify(free, None, None)
        return int((headroom, band) != (record["headroom_bytes"], record["band"]))


if __name__ == "__main__":
    if sys.argv[1:] == ["--inspect"]:
        sys.exit(inspect())
    unittest.main()
