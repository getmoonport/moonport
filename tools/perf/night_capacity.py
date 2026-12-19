"""Storage admission for overnight measurements. All capacities are decimal bytes."""

import argparse
import json
import math
import os
import re
import shutil
import stat
import subprocess
import time


PHYSICAL_FLOOR = 5_000_000_000
MINIMUM = 15_000_000_000
WARNING = 25_000_000_000
NORMAL = 40_000_000_000
WAIT_LIMIT = 300
RETRY_INTERVAL = 30
PROBE_LIMIT = 10
EXIT_CODES = {"allow": 0, "pause": 75, "error": 70}
PROBE = """
import Foundation
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
if let capacity = values.volumeAvailableCapacityForImportantUsage {
    print(capacity)
} else {
    print("nil")
}
"""


def decimal(raw):
    if not re.fullmatch(r"[0-9]+", raw):
        raise ValueError("expected nonnegative decimal bytes or epoch seconds")
    return int(raw)


def classify(free, important, budget):
    headroom = max(free, important or free) - (budget or 0)
    if free < PHYSICAL_FLOOR or headroom < MINIMUM:
        return headroom, "pause"
    if headroom >= NORMAL:
        return headroom, "normal"
    if headroom >= WARNING:
        return headroom, "warning"
    return headroom, "deficit"


def read_volume(path):
    directory = os.path.abspath(path)
    while True:
        try:
            info = os.stat(directory)
        except FileNotFoundError:
            parent = os.path.dirname(directory)
            if parent == directory:
                raise
            directory = parent
        else:
            break
    if not stat.S_ISDIR(info.st_mode):
        raise NotADirectoryError(directory)
    usage = shutil.disk_usage(directory)
    if os.stat(directory).st_dev != info.st_dev:
        raise ValueError("output volume changed during physical read")
    return directory, info.st_dev, usage.total, usage.free


def important_capacity(directory, timeout, run=subprocess.run):
    env = dict(os.environ, CLANG_MODULE_CACHE_PATH="/private/tmp/clang-cache",
               SWIFTPM_MODULECACHE_OVERRIDE="/private/tmp/swiftpm-cache")
    try:
        result = run(["/usr/bin/swift", "-e", PROBE, directory],
                     env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                     check=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except (OSError, subprocess.CalledProcessError):
        return None, "unavailable"
    raw = result.stdout.strip()
    if raw == b"nil":
        return None, "nil"
    try:
        return decimal(raw.decode("ascii")), "valid"
    except ValueError:
        return None, "malformed"


def new_record(mode, path, unit):
    return dict(unit=unit, mode=mode, path=path, epoch=None, volume_bytes=None,
                physical_bytes=None, important_bytes=None, probe_status="unqueried",
                budget_bytes=None, headroom_bytes=None, band=None, attempts=0,
                elapsed_wait=0, reason=None)


def validate_record(source, status):
    record = json.load(source)
    if not isinstance(record, dict) or not isinstance(record.get("reason"), str):
        raise ValueError("invalid capacity record")
    if status == "allow":
        fields = (
            (("unit", "mode", "path", "probe_status", "band"), (str,)),
            (("epoch", "volume_bytes", "physical_bytes", "headroom_bytes", "attempts"), (int,)),
            (("important_bytes", "budget_bytes"), (int, type(None))),
            (("elapsed_wait",), (int, float)),
        )
        for names, types in fields:
            if any(name not in record or type(record[name]) not in types for name in names):
                raise ValueError("invalid capacity allow record")
        elapsed = record["elapsed_wait"]
        if type(elapsed) is float and not math.isfinite(elapsed):
            raise ValueError("invalid capacity wait time")
    return record


def decide(mode, path, unit, deadline_arg=None, budget_arg=None, *,
           wall=time.time, monotonic=time.monotonic, sleep=time.sleep,
           read=read_volume, probe=important_capacity):
    record = new_record(mode, path, unit)
    start = monotonic()
    limit = start + WAIT_LIMIT

    def finish(status, reason):
        now, elapsed = wall(), monotonic() - start
        if status == "allow":
            if deadline is not None and now >= deadline:
                status, reason = "pause", "deadline reached"
            elif elapsed >= WAIT_LIMIT:
                status, reason = "pause", "capacity time budget exhausted"
        record.update(epoch=int(now), elapsed_wait=round(elapsed, 3), reason=reason)
        return status, record

    try:
        deadline = None if deadline_arg is None else decimal(deadline_arg)
    except ValueError:
        return finish("error", "invalid deadline")
    try:
        record["budget_bytes"] = budget = None if budget_arg is None else decimal(budget_arg)
    except ValueError:
        return finish("error", "invalid NIGHT_NEXT_BYTES")

    def remaining():
        now = wall()
        left = limit - monotonic()
        if deadline is not None and deadline <= now + left:
            return deadline - now, "deadline reached"
        return left, "capacity time budget exhausted"

    def sample():
        directory, device, total, free = read(path)
        if type(total) is not int or type(free) is not int or not 0 <= free <= total or total <= 0:
            raise ValueError("invalid physical capacity")
        record.update(volume_bytes=total, physical_bytes=free)
        headroom, band = classify(free, None, budget)
        record.update(headroom_bytes=headroom, band=band)
        return directory, device, total, free

    while True:
        left, cutoff = remaining()
        if left <= 0:
            return finish("pause", cutoff)
        record.update(attempts=record["attempts"] + 1, important_bytes=None,
                      probe_status="unqueried", volume_bytes=None, physical_bytes=None,
                      headroom_bytes=None, band=None)
        try:
            directory, device, total, free = sample()
            left, cutoff = remaining()
            if left <= 0:
                return finish("pause", cutoff)
            important = None
            if mode == "inspect" or (mode != "continuous" and free >= PHYSICAL_FLOOR
                                     and record["band"] != "normal"):
                important, record["probe_status"] = probe(directory, min(PROBE_LIMIT, left))
                left, cutoff = remaining()
                if left <= 0:
                    return finish("pause", cutoff)
                _, new_device, total, free = sample()
                if new_device != device:
                    return finish("error", "output volume changed during probe")
                if record["probe_status"] == "valid":
                    if type(important) is int and 0 < important <= total:
                        record["important_bytes"] = important
                    else:
                        record["probe_status"] = "out of range"
                important = record["important_bytes"]
        except (OSError, ValueError) as error:
            return finish("error", f"physical capacity read failed: {error}")

        headroom, band = classify(free, important, budget)
        record.update(headroom_bytes=headroom, band=band)
        left, cutoff = remaining()
        if left <= 0:
            return finish("pause", cutoff)
        if mode == "inspect":
            if important is None:
                return finish("error", "invalid important capacity: " + record["probe_status"])
            return finish("allow", "inventory readings valid")
        if band != "pause":
            return finish("allow", "capacity available")
        reason = ("physical capacity below 5 GB" if free < PHYSICAL_FLOOR
                  else "headroom below 15 GB")
        if mode != "admit":
            return finish("pause", reason)
        sleep(min(RETRY_INTERVAL, left))


class CapacityParser(argparse.ArgumentParser):
    def error(self, message):
        raise ValueError(message)


def main(argv=None):
    parser = CapacityParser(description=__doc__)
    parser.add_argument("mode", choices=("admit", "once", "after", "continuous", "inspect"))
    parser.add_argument("--path", required=True)
    parser.add_argument("--unit", required=True)
    parser.add_argument("--deadline")
    try:
        args = parser.parse_args(argv)
    except ValueError as error:
        status, record = "error", new_record(None, None, None)
        record.update(epoch=int(time.time()), reason=str(error))
    else:
        status, record = decide(args.mode, args.path, args.unit, args.deadline,
                                os.environ.get("NIGHT_NEXT_BYTES"))
    print(f"CAPACITY {status} " + json.dumps(record, separators=(",", ":")))
    return EXIT_CODES[status]


if __name__ == "__main__":
    raise SystemExit(main())
