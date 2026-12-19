"""Exercise the protection contract in isolated trees with stubbed shell excerpts."""

import fcntl
import importlib.util
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


PERF = Path(__file__).resolve().parent
RIGS = PERF.parents[2] / "inputs"
SPEC = importlib.util.spec_from_file_location("night_protection", PERF / "night_protection.py")
protection = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(protection)
KIND = "gate:scheduled:full:G1,G9"
ERROR = (OSError, ValueError)


def excerpt(path, start, end):
    source = path.read_text()
    offset = source.index(start)
    return source[offset:source.index(end, offset + len(start))]


def function(path, signature):
    return excerpt(path, signature, "\n}\n") + "\n}\n"


def bash(source):
    return subprocess.run(["/bin/bash", "-u", "-c", source], capture_output=True, text=True,
                          timeout=20)


class Fixtures(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="protection ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.perf = self.root / "perf"
        self.out = self.perf / "out"
        self.out.mkdir(parents=True)
        self.night = self.root / "redirected scheduler"
        for subdir in ("queue", "standing", "runs/day", "state", "builds"):
            (self.night / subdir).mkdir(parents=True)
        self.registry = self.out / protection.REGISTRY
        shutil.copyfile(PERF / "night_protection.py", self.perf / "night_protection.py")
        self.shell_vars = f'''
PERF={shlex.quote(str(self.perf))}
ROOT={shlex.quote(str(self.root))}
NIGHT={shlex.quote(str(self.night))}
HOME="$ROOT/home"
OUT_ROOT="$PERF/out"
PROTECTION_NIGHT="$NIGHT"
'''

    def inventory(self):
        return protection.inventory(self.out, self.night)

    def row(self, run_id):
        return next(row for row in self.inventory() if row["id"] == run_id)

    def build(self, name, kind=KIND, rc=0, comparable=True, night=None, finish=True):
        night = night or self.night
        path = self.out / name
        run_id = protection.begin(self.out, night, path, kind)
        (path / "payload").write_bytes(b"fixture evidence\x00\xff")
        for leaf in protection.comparison_names(kind):
            (path / leaf).write_text(f"fixture comparison {name}\n")
        if finish:
            protection.finish(self.out, night, run_id, rc, comparable)
        return run_id, path

    def review(self, run_id):
        return protection.update_review(self.out, self.night, run_id, self.row(run_id)["revision"],
                                        {"conclusion": "Checked", "block": "NIGHT-STORAGE-MANAGEMENT"})

    def keep(self, run_id):
        return protection.update_review(self.out, self.night, run_id, self.row(run_id)["revision"])


class RegistryTests(Fixtures):
    def test_transitions_baselines_unknown_and_fresh_eligibility(self):
        pending, _ = self.build("pending run")
        before, _ = self.build("pinned before review")
        self.keep(before)
        prior, prior_path = self.build("superseded result")
        pinned, _ = self.build("pinned after review")
        self.review(pinned)
        self.keep(pinned)
        ref1, ref1_path = self.build("last pointer one")
        ref2, ref2_path = self.build("last pointer two")
        running, _ = self.build("lost finish", finish=False)
        baseline, _ = self.build("latest good")
        failure, _ = self.build("new failure", rc=70, comparable=False)
        paused, _ = self.build("new storage refusal", rc=75, comparable=False)
        for summary in ("missing", "empty", "changed"):
            run_id, path = self.build(summary + " summary")
            artifact = path / "summary.tsv"
            if summary == "missing":
                artifact.unlink()
            else:
                artifact.write_text("" if summary == "empty" else "edited evidence")
            self.assertIn("comparison evidence missing, empty or changed", self.row(run_id)["reasons"])
        partial, _ = self.build("partial", kind="gate:scheduled:partial:G1", comparable=False)
        different, _ = self.build("different scenario set", kind="gate:scheduled:full:G1")
        foreign, _ = self.build("foreign history", night=self.root / "foreign")
        (self.root / "foreign").symlink_to(self.night, target_is_directory=True)
        (self.out / "older unknown").mkdir()
        (self.out / "mtaudit.noindex" / "unregistered recording").mkdir(parents=True)
        (self.out / "alias").symlink_to(prior_path)
        for name, path in (("one", ref1_path), ("_two", ref2_path)):
            protection.publish(self.out, self.night, name, "20261218", path)
        for run_id in (prior, ref1, ref2, baseline, failure, paused, partial):
            self.review(run_id)
        for conclusion, block in ((" ", "block"), ("checked", "")):
            with self.assertRaisesRegex(ValueError, "conclusion and block"):
                protection.update_review(self.out, self.night, pending, self.row(pending)["revision"],
                                         {"conclusion": conclusion, "block": block})
        for run_id in (before, running):
            with self.assertRaisesRegex(ValueError, "cannot be reviewed"):
                self.review(run_id)
        with self.assertRaisesRegex(ValueError, "already finished"):
            protection.finish(self.out, self.night, pending, 0, True)
        rows = self.inventory()
        self.assertEqual([item["id"] for item in rows if item["candidate"]], [prior])
        reasons = {
            baseline: "latest usable comparison",
            before: "permanent keep",
            pinned: "permanent keep",
            pending: "pending review",
            running: "run has not finished",
            failure: "no later usable comparison",
            paused: "no later usable comparison",
            partial: "no later usable comparison",
            different: "latest usable comparison",
            foreign: "different night root",
            ref1: "referenced by standing/last-one",
            ref2: "referenced by standing/last-_two",
        }
        for run_id, reason in reasons.items():
            self.assertIn(reason, self.row(run_id)["reasons"])
        self.assertEqual(self.row(before)["state"], "KEEP")
        self.assertIsNone(self.row(before)["conclusion"])
        self.assertEqual(self.row(pinned)["conclusion"], "Checked")
        self.assertEqual(self.row(pending)["state"], "PENDING_REVIEW")
        self.assertEqual(self.row(running)["state"], "RUNNING")
        self.assertEqual(self.row(paused)["outcome"], 75)
        unknown = [item for item in rows if item["id"] is None]
        self.assertEqual({item["path"] for item in unknown},
                         {"older unknown", "mtaudit.noindex/unregistered recording", "alias"})
        for item in unknown:
            self.assertIsNone(item["kind"])
            self.assertIsNone(item["state"])
            self.assertFalse(item["candidate"])
        revision = self.row(prior)["revision"]
        contents = {leaf.name: leaf.read_bytes() for leaf in prior_path.iterdir()}
        with protection.eligible(self.out, self.night, prior, revision) as item:
            self.assertEqual(item["id"], prior)
        self.assertEqual({leaf.name: leaf.read_bytes() for leaf in prior_path.iterdir()}, contents)
        self.keep(prior)
        with self.assertRaisesRegex(ValueError, "stale"):
            with protection.eligible(self.out, self.night, prior, revision):
                self.fail("stale eligibility")

    def test_job_references_and_same_revision_repoint(self):
        prior, path = self.build("result with spaces")
        _, newer = self.build("newer result")
        self.review(prior)
        alias = self.root / "result alias"
        alias.symlink_to(path)
        queue = self.night / "queue/1.job"
        standing = self.night / "standing/2.job"
        references = (
            (queue, f"cmd: echo {path}/payload\n"),
            (standing, f"cmd: echo '{path}/payload'\n"),
            (queue, "cmd: echo " + str(path / "payload").replace(" ", "\\ ") + "\n"),
            (standing, f'cmd: echo path="{alias}/payload"\n'),
        )
        for source, body in references:
            with self.subTest(body=body):
                source.write_text(f"cmd: echo '{newer}/payload'\n")
                old = self.row(prior)
                self.assertTrue(old["candidate"])
                source.write_text(body)
                current = self.row(prior)
                self.assertEqual(old["revision"], current["revision"])
                self.assertIn(f"referenced by {source.parent.name}/{source.name}", current["reasons"])
                with self.assertRaisesRegex(ValueError, "protected"):
                    with protection.eligible(self.out, self.night, prior, old["revision"]):
                        self.fail("stale protection inputs")
                source.unlink()
        queue.symlink_to(path / "payload")
        with self.assertRaises(ERROR):
            self.inventory()
        queue.unlink()
        (self.night / "standing/last-invalid").write_text("broken pointer\n")
        with self.assertRaisesRegex(ValueError, "invalid standing pointer"):
            self.inventory()

    def test_identity_contention_and_invalid_metadata(self):
        prior, path = self.build("previous")
        self.build("latest")
        self.review(prior)
        revision = self.row(prior)["revision"]
        with protection.directory(self.out) as fd:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(ValueError, "busy"):
                self.inventory()
        original = self.registry.read_bytes()
        duplicate = json.loads(original)
        duplicate["runs"] *= 2
        for value in (b"invalid json", json.dumps(duplicate).encode()):
            self.registry.write_bytes(value)
            with self.assertRaises(ValueError):
                self.inventory()
        self.registry.write_bytes(original)
        original_path = self.root / "original directory"
        path.rename(original_path)
        path.mkdir()
        self.assertIn("result directory missing or changed", self.row(prior)["reasons"])
        with self.assertRaises(ValueError):
            with protection.eligible(self.out, self.night, prior, revision):
                self.fail("substituted directory")
        path.rmdir()
        path.symlink_to(original_path)
        with self.assertRaises(ERROR):
            protection.begin(self.out, self.night, path, KIND)
        self.assertFalse(self.row(prior)["candidate"])
        self.assertEqual((original_path / "payload").read_bytes(), b"fixture evidence\x00\xff")

    def test_unmanaged_gate_reuse_and_overlap(self):
        kind = "gate:direct:full:G1"
        custom = self.out / "custom location" / "results"
        for _ in range(2):
            self.assertEqual(protection.begin(self.out, self.night, custom, kind), "unmanaged")
        self.assertFalse(self.registry.exists())
        managed = self.out / "20261218-010203"
        run_id = protection.begin(self.out, self.night, managed, kind)
        self.assertEqual(self.row(run_id)["state"], "RUNNING")
        for path in (managed, managed / "nested", self.out / "night.noindex/state",
                     self.night / "state", self.out / "mtaudit.noindex"):
            with self.assertRaises(ERROR):
                protection.begin(self.out, self.night, path, kind)
        unmanaged = next(row for row in self.inventory() if row["path"] == "custom location")
        self.assertEqual(unmanaged["reasons"], ["unregistered history"])


class PublicShellTests(Fixtures):
    def test_gate_exit_normalization_partial_storage_and_collision(self):
        gate = PERF / "gate.sh"
        setup = excerpt(gate, "capacity_check once gate-setup ||", "# Bench copies:")
        starter = function(gate, "on_exit() {")
        cases = ((0, 1, 0, "full", 0, True), (1, 1, 2, "full", 1, True),
                 (1, 0, 0, "full", 70, False), (0, 1, 0, "partial", 0, False),
                 (75, 0, 0, "full", 75, False))
        for index, (rc, verdict, failures, scope, expected, comparable) in enumerate(cases, 1):
            leaf = f"night-202612{index:02}"
            out = self.out / leaf
            variables = self.shell_vars + f'''
OUT="$OUT_ROOT/{leaf}"; OUT_INPUT="$OUT"
NIGHT_GATE_SCOPE={scope}
ITEMS=" G9 G1"; PROTECTION_SCOPE=""; PROTECTION_ID=""; STARTED=0
VERDICT_DONE=0; NFAIL=0; NPASS=0; NNOISY=0; INVALID=0; NERROR=0
QUIET_EXIT=0; LS_DIRTY=0
capacity_check() {{ return 0; }}
kill_tracked() {{ :; }}
fatal() {{ echo "$2" >&2; exit "$1"; }}
trap on_exit EXIT
'''
            outcome = bash(starter + variables + setup + f'''
mkdir -p "$OUT/apps"
printf '%s\n' 'fake comparison' > "$OUT/summary.tsv"
NFAIL={failures}; VERDICT_DONE={verdict}
exit {rc}
''')
            self.assertEqual(outcome.returncode, expected, outcome.stderr)
            self.assertEqual(outcome.stdout.splitlines()[-1],
                             f"GATE: exit={expected} pass=0 fail={failures} noisy=0 invalid=0 error=0")
            self.assertEqual((out / "report.md").read_text(), outcome.stdout)
            self.assertFalse((out / "apps").exists())
            run = next(run for run in json.loads(self.registry.read_text())["runs"] if run["path"] == leaf)
            self.assertEqual((run["outcome"], run["comparable"]), (expected, comparable))
            self.assertEqual(run["kind"], f"gate:scheduled:{scope}:G1,G9")
            collision_sentinel = out / "apps/previous"
            collision_sentinel.parent.mkdir()
            collision_sentinel.write_bytes(b"existing bench output")
            collision = bash(starter + variables + setup)
            self.assertEqual(collision.returncode, 70, collision.stderr)
            self.assertEqual(collision_sentinel.read_bytes(), b"existing bench output")
            pre_setup = bash(starter + variables + "capacity_check() { return 75; }\n" + setup)
            self.assertEqual(pre_setup.returncode, 75)
            self.assertEqual(collision_sentinel.read_bytes(), b"existing bench output")
        self.assertEqual(len(self.inventory()), len(cases))

    def test_night_gate_sha_rules_and_retains_builds(self):
        night_script = PERF / "night.sh"
        code = function(night_script, "run_gate() {")
        code += excerpt(night_script, "night_built() {", "\nrun_gate() {")
        builds = self.night / "builds"
        for name in ("candidate", "baseline arm", "historical arm"):
            result = builds / name
            (result / "MoonportBench.app").mkdir(parents=True)
            (result / "build.ok").write_bytes(name.encode())
        sentinels = {f"night-202601{index + 10}" for index in range(7)}
        for name in sentinels:
            result = self.out / name
            result.mkdir()
            (result / "sentinel").write_text(result.name)
        sha = self.night / "state/last-measured-sha"
        base_vars = self.shell_vars + '''
DATE=day; STOP_EPOCH=200; GATE_LINES=(); N=3
capacity_check() { return 0; }
git() { case "$*" in *rev-parse*) echo "$SHA_FIXTURE" ;; esac; }
close_copies() { CLOSE_LINES=(); }
env() {
  printf '%s\n' "scope=$NIGHT_GATE_SCOPE" "root=$NIGHT_PROTECTION_ROOT" "$*"
  printf 'GATE: exit=%s pass=0 fail=%s noisy=0 invalid=0 error=0\n' "$RC" "$FAILURES"
  return "$RC"
}
'''
        for rc, failures, selection, verdict, updated in (
            (0, 0, "all", "PASS", True), (1, 2, "all", "FAIL", True),
            (1, 0, "all", "ERROR", False), (75, 0, "all", "STOPPED", False),
            (0, 0, "G1", "PASS", False),
        ):
            with self.subTest(rc=rc, failures=failures, selection=selection):
                sha.write_text("previous yesterday\n")
                result = bash(code + base_vars + f'''
RC={rc}; FAILURES={failures}; LIST={selection}; SHA_FIXTURE=candidate
run_gate
echo "$GATE_VERDICT"
''')
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertTrue(result.stdout.startswith(verdict), result.stdout)
                self.assertEqual(sha.read_text().split()[0], "candidate" if updated else "previous")
                native = (self.night / "runs/day/gate.out").read_text()
                self.assertIn("scope=" + ("full" if selection == "all" else "partial"), native)
                self.assertIn(f"root={self.night}", native)
        incomplete = builds / "unfinished"
        incomplete.mkdir()
        (incomplete / "pending").write_text("partial evidence")
        result = bash(code + base_vars + '''
SHA_FIXTURE=unfinished; LIST=all
run_gate
echo "$GATE_VERDICT"
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("blocked by existing incomplete build", result.stdout)
        self.assertEqual((incomplete / "pending").read_text(), "partial evidence")
        for name in ("candidate", "baseline arm", "historical arm"):
            self.assertEqual((builds / name / "build.ok").read_bytes(), name.encode())
        self.assertEqual({path.name for path in self.out.iterdir()}, sentinels)
        for path in self.out.iterdir():
            self.assertEqual((path / "sentinel").read_text(), path.name)

    def test_standing_pointer_done_only_and_atomic_failed_publish(self):
        night_script = PERF / "night.sh"
        code = function(night_script, "job_done() {") + function(night_script, "standing_diff() {")
        job = self.night / "standing/1.job"
        job.write_text("id: 7\nname: fixture\n")
        output = self.night / "runs/day/standing-fixture.out"
        pointer = self.night / "standing/last-fixture"
        first, second = self.out / "old result", self.out / "new result"
        first.mkdir()
        second.mkdir()
        output.write_text(f"verdict\nout: {second}\n")
        protection.publish(self.out, self.night, "fixture", "old", first)
        vars = self.shell_vars + '''
JF="$NIGHT/standing/1.job"; JOUT="$NIGHT/runs/day/standing-fixture.out"
JKIND=standing; DATE=day; JSTOPPED=""; JLEFT=""; JSTART=50; JSTOP_HM=stop
NDONE=0; SFAILED=0; SDONE=0; SCHANGED=0; STAND_LINES=(); JOB_LINES=(); RAN_NAMES=" "
jf() { sed -n "s/^$2: //p" "$1"; }
date() { echo 60; }
python3() {
  if [ "$1" = -I ]; then echo CHANGED; else command python3 "$@"; fi
}
'''
        def invoke(rc):
            return bash(code + vars + f'''
JRC={rc}
job_done
printf '%s\n' "$SCHANGED" "${{STAND_LINES[@]-}}"
''')

        old = pointer.read_bytes()
        failed = invoke(75)
        self.assertIn("FAILED exit 75", failed.stdout)
        self.assertEqual(pointer.read_bytes(), old)
        self.assertIn("diff vs night old: CHANGED", invoke(0).stdout)
        self.assertEqual(pointer.read_text(), f"day\t{second}\n")
        # The publisher must refuse to replace a pointer it cannot open safely.
        saved = pointer.with_name("saved-pointer")
        pointer.rename(saved)
        pointer.symlink_to(saved)
        failed_write = invoke(0)
        self.assertIn("could not update standing/last-fixture", failed_write.stdout)
        self.assertTrue(pointer.is_symlink())
        self.assertEqual(saved.read_text(), f"day\t{second}\n")


@unittest.skipUnless(RIGS.is_dir(), "standing rigs are private")
class StandingShellTests(Fixtures):
    def test_rig_success_early_exit_signal_and_repeated_cleanup(self):
        for folder, name in (("MAIN-THREAD-AUDIT", "mtaudit"),
                             ("MEMORY-LEAK-CHECK", "leakcheck"),
                             ("DISK-WRITE-AUDIT", "dwaudit")):
            script = RIGS / (folder + "-rig") / (name + ".sh")
            setup = excerpt(script, 'T_START="$(date +%s)"', 'PIDS="$OUT/pids"')
            traps = excerpt(script, "cleanup() {", "# ---------------------------------------------------------------- helpers")
            source = script.read_text()
            summary = source[source.index(", cleanup, last three lines"):]
            # Keep the native final lines and cleanup entry points. No app or live data
            # is involved and all process, capture and preferences calls are stubbed.
            tail = ("final_lines() { :; }\n" if name != "mtaudit"
                    else function(script, "final_lines() {"))
            for index, (scenario, expected) in enumerate((("success", 0), ("early", 70), ("signal", 143))):
                with self.subTest(name=name, scenario=scenario):
                    fixture_date = f"20261218-01020{index}"
                    code = self.shell_vars + f'''
NIGHT_PROTECTION_ROOT="$NIGHT"
SUMMARY_DONE=0; CLEANED=0; FINAL_DONE=0; APP_EXIT=0; AUDIT_APP_EXIT=0
SIGNAME=""; ABORT_NOTE=""; SKIPPED=""; SW_DROPPED=0; LS_DIRTY=0
LEAKS_FAIL3=0; RESTORE_FAIL=0; SHA=fixture; BENCH_ID=fixture
ITEMS=cpu; FORM=attach; SMOKE=0; LC_DONE=1; MODE=night; END=1; SUFFIX=""
MD="$ROOT"
date() {{ echo {fixture_date}; }}
capacity_check() {{ :; }}
stop_app() {{ echo cleanup >> "$ROOT/{name}-{index}.cleanup"; }}
stop_launched() {{ :; }}
stop_fsu() {{ :; }}
kill_tracked() {{ :; }}
write_tail() {{ :; }}
write_summary() {{ :; }}
defaults() {{ :; }}
'''
                    code += setup + 'MANIFEST="$OUT/manifest.tsv"\n' + tail + traps
                    if scenario == "success":
                        if name == "mtaudit":
                            code += '''
echo 'MTAUDIT fixture' > "$OUT/verdict.txt"
awk 'BEGIN {
  OFS="\t"; print "header"
  $2="cpu"; $3="SwiftUI"; $14=0; $16=1; $20=1; print
  $3="Time Profiler"; print
}' > "$MANIFEST"
'''
                        elif name == "leakcheck":
                            code += '''
echo 'LEAKCHECK fixture' > "$OUT/summary.md"
printf '%s\n' header '000,,,,,,,,,,,,0' '001,,,,,,,,,,,,0' 'final,,,,,,,,,,,,0' > "$OUT/samples.csv"
'''
                        else:
                            code += '''
echo 'DWAUDIT fixture' > "$OUT/summary.md"
printf '%s\n' header 'launch,1' > "$OUT/samples.csv"
'''
                        code += "cleanup\n# " + summary
                    elif scenario == "early":
                        code += "exit 70\n"
                    else:
                        code += 'kill -TERM "$$"\n'
                    outcome = bash(code)
                    self.assertEqual(outcome.returncode, expected, outcome.stderr)
                    self.assertEqual((self.root / f"{name}-{index}.cleanup").read_text(), "cleanup\n")
                    path = f"{name}.noindex/{fixture_date}"
                    run = next(item for item in json.loads(self.registry.read_text())["runs"]
                               if item["path"] == path)
                    self.assertEqual((run["outcome"], run["comparable"], run["state"]),
                                     (expected, scenario == "success", "PENDING_REVIEW"))
                    if scenario == "success":
                        self.assertTrue(outcome.stdout.splitlines()[-3].startswith(name.upper()))
                        self.assertEqual(outcome.stdout.splitlines()[-1], f"out: {self.out / path}")


def inspect_identity():
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="protection-inspect ") as temporary:
        root = Path(temporary)
        out, night = root / "out", root / "night"
        for name in ("first result", "second result"):
            path = out / name
            run_id = protection.begin(out, night, path, KIND)
            with protection.directory(out) as fd, protection.regular(fd, protection.REGISTRY) as (stream, _):
                data = json.load(stream)
            record = next(run for run in data["runs"] if run["id"] == run_id)
            recorded = f'{record["device"]} {record["inode"]}'
            actual = subprocess.check_output(["/usr/bin/stat", "-f", "%d %i", str(path)], text=True).strip()
            print(f"{name}: helper={recorded} stat={actual}")
            if recorded != actual:
                raise AssertionError("directory identity disagrees with stat")
            path.rename(root / name)
            path.mkdir()
            try:
                protection.finish(out, night, run_id, 70, False)
            except protection.ProtectionError as exc:
                if "identity changed" not in str(exc):
                    raise
                print(f"{name}: substituted directory rejected")
            else:
                raise AssertionError("substituted directory accepted")


if __name__ == "__main__":
    if sys.argv[1:] == ["--inspect"]:
        inspect_identity()
    else:
        unittest.main()
