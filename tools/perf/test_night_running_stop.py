"""Exercise queue stop selection using isolated state and simulated process listings."""

from pathlib import Path
import subprocess
import tempfile
import unittest


NIGHT = Path(__file__).with_name("night.sh")


def function(name):
    with NIGHT.open(encoding="utf-8") as source:
        for line in source:
            if line.startswith(f"{name}() {{"):
                lines = [line]
                break
        else:
            raise AssertionError(f"missing {name} in {NIGHT.name}")
        for line in source:
            lines.append(line)
            if line == "}\n":
                return "".join(lines)
    raise AssertionError(f"missing closing brace for {name} in {NIGHT.name}")


SIMULATED_COMMANDS = r'''
NIGHT="$1"
DEFAULT_STOP="09:00"
DATE="20261220"
date() { [ "$1" = +%s ] && echo 1000; }
ps() {
  local pid parent command_line
  [ "$*" = "-o ppid= -p $4" ] || return 2
  if [ "$4" = "$$" ]; then echo 20; return; fi
  while read -r pid parent command_line; do
    if [ "$pid" = "$4" ]; then echo "$parent"; return; fi
  done < "$NIGHT/processes"
  return 1
}
pgrep() {
  local pid parent command_line status=1
  local ancestors=0
  if [ "$1" = -a ]; then ancestors=1; shift; fi
  [ "$#" = 2 ] && [ "$1" = -f ] || return 2
  while read -r pid parent command_line; do
    if [ "$pid" = 10 ] && [ "$ancestors" = 0 ]; then continue; fi
    if [[ "$command_line" =~ $2 ]]; then echo "$pid"; status=0; fi
  done < "$NIGHT/processes"
  return "$status"
}
'''


class RunningStopTests(unittest.TestCase):
    def check_stop(self, processes, record, running, busy_status):
        functions = "".join(function(name) for name in
                            ("busy", "stop_night", "tonight_stop", "running_stop", "next_stop"))
        with tempfile.TemporaryDirectory(dir="/private/tmp") as temporary:
            root = Path(temporary)
            (root / "state").mkdir()
            if record is not None:
                (root / "state" / "running-stop").write_text(record + "\n", encoding="utf-8")
            (root / "processes").write_text(
                "20 10 /bin/bash queue-job.sh\n" + processes, encoding="utf-8"
            )
            result = subprocess.run(
                ["/bin/bash", "-uo", "pipefail", "-c", functions + SIMULATED_COMMANDS + r'''
stop="$(running_stop)"; printf '%s:%s\n' "$?" "$stop"
next_stop 02
busy; printf '%s\n' "$?"
''', "bash", temporary],
                capture_output=True, text=True, timeout=10,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(result.stdout.splitlines(), [
            f"0:{running}" if running else "1:", running or "09:00", str(busy_status),
        ])

    def test_ancestor_run(self):
        self.check_stop("10 1 /bin/bash /checkout with spaces/tools/perf/night.sh --run\n",
                        "2000 07:30 10", "07:30", 1)

    def test_external_run(self):
        self.check_stop("30 1 bash tools/perf/night.sh --run --now --stop 07:30\n",
                        "2000 07:30 30", "07:30", 0)

    def test_stale_record(self):
        self.check_stop("", "2000 07:30 30", None, 1)

    def test_invalid_or_missing_record(self):
        for record in (None, "invalid 07:30 30", "2000 24:00 30"):
            with self.subTest(record=record):
                self.check_stop("30 1 bash tools/perf/night.sh --run\n", record, None, 0)

    def test_expired_record(self):
        for record in ("999 07:30 30", "1000 07:30 30"):
            with self.subTest(record=record):
                self.check_stop("30 1 bash tools/perf/night.sh --run\n", record, None, 0)

    def test_gate_only(self):
        self.check_stop("30 1 bash tools/perf/gate.sh --quick\n", "2000 07:30 30", None, 0)

    def test_dead_writer_with_jobless_run(self):
        self.check_stop("40 1 bash tools/perf/night.sh --run --now\n", "2000 07:30 30", None, 0)

    def test_old_two_field_record(self):
        self.check_stop("30 1 bash tools/perf/night.sh --run --now --stop 07:30\n", "2000 07:30", None, 0)

    def test_non_numeric_pid(self):
        self.check_stop("30 1 bash tools/perf/night.sh --run\n", "2000 07:30 x", None, 0)


if __name__ == "__main__":
    unittest.main()
