import os
from pathlib import Path
import re
import subprocess
import sys
import time


def check():
    battery = subprocess.run(["/usr/bin/pmset", "-g", "batt"], check=True,
                             capture_output=True, text=True, timeout=5).stdout
    settings = subprocess.run(["/usr/bin/pmset", "-g"], check=True,
                               capture_output=True, text=True, timeout=5).stdout
    low_power = re.findall(r"^\s*lowpowermode\s+(\d+)\s*$", settings, re.M)
    source = battery.splitlines()[0]
    print(f"power_source={source} lowpowermode={low_power} readings={battery.splitlines()[1:]}", flush=True)
    if source not in ("Now drawing from 'AC Power'", "Now drawing from 'Battery Power'") or low_power not in (["0"], ["1"]):
        sys.exit(97)


if __name__ == "__main__":
    try:
        check()
        if len(sys.argv) > 1:
            if not os.environ.get("MAC_LOCK_OWNER"):
                sys.exit("missing lock owner")
            deadline = Path(__file__).with_name("bench-deadline.txt")
            if time.clock_gettime_ns(time.CLOCK_MONOTONIC) / 1_000_000_000 >= float(deadline.read_text()):
                sys.exit(124)
            os.execvpe(sys.argv[1], sys.argv[1:], os.environ)
    except (OSError, subprocess.SubprocessError, ValueError, IndexError) as err:
        print(f"power guard failed: {err}", file=sys.stderr, flush=True)
        sys.exit(97)
