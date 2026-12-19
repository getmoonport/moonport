"""Exercise late storage decisions with simulated preparation and helper responses."""

import importlib.util
from pathlib import Path
import shlex
import sys
import tempfile
import unittest


SPEC = importlib.util.spec_from_file_location(
    "test_night_capacity", Path(__file__).with_name("test_night_capacity.py"))
tests = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tests)


class CapacityBoundaryTests(unittest.TestCase):
    assert_order = tests.ShellTests.assert_order

    def test_build_cutoff_after_fetch_and_archive(self):
        run_gate = tests.excerpt(tests.NIGHT, "run_gate() {", "}")
        for slow_step in ("fetch", "archive", "neither"):
            with tempfile.TemporaryDirectory(dir="/private/tmp") as temporary, self.subTest(
                    slow_step=slow_step):
                root = Path(temporary)
                (root / "runs/day").mkdir(parents=True)
                source = root / "src"
                source.mkdir()
                build = source / "build_app.sh"
                build.write_text('#!/bin/bash\necho build\nexit 1\n')
                build.chmod(0o700)
                outcome = tests.shell(run_gate + f'''
NIGHT={shlex.quote(temporary)}; ROOT=/repo; PERF=/perf; DATE=day; STOP_EPOCH=200
SLOW={slow_step}; SRC=""
echo 100 > "$NIGHT/clock"
capacity_check() {{
  local now="$(cat "$NIGHT/clock")"
  echo "guard $1 $3 at $now"
  if [ "$now" -ge "$4" ]; then CAPACITY_WHY="deadline reached"; return 75; fi
}}
night_built() {{ return 1; }}
git() {{
  case "$*" in
    *fetch*) if [ "$SLOW" = fetch ]; then echo 200 > "$NIGHT/clock"; fi ;;
    *rev-parse*) echo candidate ;;
    *archive*) if [ "$SLOW" = archive ]; then echo 200 > "$NIGHT/clock"; fi; echo archive ;;
  esac
}}
mktemp() {{ echo "$NIGHT/src"; }}
tar() {{ cat; }}
rm() {{ :; }}
run_gate
echo "$GATE_VERDICT"
''')
                self.assertEqual((outcome.returncode, outcome.stderr), (0, ""))
                log = root / "runs/day/build.log"
                if slow_step == "fetch":
                    self.assert_order(outcome.stdout, "guard admit gate-builds at 100",
                                      "guard once gate-builds at 200", "SKIPPED — deadline reached")
                    self.assertNotIn("archive", outcome.stdout)
                    self.assertFalse(log.exists())
                elif slow_step == "archive":
                    self.assert_order(outcome.stdout, "guard once gate-builds at 100", "archive",
                                      "guard once gate-builds at 200", "SKIPPED — deadline reached")
                    self.assertFalse(log.exists())
                else:
                    self.assert_order(outcome.stdout, "guard once gate-builds at 100", "archive",
                                      "guard once gate-builds at 100", "ERROR — build of candidate failed")
                    self.assertEqual(log.read_text(), "build\n")

    @unittest.skipUnless(tests.RIGS.is_dir(), "private standing rigs absent from public checkout")
    def test_audit_probe_cutoff_after_compilation(self):
        functions = (tests.excerpt(tests.MTAUDIT, "env_probe() {", "}") +
                     tests.excerpt(tests.MTAUDIT, "run_env_probe() {", "}"))
        launch = tests.excerpt(tests.MTAUDIT, "# ---------------------------------------------------------------- 9. visit",
                               "  launch_loop")
        self.assertIn("  run_env_probe\n", launch)
        for slow in (0, 1):
            with tempfile.TemporaryDirectory(dir="/private/tmp") as temporary, self.subTest(slow=slow):
                root = Path(temporary)
                outcome = tests.shell(functions + f'''
OUT={shlex.quote(temporary)}; BIN="$OUT"; HOMEDIR=/bench; REAL_HOME=/real
CLOCK=100; DEADLINE=120; SLOW={slow}
swiftc() {{ if [ "$SLOW" = 1 ]; then CLOCK=120; fi; }}
capacity_check() {{
  echo "guard $1 $2 at $CLOCK"
  if [ "$1" = once ] && [ "$CLOCK" -ge "$DEADLINE" ]; then exit 75; fi
}}
xcrun() {{
  echo record
  printf '%s\\n' "HOME=$HOMEDIR" "APPSUP=$HOMEDIR/Library/Application Support" > "${{@: -1}}"
  CLOCK=121
}}
log() {{ :; }}
fatal() {{ exit "$1"; }}
refuse() {{ exit 65; }}
run_env_probe
''')
                self.assertEqual((outcome.returncode, outcome.stderr), (75 if slow else 0, ""))
                capture = root / "probe/rec.txt"
                if slow:
                    self.assertEqual(outcome.stdout, "guard once env-probe at 120\n")
                    self.assertFalse(capture.exists())
                else:
                    self.assert_order(outcome.stdout, "guard once env-probe at 100",
                                      "guard after env-probe at 121", "env probe ok")
                    self.assertEqual(capture.read_text(), "record\n")

    @unittest.skipUnless(tests.RIGS.is_dir(), "private standing rigs absent from public checkout")
    def test_truncated_child_allow_is_an_error(self):
        for path in (tests.GATE, tests.MTAUDIT, tests.LEAKCHECK, tests.DWAUDIT):
            with self.subTest(script=path.name):
                guard = tests.excerpt(path, "capacity_check() {", "}")
                outcome = tests.shell(guard + f'''
PERF={shlex.quote(str(tests.PERF))}; OUT=/destination; STARTED=0
MODE=night; NIGHT_STOP_EPOCH=200; DEADLINE=190; END=190
python3() {{
  if [ "$2" = -c ]; then {shlex.quote(sys.executable)} "$@"; return; fi
  printf '%s\\n' 'CAPACITY allow {{"reason":"truncated"}}'
}}
capacity_check once setup || exit 75
''')
                self.assertEqual((outcome.returncode, outcome.stderr), (75, ""))
                self.assertEqual(outcome.stdout,
                                 'CAPACITY error {"reason":"capacity helper missing or invalid response"}\n')


if __name__ == "__main__":
    unittest.main()
