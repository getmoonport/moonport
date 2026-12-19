"""Simulate the storage policy and shell boundaries without live readers or jobs."""

import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


PERF = Path(__file__).resolve().parent
DOCS = PERF.parents[2]
RIGS = DOCS / "inputs"
NIGHT = PERF / "night.sh"
GATE = PERF / "gate.sh"
MTAUDIT = RIGS / "MAIN-THREAD-AUDIT-rig/mtaudit.sh"
LEAKCHECK = RIGS / "MEMORY-LEAK-CHECK-rig/leakcheck.sh"
DWAUDIT = RIGS / "DISK-WRITE-AUDIT-rig/dwaudit.sh"
SPEC = importlib.util.spec_from_file_location("night_capacity", PERF / "night_capacity.py")
capacity = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(capacity)
GB = 1_000_000_000


class Simulation:
    def __init__(self, volumes, probes=()):
        self.volumes = iter(volumes)
        self.probes = iter(probes)
        self.elapsed = 0
        self.calls = []

    def read(self, path):
        self.calls.append(("read", path))
        entry = next(self.volumes)
        if isinstance(entry, Exception):
            raise entry
        free, device = (entry, 1) if isinstance(entry, int) else entry
        return "/existing", device, 100 * GB, free

    def probe(self, directory, timeout):
        self.calls.append(("probe", directory, timeout))
        amount, status, seconds = next(self.probes)
        self.elapsed += seconds
        return amount, status

    def sleep(self, seconds):
        self.calls.append(("sleep", seconds))
        self.elapsed += seconds

    def decide(self, mode="once", deadline=None, budget=None):
        return capacity.decide(mode, "/existing/future", 'job "a"\nb', deadline, budget,
                               wall=lambda: 1000 + self.elapsed, monotonic=lambda: self.elapsed,
                               sleep=self.sleep, read=self.read, probe=self.probe)


class PolicyTests(unittest.TestCase):
    def test_boundaries_and_budget(self):
        for n, above, below in ((40, "normal", "warning"), (25, "warning", "deficit"),
                                (15, "deficit", "pause")):
            self.assertEqual(capacity.classify(n * GB, None, None), (n * GB, above))
            self.assertEqual(capacity.classify(n * GB - 1, None, None), (n * GB - 1, below))
        self.assertEqual(capacity.classify(5 * GB, 40 * GB, None), (40 * GB, "normal"))
        self.assertEqual(capacity.classify(5 * GB - 1, 40 * GB, None), (40 * GB, "pause"))
        for demand, expected in ((0, "normal"), (1, "warning"),
                                 (15 * GB + 1, "deficit"), (25 * GB + 1, "pause")):
            sim = Simulation([40 * GB])
            status, record = sim.decide("continuous", budget=str(demand))
            self.assertEqual((record["budget_bytes"], record["headroom_bytes"], record["band"]),
                             (demand, 40 * GB - demand, expected))
            self.assertEqual(status, "pause" if expected == "pause" else "allow")
            self.assertEqual(sim.calls, [("read", "/existing/future")])
        for bad in ("", "-1", "1.2", " 1", "１"):
            sim = Simulation([])
            status, record = sim.decide(budget=bad)
            self.assertEqual((status, record["reason"], sim.calls),
                             ("error", "invalid NIGHT_NEXT_BYTES", []))

    def test_fast_path_record_and_escaped_cli(self):
        sim = Simulation([40 * GB])
        status, record = sim.decide()
        self.assertEqual(status, "allow")
        self.assertEqual(record, dict(unit='job "a"\nb', mode="once", path="/existing/future",
                                      epoch=1000, volume_bytes=100 * GB, physical_bytes=40 * GB,
                                      important_bytes=None, probe_status="unqueried",
                                      budget_bytes=None, headroom_bytes=40 * GB, band="normal",
                                      attempts=1, elapsed_wait=0, reason="capacity available"))
        self.assertEqual(sim.calls, [("read", "/existing/future")])
        with patch.object(capacity, "decide", return_value=(status, record)), patch("builtins.print") as emit:
            self.assertEqual(capacity.main(["once", "--path", record["path"], "--unit", record["unit"]]), 0)
        line, = emit.call_args.args
        self.assertEqual(len(line.splitlines()), 1)
        self.assertEqual(json.loads(line.removeprefix("CAPACITY allow ")), record)

    def test_important_is_not_additive_and_respects_floor(self):
        for free, important, expected in ((10, 14, "pause"), (5, 40, "allow")):
            sim = Simulation([free * GB] * 2, [(important * GB, "valid", 1)])
            status, record = sim.decide()
            self.assertEqual((status, record["headroom_bytes"], record["important_bytes"],
                              record["elapsed_wait"], record["attempts"]),
                             (expected, important * GB, important * GB, 1, 1))
            self.assertEqual(sim.calls, [("read", "/existing/future"),
                                         ("probe", "/existing", 10), ("read", "/existing/future")])
        sim = Simulation([5 * GB - 1])
        status, record = sim.decide()
        self.assertEqual((status, record["reason"], sim.calls),
                         ("pause", "physical capacity below 5 GB", [("read", "/existing/future")]))

    def test_reread_errors_and_observations(self):
        for estimate, probe_status, expected in (
            (None, "nil", "nil"), (None, "malformed", "malformed"), (None, "unavailable", "unavailable"),
            (None, "timeout", "timeout"), (0, "valid", "out of range"), (100 * GB + 1, "valid", "out of range")
        ):
            sim = Simulation([20 * GB, 10 * GB], [(estimate, probe_status, 10)])
            status, record = sim.decide("after")
            self.assertEqual((status, record["important_bytes"], record["probe_status"],
                              record["physical_bytes"], record["elapsed_wait"]),
                             ("pause", None, expected, 10 * GB, 10))
            self.assertEqual(sim.calls[-1], ("read", "/existing/future"))
        for volumes, reason in (
            ([(20 * GB, 1), (20 * GB, 2)], "output volume changed during probe"),
            ([PermissionError("denied")], "physical capacity read failed: denied"),
            ([100 * GB + 1], "physical capacity read failed: invalid physical capacity")
        ):
            sim = Simulation(volumes, [(40 * GB, "valid", 1)])
            status, record = sim.decide("admit")
            self.assertEqual((status, record["reason"], record["attempts"]), ("error", reason, 1))
            self.assertNotIn("sleep", [event[0] for event in sim.calls])
        for important, expected in ((6 * GB, "allow"), (0, "error")):
            sim = Simulation([50 * GB, 47 * GB], [(important, "valid", 1)])
            status, record = sim.decide("inspect")
            self.assertEqual((status, record["volume_bytes"], record["physical_bytes"]),
                             (expected, 100 * GB, 47 * GB))
            self.assertEqual(len(sim.calls), 3)

    def test_recovery_and_both_cutoffs(self):
        sim = Simulation([4 * GB, 40 * GB])
        status, record = sim.decide("admit")
        self.assertEqual((status, record["attempts"], record["elapsed_wait"]), ("allow", 2, 30))
        self.assertEqual(sim.calls, [("read", "/existing/future"), ("sleep", 30),
                                     ("read", "/existing/future")])
        sim = Simulation([4 * GB] * 10)
        status, record = sim.decide("admit")
        self.assertEqual((status, record["reason"], record["attempts"], record["elapsed_wait"]),
                         ("pause", "capacity time budget exhausted", 10, 300))
        self.assertEqual(sim.calls, [("read", "/existing/future"), ("sleep", 30)] * 10)
        sim = Simulation([4 * GB, 5 * GB], [(45 * GB, "valid", 5)])
        status, record = sim.decide("admit", deadline="1035")
        self.assertEqual((status, record["reason"], record["attempts"], record["elapsed_wait"]),
                         ("pause", "deadline reached", 2, 35))
        self.assertEqual(sim.calls, [("read", "/existing/future"), ("sleep", 30),
                                     ("read", "/existing/future"), ("probe", "/existing", 5)])
        sim = Simulation([4 * GB, 4 * GB])
        status, record = sim.decide("admit", deadline="1035")
        self.assertEqual((status, record["epoch"], sim.calls[-1]), ("pause", 1035, ("sleep", 5)))
        self.assertEqual(Simulation([]).decide(deadline="1000")[1]["attempts"], 0)
        self.assertEqual(Simulation([]).decide(deadline="1e3")[0], "error")

    def test_readers_are_exercised_with_stubs(self):
        directory = SimpleNamespace(st_mode=0o040755, st_dev=7)
        with patch.object(capacity.os, "stat", side_effect=[FileNotFoundError, directory, directory]), \
             patch.object(capacity.shutil, "disk_usage", return_value=SimpleNamespace(total=10, free=4)) as usage:
            self.assertEqual(capacity.read_volume("/existing/future"), ("/existing", 7, 10, 4))
        usage.assert_called_once_with("/existing")
        for outcome, expected in (
            (b"123\n", (123, "valid")), (b"nil\n", (None, "nil")), (b"9e3", (None, "malformed")),
            (FileNotFoundError(), (None, "unavailable")),
            (subprocess.TimeoutExpired("swift", 2), (None, "timeout"))
        ):
            def swift(args, **options):
                self.assertEqual(args[:2], ["/usr/bin/swift", "-e"])
                self.assertEqual(args[-1], "/existing")
                self.assertEqual(options["timeout"], 2)
                self.assertTrue(options["check"])
                self.assertEqual(options["env"]["CLANG_MODULE_CACHE_PATH"], "/private/tmp/clang-cache")
                self.assertEqual(options["env"]["SWIFTPM_MODULECACHE_OVERRIDE"], "/private/tmp/swiftpm-cache")
                if isinstance(outcome, Exception):
                    raise outcome
                return SimpleNamespace(stdout=outcome)
            self.assertEqual(capacity.important_capacity("/existing", 2, run=swift), expected)


def excerpt(path, start, end):
    """Read and return only the delimited function or script section."""
    with path.open(encoding="utf-8") as source:
        for line in source:
            if line.startswith(start):
                contents = [line]
                break
        else:
            raise AssertionError(f"{path.name}: missing {start}")
        for line in source:
            if line.startswith(end):
                if end == "}":
                    contents.append(line)
                return "".join(contents)
            contents.append(line)
            if len(contents) > 130:
                raise AssertionError(f"{path.name}: excerpt too large")
    raise AssertionError(f"{path.name}: missing {end} after {start}")


def shell(code):
    return subprocess.run(["/bin/bash", "-u", "-c", code], capture_output=True,
                          text=True, timeout=10, env=dict(os.environ, LC_ALL="C"))


class ShellTests(unittest.TestCase):
    def assert_order(self, text, *needles):
        cursor = 0
        for needle in needles:
            offset = text.find(needle, cursor)
            self.assertGreaterEqual(offset, 0, needle)
            cursor = offset + len(needle)

    def test_queue_and_standing_admission(self):
        functions = "".join(excerpt(NIGHT, name + "() {", "}") for name in
                            ("job_check", "job_admit", "run_jobs", "run_standing"))
        self.assert_order(excerpt(NIGHT, "run_one() {", "}"), 'echo "started: ', 'export STOP_AT=',
                          "setpgrp(0,0)", "JPID=$!", "job_done")
        for scenario in ("refusal", "wait", "close", "queue", "standing", "exact", "wait-exact"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory(dir="/private/tmp") as temporary:
                root = Path(temporary)
                for name in ("queue", "standing", "runs/day"):
                    (root / name).mkdir(parents=True)
                mode = "standing" if scenario == "standing" else "queue"
                job = root / mode / "job.job"
                job.write_text("id: 7\nname: example\nminutes: 2\n")
                result = shell(functions + f'''
NIGHT={shlex.quote(temporary)}; PERF=/gate-volume; DATE=day; STOP_EPOCH=200; STOP_HM=stop
NOW=1; CLOCK=40; SCENARIO={scenario}; [ "$SCENARIO" != exact ] || CLOCK=80
HALT=""; WHY=""; NNOT=0; SNOT=0; SSKIP=0; RAN_NAMES=" "; JOB_LINES=(); STAND_LINES=()
date() {{ echo "$CLOCK"; }}
jf() {{ sed -n "s/^$2: //p" "$1"; }}
sed() {{ [ "$1" = -i ] || command sed "$@"; }}
power_ok() {{ return 0; }}
unlocked() {{ return 0; }}
capacity_check() {{
  echo "guard $*"; CAPACITY_WHY=""
  case "$1:$SCENARIO" in
    admit:refusal) CAPACITY_WHY="storage refusal"; return 75 ;;
    admit:wait) CLOCK=81 ;;
    admit:wait-exact) CLOCK=80; CAPACITY_WHY="storage deadline reached"; return 75 ;;
  esac
  return 0
}}
close_copies() {{ echo "closed"; CLOSE_LINES=(); [ "$SCENARIO" != close ] || CLOCK=81; }}
run_one() {{ echo "marker $2 $3"; echo "started: marker" >> "$1"; }}
run_{'standing' if mode == 'standing' else 'jobs'}
printf '%s\n' "${{JOB_LINES[@]-}}" "${{STAND_LINES[@]-}}"
''')
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                if scenario in ("refusal", "wait", "close"):
                    self.assertNotIn("started:", job.read_text())
                    self.assertIn("NOT STARTED", result.stdout)
                    self.assertIn("storage refusal" if scenario == "refusal" else "needs 2 min", result.stdout)
                    self.assertEqual("closed" in result.stdout, scenario == "close")
                else:
                    self.assertIn("started: marker", job.read_text())
                    self.assert_order(result.stdout, "guard ", "closed", "marker ", "guard after ")
                    if scenario == "standing":
                        self.assertIn("guard admit /gate-volume/out standing-example-output 80", result.stdout)
                        self.assertIn("marker standing 160", result.stdout)
                    if scenario in ("exact", "wait-exact"):
                        self.assertIn(f"guard continuous {root}/runs/day job-7-log 200", result.stdout)

    def test_gate_attempt_refused_retry_error_and_post_pressure(self):
        guarded = excerpt(GATE, "guarded_attempt() {", "}")
        loop = excerpt(GATE, "for item in $ITEMS; do", "# ---------------------------------------------------------------- defaults compare")
        for scenario in ("retry", "error", "post", "manual"):
            with self.subTest(scenario=scenario):
                with tempfile.TemporaryDirectory(dir="/private/tmp") as temporary:
                    outcome = shell(guarded + f'''
ITEMS=G1; BASELINE=""; CAND_APP=fake; INVALID=0; NERROR=0; OUT={shlex.quote(temporary)}
: > "$OUT/runs.tsv"
SCENARIO={scenario}; TRIES=0
trap 'echo "exit=$? invalid=$INVALID errors=$NERROR"' EXIT
default_runs() {{ echo 1; }}
capacity_check() {{
  [ "$SCENARIO" != manual ] || return 0
  echo "guard $*"
  if [ "$SCENARIO" = retry ] && [ "$1" = once ] && [ "$TRIES" = 1 ]; then return 1; fi
  if [ "$SCENARIO" = post ] && [ "$1" = after ]; then echo "CAPACITY pause post pressure"; fi
  return 0
}}
attempt() {{
  TRIES=$((TRIES + 1)); echo "attempt $TRIES"
  case "$SCENARIO" in retry) return 1 ;; error) return 2 ;; esac
  return 0
}}
sleep() {{ :; }}
log() {{ echo "$*"; }}
''' + loop + "\necho verdict-path\n")
                self.assertEqual(outcome.stderr, "")
                self.assertEqual(outcome.returncode, 75 if scenario == "retry" else 0)
                if scenario == "retry":
                    self.assert_order(outcome.stdout, "guard once G1-cand-1-try1", "attempt 1",
                                      "guard after G1-cand-1-try1", "re-recording once",
                                      "guard once G1-cand-1-try2", "exit=75 invalid=0 errors=0")
                    self.assertNotIn("attempt 2", outcome.stdout)
                    self.assertNotIn("verdict-path", outcome.stdout)
                else:
                    self.assertIn("verdict-path", outcome.stdout)
                    self.assertIn("errors=1" if scenario == "error" else "errors=0", outcome.stdout)
                    if scenario == "manual":
                        self.assertNotIn("guard ", outcome.stdout)
                    if scenario == "post":
                        self.assert_order(outcome.stdout, "attempt 1", "CAPACITY pause post pressure", "verdict-path")

    def test_gate_storage_exit_preserves_sha_and_surfaces_log(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as temporary:
            root = Path(temporary)
            for name in ("state", "runs/day", "builds"):
                (root / name).mkdir(parents=True)
            sha = root / "state/last-measured-sha"
            sha.write_text("old old-date\n")
            outcome = shell(excerpt(NIGHT, "run_gate() {", "}") + f'''
NIGHT={shlex.quote(temporary)}; ROOT=/root-volume; PERF=/gate-volume
DATE=day; STOP_EPOCH=200; GATE_LINES=(); LIST=""; N=""
capacity_check() {{ echo "guard $*"; }}
git() {{ case "$*" in *rev-parse*) echo new ;; esac; }}
night_built() {{ return 0; }}
close_copies() {{ echo closed; CLOSE_LINES=(); }}
env() {{
  echo "stop=$NIGHT_STOP_EPOCH $*"
  echo 'CAPACITY pause {{"reason":"fixture pressure"}}'
  printf '%s\n' native tail lines 'GATE: exit=75 pass=0 fail=0 noisy=0 invalid=0 error=0'
  return 75
}}
run_gate
echo "$GATE_VERDICT"
printf '%s\n' "${{GATE_LINES[@]}}"
''')
            self.assertEqual((outcome.returncode, outcome.stderr), (0, ""))
            self.assert_order(outcome.stdout, f"guard admit {root} gate-builds", "guard admit /gate-volume/out gate-output",
                              "closed", f"guard admit {root} gate-log", "guard admit /gate-volume/out gate-output",
                              "guard after /gate-volume/out/night-day gate-output", "STOPPED", "CAPACITY pause")
            self.assertEqual(sha.read_text(), "old old-date\n")
            self.assertFalse((root / "runs/day/prune.log").exists())
            self.assertIn("stop=200", (root / "runs/day/gate.out").read_text())

    def test_report_propagation_preserves_native_exit(self):
        source = excerpt(NIGHT, "job_done() {", "}")
        with tempfile.TemporaryDirectory(dir="/private/tmp") as temporary:
            root = Path(temporary)
            (root / "job").write_text("id: 7\nname: example\n")
            (root / "output").write_text('CAPACITY pause {"reason":"pressure"}\none\ntwo\nthree\n')
            for kind, rc in (("standing", 75), ("standing", 0), ("queue", 0)):
                result = shell(source + f'''
NIGHT={shlex.quote(temporary)}; DATE=day; JF="$NIGHT/job"; JOUT="$NIGHT/output"
JKIND={kind}; JRC={rc}; JSTOPPED=""; JLEFT=""; JSTART=50; JSTOP_HM=stop
NDONE=0; SFAILED=0; SDONE=0; STAND_LINES=(); JOB_LINES=(); RAN_NAMES=" "
jf() {{ sed -n "s/^$2: //p" "$1"; }}
date() {{ echo 60; }}
standing_diff() {{ echo diff; }}
mv() {{ :; }}
job_done
printf '%s\n' "${{STAND_LINES[@]-}}" "${{JOB_LINES[@]-}}"
''')
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertIn('CAPACITY pause {"reason":"pressure"}', result.stdout)
                self.assertIn("FAILED exit 75" if rc else "DONE", result.stdout)
                self.assertEqual("diff\n" in result.stdout, kind == "standing" and rc == 0)

    def test_runner_setup_and_guard_output_validation(self):
        gate_guard = excerpt(GATE, "capacity_check() {", "}")
        self.assert_order(excerpt(GATE, "# no Moonport process", "STARTED=1"),
                          "capacity_check once gate-setup", 'mkdir -p "$OUT"')
        self.assert_order(excerpt(NIGHT, "trap finish EXIT", "caffeinate -d"),
                          "power_ok", "unlocked", "capacity_check admit", "power_ok", "unlocked")
        valid = dict(unit="gate-setup", mode="once", path="/destination", epoch=100,
                     volume_bytes=100_000_000_000, physical_bytes=50_000_000_000,
                     important_bytes=None, probe_status="unqueried", budget_bytes=None,
                     headroom_bytes=50_000_000_000, band="normal", attempts=1,
                     elapsed_wait=0, reason="ok")
        manual = shell(gate_guard + """
unset NIGHT_STOP_EPOCH
python3() { echo unexpected-helper; return 2; }
capacity_check once gate-setup
""")
        self.assertEqual((manual.returncode, manual.stdout, manual.stderr), (0, "", ""))
        for result, text, expected in ((0, "CAPACITY allow " + json.dumps(valid), 0),
                                       (0, 'CAPACITY allow {"reason":"ok"}', 75),
                                       (0, "CAPACITY allow {bad}", 75),
                                       (0, "CAPACITY pause {\"reason\":\"pressure\"}", 75),
                                       (70, "CAPACITY error {\"reason\":\"invalid deadline\"}", 75),
                                       (2, "", 75)):
            outcome = shell(gate_guard + f'''
PERF={shlex.quote(str(PERF))}; OUT=/destination; STARTED=0; NIGHT_STOP_EPOCH=200
python3() {{
  if [ "$2" = -c ]; then {shlex.quote(sys.executable)} "$@"; return; fi
  printf '%s\n' {shlex.quote(text)}
  return {result}
}}
capacity_check once gate-setup || exit 75
''')
            self.assertEqual((outcome.returncode, outcome.stderr), (expected, ""))
            self.assertIn("CAPACITY " + ("allow" if expected == 0 else "error"), outcome.stdout)


def rig_stubs(refuse=""):
    return f'''
PERF={shlex.quote(str(PERF))}; OUT=/destination; NIGHT_STOP_EPOCH=2000; REFUSE={shlex.quote(refuse)}
python3() {{
  if [ "$2" = -c ]; then {shlex.quote(sys.executable)} "$@"; return; fi
  if [ "$3:$7" = "$REFUSE" ]; then
    printf 'CAPACITY pause {{"reason":"%s:%s:%s"}}\n' "$3" "$7" "$9"; return 75
  fi
  printf 'CAPACITY allow {{"reason":"%s:%s:%s","mode":"%s","unit":"%s","path":"/destination","epoch":100,"volume_bytes":100000000000,"physical_bytes":50000000000,"important_bytes":null,"probe_status":"unqueried","budget_bytes":null,"headroom_bytes":50000000000,"band":"normal","attempts":1,"elapsed_wait":0}}\n' "$3" "$7" "$9" "$3" "$7"
}}
alive() {{ return 0; }}
log() {{ :; }}
nap() {{ :; }}
park_pointer() {{ :; }}
sleep() {{ :; }}
'''


@unittest.skipUnless(RIGS.is_dir(), "private standing rigs absent from public checkout")
class RigTests(unittest.TestCase):
    assert_order = ShellTests.assert_order

    def test_audit_forms_and_failed_launch_teardown(self):
        guard = excerpt(MTAUDIT, "capacity_check() {", "}")
        attach = excerpt(MTAUDIT, "attach_loop() {", "}")
        launch = excerpt(MTAUDIT, "launch_loop() {", "}")
        for mode, refusal, expected in (
            ("attach_loop 1", "", 0), ("attach_loop 0", "", 0),
            ("attach_loop 1", "once:attach-cpu-tp", 75),
            ("launch_loop", "", 0), ("launch_loop", "once:launch-cpu-swiftui", 75),
            ("failed=1; launch_loop", "", 0),
            ("unset NIGHT_STOP_EPOCH; attach_loop 1", "", 0)
        ):
            with self.subTest(mode=mode, refusal=refusal):
                outcome = shell(guard + attach + launch + rig_stubs(refusal) + '''
ITEMS=cpu; DEADLINE=1820; SW_DROPPED=0; APP_EXIT=0; SKIP_TAG=""; failed=0; ENTER_NOTE="failure"
SETTLE=1; ABORT_NOTE=""
deadline_ok() { return 0; }
enter() { echo enter; }
leave() { echo leave; }
record() { echo "record $*"; }
launch_item() { echo "launch $*"; return "$failed"; }
stop_launched() { echo "teardown"; }
miss_rows() { echo "miss $*"; }
ax() { :; }
run_live_check() { echo "live $*"; }
trap 'echo "exit=$? $ABORT_NOTE"' EXIT
''' + mode)
                self.assertEqual((outcome.returncode, outcome.stderr), (expected, ""))
                text = outcome.stdout
                if refusal:
                    self.assertIn("exit=75 storage admission refused", text)
                    self.assertNotIn("live ", text)
                    self.assertNotIn("record Time Profiler", text)
                    self.assertNotIn("miss ", text)
                elif mode.startswith("unset"):
                    self.assertNotIn("CAPACITY", text)
                    self.assertIn("live both", text)
                elif mode.startswith("attach"):
                    if mode.endswith("1"):
                        self.assert_order(text, "once:attach-cpu-swiftui:1820", "record SwiftUI",
                                          "after:attach-cpu-swiftui:1820")
                    else:
                        self.assertNotIn("SwiftUI", text)
                    self.assert_order(text, "once:attach-cpu-tp:1820", "record Time Profiler",
                                      "after:attach-cpu-tp:1820", "live ")
                else:
                    self.assert_order(text, "once:launch-cpu-swiftui:1820", "launch cpu",
                                      "miss " if mode.startswith("failed") else "record SwiftUI",
                                      "teardown", "after:launch-cpu-swiftui:1820")
        for start in ("record() {", "launch_item() {", "env_probe() {"):
            self.assertNotIn("capacity_check", excerpt(MTAUDIT, start, "}"))

    def test_leak_first_cycle_and_final(self):
        guard = excerpt(LEAKCHECK, "capacity_check() {", "}")
        measured = excerpt(LEAKCHECK, "# ---------------------------------------------------------------- 9. first sample",
                           "# ---------------------------------------------------------------- 12. summary")
        self.assert_order(measured, 'capacity_check once "cycle-$next"', 'cstart=',
                          'sample "$CUR"', 'LAST_CYCLE=$(', 'capacity_check after "cycle-$CUR"')
        for refusal, expected in (("", 0), ("once:sample-000", 75),
                                  ("once:cycle-001", 75), ("once:sample-final", 75),
                                  ("after:cycle-001", 0)):
            outcome = shell(guard + rig_stubs(refusal) + '''
LOOP_DEADLINE=1100; APP_EXIT=0; LEAKS_FAIL3=0; LAST_CYCLE=0; IDLE=1; LEAK_RC=0
date() { echo 1000; }
sample() { echo "sample $1"; if [ "$1" != 000 ]; then LEAKS_FAIL3=1; return 1; fi; }
live_check() { echo live; }
check_c7() { :; }
pages_seq() { :; }
iphone_seq() { :; }
report_seq() { :; }
take_leaks() { echo "take $1"; }
stop_app() { echo stopped; }
trap 'echo "cleanup $?"' EXIT
''' + measured)
            self.assertEqual((outcome.returncode, outcome.stderr), (expected, ""))
            self.assertIn(f"cleanup {expected}", outcome.stdout)
            if refusal == "once:sample-000":
                self.assertNotIn("sample 000", outcome.stdout)
                self.assertNotIn("live\n", outcome.stdout)
            elif refusal == "once:cycle-001":
                self.assertNotIn("sample 001", outcome.stdout)
                self.assertNotIn("take final", outcome.stdout)
            elif refusal == "once:sample-final":
                self.assertNotIn("take final", outcome.stdout)
            else:
                self.assert_order(outcome.stdout, "once:sample-000:1100", "sample 000",
                                  "after:sample-000:1100", "live", "once:cycle-001:1100",
                                  "sample 001", "after:cycle-001:1100", "once:sample-final:2000",
                                  "take final", "after:sample-final:2000", "stopped")
                self.assertNotIn("cycle-002", outcome.stdout)
        self.assertNotIn("capacity_check", excerpt(LEAKCHECK, "take_leaks() {", "}"))

    def test_disk_launch_cycle_and_restore_failure(self):
        guard = excerpt(DWAUDIT, "capacity_check() {", "}")
        prelaunch = excerpt(DWAUDIT, "capacity_check once launch", 'CFFIXED_USER_HOME=')
        measured = excerpt(DWAUDIT, "# ---------------------------------------------------------------- 8. launch phase",
                           "# ---------------------------------------------------------------- 11. summary")
        self.assert_order(prelaunch, "capacity_check once launch", "LAUNCH_EPOCH=", "P_T=")
        self.assert_order(measured, "take launch", "capacity_check continuous launch", "+ LAST_CYCLE",
                          'boundary_rc" = 0', "cstart=", "hidden_seq", 'LAST_CYCLE=$(',
                          'capacity_check continuous "cycle-$CUR"', "stop_app", "capacity_check after terminal")
        for mode, refusal, fail, fit, expected in (
            ("night", "once:launch", 0, 1100, 75),
            ("night", "continuous:launch", 0, 1100, 75),
            ("night", "continuous:launch", 0, 1000, 0),
            ("night", "continuous:cycle-001", 0, 1100, 75),
            ("night", "continuous:cycle-001", 1, 1100, 0),
            ("files", "", 0, 1100, 0)
        ):
            outcome = shell(guard + rig_stubs(refusal) + f'''
MODE={mode}; END={fit}; LAST_CYCLE=50; APP_EXIT=0; RESTORE_RC={fail}
P_LOG=1; P_DISK=1; PID=10
date() {{ echo 1000; }}
ax() {{ echo enabled; }}
take() {{ echo "take $1"; }}
idle_vis_seq() {{ echo "cycle"; }}
pages_seq() {{ :; }}
iphone_seq() {{ :; }}
report_seq() {{ :; }}
hidden_seq() {{ echo "hidden $RESTORE_RC"; return "$RESTORE_RC"; }}
stop_app() {{ echo stop-app; }}
stop_fsu() {{ :; }}
trap 'echo "cleanup $?"' EXIT
''' + prelaunch + measured)
            self.assertEqual((outcome.returncode, outcome.stderr), (expected, ""))
            if refusal == "once:launch":
                self.assertNotIn("take launch", outcome.stdout)
            elif refusal == "continuous:launch":
                self.assertNotIn("\ncycle\n", outcome.stdout)
            else:
                self.assertEqual(outcome.stdout.count("\ncycle\n"), 1)
            if fail or fit == 1000:
                self.assert_order(outcome.stdout, "stop-app", "after:terminal:2000", "cleanup 0")
            if mode != "night":
                self.assertNotIn("CAPACITY", outcome.stdout)
        self.assertNotIn("capacity_check", excerpt(DWAUDIT, "take() {", "}"))

    def test_private_setup_before_writes_and_traps(self):
        for path in (MTAUDIT, LEAKCHECK, DWAUDIT):
            setup = excerpt(path, '# ---------------------------------------------------------------- state, logging',
                            "# NIGHT-STANDING-JOBS retention" if path != DWAUDIT else "# retention:")
            self.assert_order(setup, "OUT=", "capacity_check once setup", "mkdir -p")
            self.assertNotIn("trap ", setup)


if __name__ == "__main__":
    unittest.main()
