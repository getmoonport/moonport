"""Read-only capacity recovery for the overnight scheduler."""

import argparse
import importlib.util
import json
import math
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import time


def sibling(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


capacity = sibling("night_capacity")
PRIORITIES = (
    ("completed scratch", "no producer proves abandoned Moonport scratch"),
    ("unused build caches", "no inventory proves a Moonport build cache is unused"),
    ("verified local raw payloads", "explicit archive coordinates unavailable"),
    ("Moonport tool caches", "no inventory proves a Moonport tool cache is disposable"),
    ("Time Machine snapshots", "advisory only"),
)
BANDS = ("normal", "warning", "deficit", "pause")


class Expired(Exception):
    pass


def decision(mode, path, unit, deadline_arg=None, budget_arg=None, *,
             wall=time.time, monotonic=time.monotonic, sleep=time.sleep,
             read=capacity.read_volume, probe=capacity.important_capacity, proof=None):
    start = monotonic()
    device = None
    observations, steps = [], []
    stabilization = "not needed"
    first_allow = None
    record = capacity.new_record(mode, path, unit)
    def remaining():
        elapsed = monotonic() - start
        left = capacity.WAIT_LIMIT - elapsed
        now = wall()
        if deadline is not None and deadline <= now + left:
            return deadline - now, "deadline reached"
        return left, "capacity time budget exhausted"

    def time_left(_step=None):
        left, reason = remaining()
        if left <= 0:
            raise Expired(reason)
        return left

    def checked_read(destination):
        nonlocal device
        time_left()
        directory, current, total, free = read(destination)
        if type(current) is not int or current < 0:
            raise ValueError("invalid output device")
        if device is None:
            device = current
        elif device != current:
            raise ValueError("output volume changed during capacity recovery")
        return directory, current, total, free

    def checked_probe(directory, timeout):
        left, _ = remaining()
        return probe(directory, min(timeout, left)) if left > 0 else (None, "timeout")

    def finish(status, reason):
        outcome = stabilization
        if outcome == "pending":
            outcome = "unconfirmed"
        if status == "allow":
            left, cutoff = remaining()
            if left <= 0:
                status, reason = "pause", cutoff
                if outcome == "stable":
                    outcome = "unconfirmed"
        elapsed = round(monotonic() - start, 3)
        return status, record | dict(
            mode=mode, epoch=int(wall()), reason=reason,
            attempts=sum(item["attempts"] for item in observations), elapsed_wait=elapsed,
            simulation=mode == "simulate", device=device, observations=observations,
            steps=steps, total_elapsed=elapsed, stabilization=outcome)

    try:
        deadline = None if deadline_arg is None else capacity.decimal(deadline_arg)
    except ValueError:
        return finish("error", "invalid deadline")
    try:
        record["budget_bytes"] = None if budget_arg is None else capacity.decimal(budget_arg)
    except ValueError:
        return finish("error", "invalid NIGHT_NEXT_BYTES")

    recovery = mode in ("admit", "simulate")
    while True:
        try:
            time_left()
            status, sample = capacity.decide(
                "once" if recovery else mode, path, unit, deadline_arg, budget_arg,
                wall=wall, monotonic=monotonic, read=checked_read, probe=checked_probe)
            record = sample
            observations.append(sample | dict(device=device, status=status))
            if status == "error":
                return finish(status, sample["reason"])
            time_left()
            if not recovery:
                return finish(status, sample["reason"])
            now = monotonic()
            if status == "allow":
                if stabilization == "not needed":
                    return finish(status, sample["reason"])
                if first_allow is None:
                    first_allow = now
                elif now - first_allow >= capacity.RETRY_INTERVAL:
                    stabilization = "stable"
                    return finish(status, "capacity recovered and stable")
            else:
                stabilization = "pending"
                first_allow = None
                if len(steps) < len(PRIORITIES):
                    time_left()
                    index = len(steps)
                    category, reason = PRIORITIES[index]
                    step = dict(category=category, disposition="skipped", reason=reason,
                                estimated_logical_bytes=None, actual_reclaimed_bytes=0,
                                observation_index=len(observations) - 1)
                    if proof is not None:
                        try:
                            evidence = proof(index, device, time_left)
                            time_left()
                        except (Expired, OSError, ValueError, subprocess.SubprocessError,
                                plistlib.InvalidFileException) as error:
                            step["reason"] = str(error)
                        else:
                            if evidence is not None:
                                step.update(evidence, disposition="proposed")
                    steps.append(step)
            next_read = monotonic() + capacity.RETRY_INTERVAL
            while (delay := next_read - monotonic()) > 0:
                sleep(min(delay, time_left()))
        except Expired as error:
            return finish("pause", str(error))
        except (OSError, ValueError, subprocess.SubprocessError, TypeError) as error:
            return finish("error", str(error) or type(error).__name__)


def archive_proof(archive, args):
    def prove(index, device, time_left):
        if index != 2:
            return None

        def diskutil(*arguments):
            result = subprocess.run(["/usr/sbin/diskutil", *arguments], check=True,
                                    timeout=min(capacity.PROBE_LIMIT, time_left()),
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            time_left()
            try:
                data = plistlib.loads(result.stdout, dict_type=archive.UniquePlist)
            except (archive.ExpatError, plistlib.InvalidFileException) as error:
                raise ValueError("invalid diskutil plist") from error
            archive.require(isinstance(data, dict), "invalid diskutil response")
            return data

        def mount_info(mount):
            return diskutil("info", "-plist", os.fspath(mount))

        return verified_estimate(archive, args, device, time_left, read=mount_info, read_disk=diskutil)

    return prove


def verified_estimate(archive, args, device, time_left, **providers):
    out, night, run_id, revision, mount, volume_uuid, attempt_id = args
    time_left()

    def expire(_signum, _frame):
        time_left()
        raise Expired("archive verification time budget exhausted")

    # The archive eligibility scan can hash comparison files between step callbacks.
    previous_handler = signal.getsignal(signal.SIGALRM)
    started = time.monotonic()
    previous_delay, previous_interval = signal.setitimer(signal.ITIMER_REAL, 0)
    try:
        signal.signal(signal.SIGALRM, expire)
        signal.setitimer(signal.ITIMER_REAL, time_left())
        with archive.directory(out) as source_root:
            if archive.os.fstat(source_root).st_dev != device:
                raise ValueError("archive source is not on the pressured device")
            time_left()
            with archive.verified(out, night, run_id, revision, mount, volume_uuid, attempt_id,
                                  step=time_left, **providers) as (row, files):
                time_left()
                archive.reopen(out, source_root)
                count = len(files)
                size = sum(item[1] for item in files)
        time_left()
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous_handler)
        if previous_delay:
            # The timer's clock continued during verification. Deliver an overdue alarm promptly.
            delay = max(1e-6, previous_delay - (time.monotonic() - started))
            signal.setitimer(signal.ITIMER_REAL, delay, previous_interval)
    return dict(reason="current verified archive readback", run_id=row["id"], attempt_id=attempt_id,
                file_count=count, estimated_logical_bytes=size)


def demo():
    seconds = 0

    def sleep(delay):
        nonlocal seconds
        seconds += delay

    # The important-capacity probe causes a second physical read inside each sample.
    readings = iter(gigabytes for gigabytes in (10, 10, 10, 10, 10, 16, 16) for _ in range(2))

    def read(path):
        return path, 1, 100_000_000_000, next(readings) * 1_000_000_000

    def proof(index, _device, _time_left):
        result = dict(reason="synthetic demo evidence", estimated_logical_bytes=1_000_000_000)
        if index == 2:
            result.update(run_id="a" * 32, attempt_id="b" * 32, file_count=1)
        return result

    status, record = decision(
        "simulate", "synthetic", "offline demo", "300", wall=lambda: seconds,
        monotonic=lambda: seconds, sleep=sleep, read=read, probe=lambda *_: (None, "nil"),
        proof=proof)
    devices = summarize([(status, record)])
    return dict(synthetic=True, status=status, **record, devices=devices,
                observed_increase_bytes=-devices[0]["net_consumption"],
                queue=[dict(id=1, outcome="completed request skipped", launches=0),
                       dict(id=2, outcome="interrupted request held", launches=0),
                       dict(id=3, outcome="pending request progressed", launches=int(status == "allow"))])


def summarize(records):
    devices = {}
    for status, record in records:
        device = record.get("device")
        if not capacity_value(device):
            continue
        data = devices.setdefault(device, dict(device=device, first=None, minimum=None, last=None,
                                               net_consumption=None, minimum_headroom=None,
                                               worst_band=None, attempts=None, wait=None, readings=0,
                                               status=None, reason=None, stabilization=None,
                                               proposed_bytes=0, actual_reclaimed_bytes=0, steps=[],
                                               recovery=[]))
        data.update(status=status, reason=record.get("reason"),
                    stabilization=record.get("stabilization"))
        if status != "allow" or record.get("stabilization") == "stable":
            data["recovery"].append((record.get("unit"), status, record.get("reason")))
        elapsed = record.get("total_elapsed")
        if type(elapsed) in (int, float) and 0 <= elapsed and math.isfinite(elapsed):
            data["wait"] = (data["wait"] or 0) + elapsed
        observations = record.get("observations")
        if not isinstance(observations, list):
            continue
        for observation in observations:
            if not isinstance(observation, dict) or observation.get("device") != device:
                continue
            attempts = observation.get("attempts")
            if capacity_value(attempts):
                data["attempts"] = (data["attempts"] or 0) + attempts
            free, total = observation.get("physical_bytes"), observation.get("volume_bytes")
            if observation.get("status") == "error" or not (
                    capacity_value(free) and capacity_value(total) and 0 <= free <= total and total > 0):
                continue
            if data["first"] is None:
                data["first"] = data["minimum"] = free
            data["readings"] += 1
            data["minimum"] = min(data["minimum"], free)
            data["last"] = free
            if data["readings"] > 1:
                data["net_consumption"] = data["first"] - free
            headroom = observation.get("headroom_bytes")
            if type(headroom) is int:
                low = data["minimum_headroom"]
                data["minimum_headroom"] = headroom if low is None else min(low, headroom)
            band = observation.get("band")
            if band in BANDS and (data["worst_band"] is None
                                  or BANDS.index(band) > BANDS.index(data["worst_band"])):
                data["worst_band"] = band
        stages = record.get("steps")
        if not isinstance(stages, list):
            continue
        for step in stages:
            if not isinstance(step, dict):
                continue
            if any(not isinstance(step.get(key), str) for key in ("category", "disposition", "reason")):
                continue
            size = step.get("estimated_logical_bytes")
            data["steps"].append({"unit": record.get("unit"), **step})
            if step["disposition"] == "proposed" and capacity_value(size):
                data["proposed_bytes"] += size
    return list(devices.values())


def capacity_value(value):
    return type(value) is int and value >= 0


def report(lines):
    records = []
    invalid = False
    for line in lines:
        try:
            prefix, status, raw = line.split(" ", 2)
            if prefix != "CAPACITY" or status not in capacity.EXIT_CODES:
                raise ValueError("invalid capacity status")
            record = json.loads(raw)
            if not isinstance(record, dict) or record.get("simulation") is True:
                raise ValueError("invalid scheduler record")
        except ValueError:
            invalid = True
            continue
        if record.get("unit") == "night-state" and record.get("mode") == "admit":
            records.clear()
            invalid = False
        records.append((status, record))

    yield "## storage"
    devices = summarize(records)
    if not devices:
        yield "Capacity statistics unavailable for this invocation."
    if invalid or any(not capacity_value(record.get("device")) for _, record in records):
        yield "Some capacity statistics are unavailable because records were missing or invalid."

    def display(data, key):
        value = data.get(key)
        return "unavailable" if value is None else str(value)

    for data in devices:
        yield (f"- Device {data['device']} physical bytes — first {display(data, 'first')}, "
               f"minimum {display(data, 'minimum')}, last {display(data, 'last')}, "
               f"net consumption {display(data, 'net_consumption')}.")
        wait = f"{data['wait']:.3f} s" if data["wait"] is not None else "unavailable"
        yield (f"  Minimum headroom {display(data, 'minimum_headroom')} bytes, "
               f"worst band {display(data, 'worst_band')}, {display(data, 'attempts')} attempts, "
               f"elapsed {wait}.")
        yield (f"  {display(data, 'status')} — {display(data, 'reason')}. "
               f"Stabilization {display(data, 'stabilization')}.")
        for unit, status, reason in data["recovery"]:
            yield f"  - {unit or 'Capacity check'} — {status}: {reason or 'unavailable'}"
        for step in data["steps"]:
            yield (f"  - {step['unit'] or 'Capacity check'}, {step['category']} — {step['disposition']}: {step['reason']} "
                   f"(estimated logical bytes {display(step, 'estimated_logical_bytes')})")
        yield (f"  Proposed logical bytes {data['proposed_bytes']}. "
               f"Actually reclaimed by the program {data['actual_reclaimed_bytes']} bytes.")


def validate(status, mode, path, unit):
    record = capacity.validate_record(sys.stdin, status)
    if (record.get("mode"), record.get("path"), record.get("unit"),
            record.get("simulation")) != (mode, path, unit, False):
        raise ValueError("unexpected capacity response")
    observations = record["observations"]
    if not isinstance(observations, list):
        raise ValueError("missing capacity observations")
    if status == "allow" and (not capacity_value(record.get("device")) or not observations):
        raise ValueError("missing output device")
    print(int(any(item["band"] == "pause" for item in observations)))
    print(record["reason"])
    print("physical {physical_bytes}, important {important_bytes} ({probe_status}), "
          "headroom {headroom_bytes} bytes, band {band}, {attempts} read(s) in "
          "{elapsed_wait} s".format(**record))


def main(argv=None):
    args = sys.argv[1:] if argv is None else argv
    if args == ["report"]:
        print("\n".join(report(sys.stdin)))
        return 0
    if len(args) == 5 and args[0] == "validate":
        try:
            validate(*args[1:])
        except (ValueError, KeyError, TypeError):
            return 70
        return 0
    if args == ["--demo"]:
        print(json.dumps(demo(), sort_keys=True, separators=(",", ":")))
        return 0
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("mode", choices=("admit", "once", "continuous", "after", "simulate"))
    parser.add_argument("--path", required=True)
    parser.add_argument("--unit", required=True)
    parser.add_argument("--deadline", required=True, type=capacity.decimal)
    options = ("out_root", "night_root", "id", "revision", "mount", "volume_uuid", "attempt_id")
    for option in options:
        parser.add_argument("--" + option.replace("_", "-"))
    parsed = parser.parse_args(args)
    coordinates = tuple(getattr(parsed, option) for option in options)
    proof = None
    if any(item is not None for item in coordinates):
        if parsed.mode != "simulate" or not all(item is not None for item in coordinates):
            parser.error("archive coordinates require simulate and the complete option group")
        archive = sibling("night_archive")
        out, night, run_id, revision, mount, uuid, attempt = coordinates
        try:
            coordinates = (archive.protection.absolute(out), archive.protection.absolute(night),
                           archive.check_id(run_id), capacity.decimal(revision),
                           archive.protection.absolute(mount), archive.canonical_uuid(uuid),
                           archive.check_id(attempt))
        except ValueError as error:
            parser.error(str(error))
        proof = archive_proof(archive, coordinates)
    status, record = decision(parsed.mode, parsed.path, parsed.unit, str(parsed.deadline),
                              os.environ.get("NIGHT_NEXT_BYTES"), proof=proof)
    print(f"CAPACITY {status} " + json.dumps(record, separators=(",", ":")))
    return capacity.EXIT_CODES[status]


if __name__ == "__main__":
    sys.exit(main())
