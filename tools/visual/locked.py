"""Log immediate preflight under the lock, then exec the approved collector."""

from datetime import date
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


SURFACE = re.compile(
    r"(?:display=[1-9][0-9]* )?scale=2\.0 awake=true console=true logged_in=true locked=false permission=true\n\Z")
LOCAL_DATE = re.compile(r"\d{4}-\d{2}-\d{2} \S+ [+-]\d{4}\n\Z")
SOURCES = ("Now drawing from 'AC Power'", "Now drawing from 'Battery Power'")


def assertion_rows(raw, pid):
    return [row for row in raw.splitlines() if f"pid {pid}(caffeinate)" in row]


def require_assertions(rows, full=False):
    tags = ("PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep", "UserIsActive") if full else (
        "PreventUserIdleDisplaySleep",)
    if not all(any(tag in row for row in rows) for tag in tags):
        raise ValueError(f"caffeinate assertions missing: {rows!r}")


def check_observations(surface, observed, started, battery):
    if not SURFACE.fullmatch(surface):
        raise ValueError(f"immediate display preflight failed: {surface!r}")
    if not LOCAL_DATE.fullmatch(observed) or not LOCAL_DATE.fullmatch(started):
        raise ValueError(f"invalid job date: {observed!r} {started!r}")
    if (date.fromisoformat(observed[:10]) - date.fromisoformat(started[:10])).days not in (0, 1):
        raise ValueError(f"inconsistent job date: {observed!r} {started!r}")
    if not battery.splitlines() or battery.splitlines()[0] not in SOURCES:
        raise ValueError(f"unknown power source: {battery!r}")


def observe(log, argv):
    try:
        result = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=15)
    except subprocess.TimeoutExpired as error:
        print(f"preflight timeout: {argv!r} output={error.output!r}", file=log, flush=True)
        raise
    stdout = result.stdout.decode("utf-8", "strict")
    log.write(stdout)
    log.flush()
    if result.returncode:
        raise ValueError(f"preflight command failed: {argv!r} exit={result.returncode} output={stdout!r}")
    return stdout


def main(args):
    if len(args) != 8 or args[0] != "child" or args[-3] != "_collect":
        raise ValueError("expected child PREFLIGHT_LOG COMMAND... for the collector")
    with Path(args[1]).open("x", encoding="utf-8") as log:
        try:
            if not re.fullmatch(r"run-[0-9a-f]{32}", os.environ.get("MAC_LOCK_OWNER", "")):
                raise ValueError("missing guarded collector lock owner")
            request = Path(args[-2]).read_bytes()
            if hashlib.sha256(request).hexdigest() != args[-1]:
                raise ValueError("changed guarded collector request")
            config = json.loads(request)["config"]
            start_path = Path(__file__).with_name("job-start.txt")
            started = pinned(start_path, config).decode("utf-8", "strict")
            if started != config["guard"]["day"] + "\n":
                raise ValueError("job start differs from frozen day")
            awake = json.loads(pinned(start_path.with_name("caffeinate.json"), config))
            pid = awake["pid"]
            started_at = observe(log, ["/bin/ps", "-p", str(pid), "-o", "lstart="])
            if " ".join(started_at.split()) != awake["start"]:
                raise ValueError("caffeinate process start differs from frozen acquisition")
            require_assertions(assertion_rows(observe(log, ["/usr/bin/pmset", "-g", "assertions"]), pid))
            surface = observe(log, [str(Path(__file__).with_name("preflight"))])
            log.write("observed_local=")
            observed = observe(log, ["/bin/date", "+%F %Z %z"])
            log.write("job_start_local=" + started)
            battery = observe(log, ["/usr/bin/pmset", "-g", "batt"])
            check_observations(surface, observed, started, battery)
            print("guard_exit=0 kind=child", file=log)
            log.flush()
            os.fsync(log.fileno())
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            print(f"preflight failed: {error}", file=log, flush=True)
            raise
    os.execve(args[2], args[2:], os.environ)


def pinned(path, config):
    pin = config["pins"][str(path)]
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        data = handle.read()
        if ((info.st_dev, info.st_ino, info.st_size, hashlib.sha256(data).hexdigest())
                != (pin["device"], pin["inode"], pin["length"], pin["sha256"])):
            raise ValueError(f"changed immediate preflight input {path.name}")
    return data


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"preflight failed: {error}", file=sys.stderr)
        sys.exit(95)
