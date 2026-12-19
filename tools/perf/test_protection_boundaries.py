"""Exercise reused gate destinations and standing audit protection with fixtures."""

import importlib.util
import json
import os
from pathlib import Path
import shlex
import unittest


SPEC = importlib.util.spec_from_file_location(
    "test_night_protection", Path(__file__).with_name("test_night_protection.py"))
tests = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tests)


class ProtectionBoundaryTests(tests.Fixtures):
    def test_gate_claim_precedes_writes_to_reused_output(self):
        gate = tests.PERF / "gate.sh"
        setup = tests.excerpt(gate, "capacity_check once gate-setup ||", '[ -z "$FOREIGN_NOTE" ]')
        trap = tests.function(gate, "on_exit() {")
        bench = self.root / "tools/bench-app.sh"
        bench.parent.mkdir()
        bench.write_text('''#!/bin/bash
app="$2/MoonportBench.app"
mkdir -p "$app/Contents"
printf bench > "$app/Contents/fixture"
echo "$app"
''')
        bench.chmod(0o700)
        _, prior = self.build("protected result")
        log = self.night / "runs/day/gate.out"
        log.write_bytes(b"protected scheduler log")
        build = self.night / "builds/candidate"
        binary = build / "MoonportBench.app/Contents/fixture"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"protected bench data")
        payload = prior / "payload"
        sentinels = {path: path.read_bytes() for path in (log, binary, payload, self.registry)}

        for case, expected in (("log alias", 70), ("bench alias", 70), ("hard link", 70), ("plain", 0)):
            with self.subTest(case=case):
                output = self.out / ("custom " + case)
                output.mkdir()
                if case == "log alias":
                    (output / "gate.log").symlink_to(log)
                elif case == "bench alias":
                    (output / "apps").mkdir()
                    (output / "apps/cand").symlink_to(build)
                elif case == "hard link":
                    os.link(payload, output / "invalid.log")
                else:
                    (output / "summary.tsv").write_bytes(b"previous summary")
                    (output / "gate.log").write_bytes(b"previous log")
                    (output / "nested").mkdir()
                    (output / "nested/preserved").write_bytes(b"ordinary child")
                run = tests.bash(trap + self.shell_vars + f"OUT={shlex.quote(str(output))}\n" + '''
OUT_INPUT="$OUT"; NIGHT_GATE_SCOPE=""; ITEMS=G1; APP=fixture; BASELINE=""
PROTECTION_SCOPE=""; PROTECTION_ID=""; STARTED=0
VERDICT_DONE=0; NFAIL=0; NPASS=0; NNOISY=0; INVALID=0; NERROR=0
QUIET_EXIT=0; LS_DIRTY=0
capacity_check() { return 0; }
kill_tracked() { :; }
abspath() { printf '%s\n' "$1"; }
fatal() { echo "$2" >&2; exit "$1"; }
rm() { :; }
trap on_exit EXIT
''' + setup + "\nexit 0\n")
                self.assertEqual(run.returncode, expected, run.stderr)
                self.assertEqual({path: path.read_bytes() for path in sentinels}, sentinels)
                if expected:
                    self.assertIn("could not claim result directory", run.stderr)
                    self.assertFalse((output / "pids").exists())
                    self.assertFalse((output / "report.md").exists())
                else:
                    self.assertEqual((output / "gate.log").read_bytes(), b"")
                    self.assertEqual((output / "nested/preserved").read_bytes(), b"ordinary child")
                    self.assertEqual([path.read_bytes() for path in output.glob("summary-*.tsv")],
                                     [b"previous summary"])

    def test_reuse_compares_existing_protected_path_identity(self):
        kind = "gate:direct:full:G1"
        _, registered = self.build("protected run")
        scheduler = self.out / "custom caf\u00e9" / "scheduler"
        scheduler.mkdir(parents=True)
        for actual, alternate, leaf in (
            (registered, self.out / "Protected Run", "new output"),
            (scheduler.parent, self.out / "custom cafe\u0301", None),
        ):
            with self.subTest(path=actual):
                requested = alternate / leaf if leaf else alternate
                if alternate.exists() and alternate.samefile(actual):
                    with self.assertRaisesRegex(ValueError, "overlaps a protected path"):
                        tests.protection.begin(self.out, scheduler, requested, kind)
                    if leaf:
                        self.assertFalse((actual / leaf).exists())
                else:
                    self.assertEqual(tests.protection.begin(self.out, scheduler, requested, kind),
                                     "unmanaged")

    def test_dangling_job_alias_pins_future_descendant(self):
        prior, path = self.build("reviewed result")
        self.build("new usable result")
        self.review(prior)
        before = self.row(prior)
        self.assertTrue(before["candidate"])
        with tests.protection.eligible(self.out, self.night, prior, before["revision"]) as row:
            self.assertEqual(row["id"], prior)
        alias = self.root / "dangling alias"
        alias.symlink_to(path / "future directory")
        self.assertTrue(alias.is_symlink())
        self.assertFalse(alias.exists())
        (self.night / "queue/pending.job").write_text(f"cmd: echo '{alias}/future payload'\n")
        pinned = self.row(prior)
        self.assertEqual(pinned["revision"], before["revision"])
        self.assertFalse(pinned["candidate"])
        self.assertIn("referenced by queue/pending.job", pinned["reasons"])
        with self.assertRaisesRegex(ValueError, "protected"):
            with tests.protection.eligible(self.out, self.night, prior, before["revision"]):
                self.fail("referenced result received a grant")
        self.assertEqual((path / "payload").read_bytes(), b"fixture evidence\x00\xff")

    @unittest.skipUnless(tests.RIGS.is_dir(), "standing rigs are private")
    def test_nonfinal_app_exit_disqualifies_launch_audit(self):
        script = tests.RIGS / "MAIN-THREAD-AUDIT-rig/mtaudit.sh"
        setup = tests.excerpt(script, 'T_START="$(date +%s)"', 'PIDS="$OUT/pids"')
        traps = tests.excerpt(script, "cleanup() {", "# ---------------------------------------------------------------- helpers")
        launch = tests.excerpt(script, "launch_item() {", "# ---------------------------------------------------------------- 9.")
        source = script.read_text()
        visit = source[source.index("# ---------------------------------------------------------------- 9."):]

        for first_exit in (1, 0):
            with self.subTest(first_exit=first_exit):
                stamp = f"20261218-01020{first_exit}"
                code = self.shell_vars + f"FIRST_EXIT={first_exit}\n" + f"date() {{ echo {stamp}; }}\n"
                code += '''
NIGHT_PROTECTION_ROOT="$NIGHT"; FORM=launch; SMOKE=0; SUFFIX=""
ITEMS="cpu memory"; APP=fixture; BENCH_ID=fixture
CLEANED=0; FINAL_DONE=0; APP_EXIT=0; AUDIT_APP_EXIT=0; SIGNAME=""
ABORT_NOTE=""; SKIPPED=""; SW_DROPPED=0; LS_DIRTY=0
SETTLE=1; MD="$ROOT"
capacity_check() { :; }
stop_app() { :; }
stop_launched() { :; }
kill_tracked() { :; }
defaults() { :; }
rm() { :; }
write_tail() { printf 'MTAUDIT fixture\n' > "$OUT/verdict.txt"; }
reset_bench_state() { :; }
# The background stub stands in for an external command without the audit's EXIT trap.
xcrun() { trap - EXIT; }
track() { :; }
launched_pids() { printf 'fixture-pid\n'; }
sleep() { :; }
ax() { :; }
nap() { :; }
enter() { :; }
park_pointer() { :; }
deadline_ok() { :; }
run_live_check() { :; }
run_env_probe() { :; }
launch_app_attach() { APP_EXIT=0; }
record() {
  local template="$1" item="$2"
  awk -v item="$item" -v template="$template" 'BEGIN {
    OFS="\t"; $2=item; $3=template; $14=0; $16=1; $20=1; print
  }' >> "$MANIFEST"
  if [ "$template" = SwiftUI ] && [ "$item" = cpu ]; then APP_EXIT="$FIRST_EXIT"; fi
}
attach_loop() {
  local item
  for item in $ITEMS; do record "Time Profiler" "$item"; done
}
'''
                code += setup + 'HOMEDIR="$OUT/home"; MANIFEST="$OUT/manifest.tsv"\n'
                code += 'echo header > "$MANIFEST"\n'
                code += tests.function(script, "final_lines() {") + traps + launch + visit
                run = tests.bash(code)
                self.assertEqual((run.returncode, run.stderr), (0, ""))
                leaf = f"mtaudit.noindex/{stamp}"
                self.assertEqual(run.stdout.splitlines(), [
                    "MTAUDIT fixture", f"manifest: {self.out / leaf / 'manifest.tsv'}",
                    f"out: {self.out / leaf}",
                ])
                row = next(item for item in json.loads(self.registry.read_text())["runs"]
                           if item["path"] == leaf)
                self.assertEqual((row["outcome"], row["comparable"]), (0, first_exit == 0))


if __name__ == "__main__":
    unittest.main()
