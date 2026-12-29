"""Collect original snapshot and process evidence for one reserved launch at a time."""

import base64
import contextlib
import ctypes
import fcntl
import hashlib
import importlib.util
from itertools import zip_longest
import json
import math
import os
from pathlib import Path
import re
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import time
import uuid
import zlib


NORMAL = "content-battery-normal-dark"
RAW = "content-battery-raw-dark"
STATES = (RAW, NORMAL, RAW)
FAMILY_INTENT = "family-diagnostic"
FAMILY_REQUEST = "families-v1"
ORDERED_FAMILY_MARKER = "families-ordered-v1"
GROUP_TEARDOWN_SECONDS = 4.8
FAMILY_COUNTS = (("process", 2), ("socCards", 83), ("socR18", 81), ("storageEnglish", 103),
                 ("storageRussian", 103), ("battery", 29), ("pages", 57), ("home", 17),
                 ("socRows", 3), ("iphone", 19), ("settings", 13))
IMPORT_ROLES = ("importCopying importTrashFailed importExtracting importSuccess importFailed importCancelled "
                "importWaiting importCreating importReady importAmbiguous importRequestFailed importDisconnected "
                "importDeleted importDeleteFailed importInterrupted").split()
STORAGE_BARS = ["low", "critical", "smart-wear", "smart-failing", "status-loading"]
PINS = (
    "-AppleLocale", "en_US", "-AppleLanguages", "(en-US)",
    "-AppleICUDateFormatStrings", '{ 1 = "dd.MM.y"; }', "-AppleICUTimeFormatStrings", "{ }",
    "-AppleICUForce24HourTime", "NO", "-AppleICUForce12HourTime", "NO",
    "-AppleFirstWeekday", "{ }", "-AppleMinDaysInFirstWeek", "{ }", "-AppleICUNumberSymbols", "{ }",
)
ENV_KEYS = (
    "host account macos xcode swift helper helperSHA process screen reduceTransparency increaseContrast "
    "accent scrollbars localeGlobal dateFormatGlobal frameworks libraries pins mode live rule "
    "processLine localeLine pinLine restoreLine"
).split()
COLUMNS = "state alpha hole_px bbox_pt regions diff_pct threshold verdict text".split()
TEST = "liveCanaryIsolatedWorker()"
WORKER_ID = "MoonportTests.SerialTests/" + TEST + "/SnapshotBatteryWorker.swift"
THROW = "deliberate worker throw-v1"
DURATION = r"[0-9]+(?:\.[0-9]+)?"
LOCK_PURPOSE = "SNAPSHOT-PERFORMANCE isolated Battery"
SKIPS = ("➜", "↷")
SUITES = ("SerialTests", "SnapshotTests", "IPhoneTileMenuGlyphSnapshotTests", "IPhoneTileMenuLayoutTests")
TESTS = (
    "inkIsCentredAndSized()", "panelAnchorAtRest()", "panelAnchorLiftedFollowsTilePose()", "contentStates()",
    "scrollerStyleIsOverlay()", "formattingLocaleIsEnUS()", "captureOfMissingWindowThrows()", "flatImageCountsAsBlank()",
)
READ_FD, WRITE_FD, PATH_FD = 30, 31, 32
NOFOLLOW = os.O_NOFOLLOW
COMPARISON_FILES = ("results.tsv", "compare.log", "diff")


class Invalid(Exception):
    pass


class Cancelled(Exception):
    pass


def need(value, reason):
    if not value:
        raise Invalid(reason)


def strict_zip(*iterables):
    """Iterate corresponding values, rejecting unequal lengths on Python 3.9."""
    missing = object()
    for values in zip_longest(*iterables, fillvalue=missing):
        if any(value is missing for value in values):
            raise ValueError("zip() arguments have different lengths")
        yield values


def sha(data):
    return hashlib.sha256(data).hexdigest()


def ident():
    return str(uuid.uuid4())


def frame(obj):
    return (json.dumps(obj, ensure_ascii=False, allow_nan=False, separators=(",", ":"), sort_keys=True) + "\n").encode()


def fields(obj, keys):
    need(type(obj) is dict and obj.keys() == set(keys.split()), "wrong object fields: " + keys)


def lines(data, empty=False):
    if not data and empty:
        return []
    need(data.endswith(b"\n") and b"\r" not in data and b"\x00" not in data, "incomplete or invalid LF records")
    return data[:-1].decode("utf-8", "strict").split("\n")


def parse(data):
    def unique(pairs):
        obj = {}
        for key, value in pairs:
            need(key not in obj, "duplicate JSON key " + key)
            obj[key] = value
        return obj

    def bad_number(value):
        raise Invalid("noncanonical JSON number " + value)

    records = lines(data)
    need(len(records) == 1, "expected one JSON record")
    value = json.loads(records[0], object_pairs_hook=unique, parse_float=bad_number, parse_constant=bad_number)
    need(type(value) is dict, "expected JSON object")
    return value


def ordered_catalog(raw):
    catalog = parse(raw + b"\n")
    fields(catalog, "version limit dark light")
    need(type(catalog["version"]) is int and catalog["version"] == 1
         and type(catalog["limit"]) is int and catalog["limit"] > 0
         and frame(catalog)[:-1] == raw, "invalid ordered catalog encoding or version")
    families = [family for family, count in FAMILY_COUNTS for _ in range(count)]
    indexed = {}
    thematic = []
    for theme in ("dark", "light"):
        rows = catalog[theme]
        need(type(rows) is list and len(rows) == len(families), "invalid ordered catalog size")
        common = []
        for row, family in zip(rows, families):
            fields(row, "state family storageSeed phoneRoles imports raw")
            state, seed, roles = row["state"], row["storageSeed"], row["phoneRoles"]
            need(row["family"] == family and type(state) is str
                 and re.fullmatch(r"content-[a-z0-9-]+-" + theme, state) and state.encode() not in indexed,
                 "ordered catalog family order, name or theme differs")
            need((type(seed) is str and bool(seed) if family in ("storageEnglish", "storageRussian") else seed is None)
                 and (type(roles) is list and all(type(role) is str and role for role in roles)
                      if family == "iphone" else roles is None)
                 and type(row["imports"]) is bool and (family == "iphone" or not row["imports"])
                 and type(row["raw"]) is bool and (family == "battery" or not row["raw"]),
                 "invalid ordered catalog fixture facts")
            indexed[state.encode()] = (theme, row)
            common.append(dict(row, state=state.removesuffix("-" + theme)))
        thematic.append(common)
    need(thematic[0] == thematic[1], "ordered catalog inventories differ across themes")
    return catalog, indexed


def ordered_schedule_version(raw, catalog, indexed, digest):
    schedule = parse(raw)
    fields(schedule, "version catalogSHA groups")
    version, groups = schedule["version"], schedule["groups"]
    need(type(version) is int and version == 1 and schedule["catalogSHA"] == digest
         and type(groups) is list and groups, "ordered schedule is empty or differs from catalog")
    for group in groups:
        fields(group, "theme states")
        theme, states = group["theme"], group["states"]
        need(theme in ("dark", "light") and type(states) is list and 1 <= len(states) <= catalog["limit"]
             and all(type(state) is str and indexed.get(state.encode(), (None,))[0] == theme for state in states),
             "ordered group theme, size or state is invalid")
    return groups, version


def ordered_inputs(config):
    return ordered_inputs_version(config)[:3]


def ordered_inputs_version(config):
    return _ordered_inputs(config)[:4]


def _ordered_inputs(config):
    ordered = config["ordered"]
    fields(ordered, "catalog schedule first count")
    pins = config["pins"]
    need(all(type(ordered[key]) is str and ordered[key].startswith("/") and ordered[key] in pins
             for key in ("catalog", "schedule")) and ordered["catalog"] != ordered["schedule"],
         "missing distinct ordered input pins")
    catalog_raw, catalog_pin = file_fact(ordered["catalog"])
    schedule_raw, schedule_pin = file_fact(ordered["schedule"])
    need(catalog_pin == pins[ordered["catalog"]] and schedule_pin == pins[ordered["schedule"]],
         "changed ordered catalog or schedule pin")
    catalog, indexed = ordered_catalog(catalog_raw)
    groups, version = ordered_schedule_version(schedule_raw, catalog, indexed, catalog_pin["sha256"])
    first, count = ordered["first"], ordered["count"]
    need(type(first) is int and type(count) is int and first > 0 and count > 0
         and first + count - 1 <= len(groups), "invalid ordered group range")
    need(not {"parallelDrawing", "drawHelperRoot", "protectedComparison"}.intersection(config),
         "unsupported ordered draw or comparison mode")
    return groups, indexed, catalog_pin["sha256"], version, catalog["limit"]


def ordered_group(config):
    return ordered_group_version(config)[:3]


def ordered_group_version(config):
    groups, indexed, digest, version = ordered_inputs_version(config)
    ordered, index = config["ordered"], config.get("groupIndex")
    need(type(index) is int and ordered["first"] <= index < ordered["first"] + ordered["count"],
         "ordered group index outside approved range")
    group = groups[index - 1]
    return group, [indexed[state.encode()][1] for state in group["states"]], digest, version


def rows(path):
    return [parse((line + "\n").encode()) for line in lines(read(path), empty=True)]


def components(path):
    path = os.fspath(path)
    parts = path.split("/")
    need(parts[0] == "" and len(parts) > 1 and all(p and p not in (".", "..") for p in parts[1:]),
         "noncanonical absolute path " + path)
    return parts[1:]


def fd_path(fd):
    return os.fsdecode(fcntl.fcntl(fd, 50, b"\0" * 1024).split(b"\0", 1)[0])


@contextlib.contextmanager
def directory(path, *, file_parent=False):
    path = os.fspath(path)
    parts = components(path)
    flags = os.O_RDONLY | os.O_DIRECTORY
    nofollow_any = getattr(os, "O_NOFOLLOW_ANY", None) if file_parent and sys.platform == "darwin" else None
    fd = os.open(path, flags | nofollow_any) if nofollow_any is not None else os.open("/", flags)
    try:
        if nofollow_any is None:
            for part in parts:
                child = os.open(part, flags | NOFOLLOW, dir_fd=fd)
                os.close(fd)
                fd = child
        validate_fd(fd, path, True)
        yield fd
        validate_fd(fd, path, True)
    finally:
        os.close(fd)


def validate_fd(fd, path, is_directory):
    info = os.fstat(fd)
    bound = os.stat(path, follow_symlinks=False)
    need(fd_path(fd) == os.fspath(path) and (info.st_dev, info.st_ino) == (bound.st_dev, bound.st_ino),
         "replaced path binding " + os.fspath(path))
    need(stat.S_ISDIR(info.st_mode) if is_directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
         "unexpected entry type or links " + os.fspath(path))
    return info


def directory_fact(path, private=False):
    with directory(path) as fd:
        info = os.fstat(fd)
        if private:
            need(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700, "nonprivate directory " + str(path))
        return {"path": str(path), "device": info.st_dev, "inode": info.st_ino}


def _file_fact(path, empty, relative, *, digest_only, private_mode=None, expected_size=None):
    path = Path(path)
    with directory(path.parent, file_parent=True) as parent:
        fd = os.open(path.name, os.O_RDONLY | NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        with os.fdopen(fd, "rb") as handle:
            before = validate_fd(fd, path, False)
            if expected_size is not None:
                need(before.st_size == expected_size, "unexpected file size " + str(path))
            if digest_only:
                data = None
                digest = hashlib.sha256()
                length = 0
                for block in iter(lambda: handle.read(256 * 1024), b""):
                    digest.update(block)
                    length += len(block)
            else:
                data = handle.read() if expected_size is None else handle.read(expected_size + 1)
                length = len(data)
            after = validate_fd(fd, path, False)
            if private_mode is not None:
                need(all(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == private_mode
                         for info in (before, after)), "nonprivate file " + str(path))
            need(before.st_size == after.st_size == length and (length > 0 or empty)
                 and before.st_mtime_ns == after.st_mtime_ns and before.st_ctime_ns == after.st_ctime_ns,
                 "changed or empty file " + str(path))
    return data, {"path": str(path.relative_to(relative) if relative else path), "device": before.st_dev,
                  "inode": before.st_ino, "length": length, "sha256": digest.hexdigest() if digest_only else sha(data)}


def file_fact(path, empty=False, relative=None, *, private_mode=None, expected_size=None):
    return _file_fact(path, empty, relative, digest_only=False, private_mode=private_mode, expected_size=expected_size)


def digest_fact(path, empty=False, relative=None):
    return _file_fact(path, empty, relative, digest_only=True)[1]


def read(path, empty=True):
    return file_fact(path, empty)[0]


def write(path, data):
    path = Path(path)
    with directory(path.parent) as parent:
        fd = os.open(path.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW, 0o600, dir_fd=parent)
        with os.fdopen(fd, "wb") as handle:
            need(handle.write(data) == len(data), "short write " + str(path))
    need(read(path) == data, "write readback mismatch " + str(path))


def append(path, obj):
    append_bytes(path, frame(obj))


def append_bytes(path, data):
    path = Path(path)
    with directory(path.parent) as parent:
        fd = os.open(path.name, os.O_WRONLY | os.O_APPEND | NOFOLLOW, dir_fd=parent)
        try:
            validate_fd(fd, path, False)
            need(os.write(fd, data) == len(data), "short append " + str(path))
        finally:
            os.close(fd)


def private_dir(path):
    Path(path).mkdir(mode=0o700)
    directory_fact(path, private=True)
    return Path(path)


def deadline_now_ns():
    # On macOS Python 3.9, time.monotonic_ns() has a process-local origin.
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC)


def deadline_now():
    return deadline_now_ns() / 1_000_000_000


def remaining(deadline):
    seconds = deadline - deadline_now()
    need(seconds > 0, "hard deadline reached")
    return seconds


def approved_deadline(config, clock=deadline_now_ns):
    guard = config["guard"]
    path = Path(guard["power"][-1]).with_name("bench-deadline.txt")
    need(str(path) in config["pins"], "missing approved monotonic deadline pin")
    raw, binding = file_fact(path)
    need(binding == config["pins"][str(path)] and re.fullmatch(rb"(?:0|[1-9][0-9]*)\.[0-9]{9}\n", raw),
         "changed or malformed approved monotonic deadline")
    seconds, fraction = raw[:-1].split(b".")
    need(int(seconds) * 1_000_000_000 + int(fraction) == guard["deadlineNS"] and math.isfinite(float(raw)),
         "approved deadline differs from monotonic clock binding")
    need(clock() < guard["deadlineNS"], "approved monotonic deadline expired")


PROTECTED_SIGNALS = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)
_critical = 0
_interruption = None


def receive_signal(signum, _frame):
    global _interruption
    if _interruption is None:
        _interruption = Cancelled("cancelled by signal " + str(signum))
        if not _critical:
            raise _interruption


def check_interruption():
    if _interruption is not None:
        raise _interruption


@contextlib.contextmanager
def owned_transition():
    global _critical
    _critical += 1
    try:
        yield
    finally:
        _critical -= 1


def wait_leader(process, deadline):
    if not leader_exited(process, remaining(deadline)):
        raise subprocess.TimeoutExpired(process.args, 0)


def leader_exited(process, timeout):
    if process.returncode is not None:
        return True
    with contextlib.closing(select.kqueue()) as queue:
        watch = select.kevent(process.pid, filter=select.KQ_FILTER_PROC,
                              flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)
        try:
            events = queue.control([watch], 1, timeout)
        except ProcessLookupError:
            # An already terminated direct child still reserves its PID until wait.
            return True
        return bool(events)


def group_members(group):
    list_pids = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True).proc_listpids
    list_pids.argtypes = (ctypes.c_uint, ctypes.c_uint, ctypes.c_void_p, ctypes.c_int)
    list_pids.restype = ctypes.c_int
    # PROC_PGRP_ONLY restricts the query to the owned process group.
    count = list_pids(2, group, None, 0)
    need(count >= 0, "could not inspect owned process group")
    if not count:
        return set()
    pids = (ctypes.c_int * (count // ctypes.sizeof(ctypes.c_int) + 32))()
    size = list_pids(2, group, pids, ctypes.sizeof(pids))
    need(0 <= size < ctypes.sizeof(pids) and size % ctypes.sizeof(ctypes.c_int) == 0,
         "incomplete owned process group inspection")
    return set(pids[:size // ctypes.sizeof(ctypes.c_int)]) - {0}


def finish_group(process, deadline, terminate=False):
    if not terminate and process.returncode is None:
        wait_leader(process, deadline)
    with owned_transition():
        if process.returncode is not None:
            need(not group_members(process.pid), "surviving group after direct exit " + str(process.pid))
            return process.returncode
        if not terminate:
            terminate = bool(group_members(process.pid) - {process.pid})
            process.engine_leader_first = terminate
        if terminate:
            # The unreaped direct leader owns the group ID throughout termination.
            deadline = min(deadline, deadline_now() + GROUP_TEARDOWN_SECONDS)
            kill_at = min(deadline - 1, deadline_now() + 3.8)
            faults = []
            process.engine_stop_signals = getattr(process, "engine_stop_signals", [])
            if not process.engine_stop_signals and (not leader_exited(process, 0) or group_members(process.pid) - {process.pid}):
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                    process.engine_stop_signals.append(15)
                except ProcessLookupError:
                    pass
                except PermissionError as exc:
                    faults.append("owned group TERM refused: " + str(exc))
            exited = False
            try:
                wait_leader(process, kill_at)
                exited = True
            except (Invalid, subprocess.TimeoutExpired):
                pass
            while group_members(process.pid) - {process.pid} and deadline_now() < kill_at:
                time.sleep(min(0.02, max(0, kill_at - deadline_now())))
            if (not exited or group_members(process.pid) - {process.pid}) and not faults:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.engine_stop_signals.append(9)
                except ProcessLookupError:
                    pass
                except PermissionError as exc:
                    faults.append("owned group KILL refused: " + str(exc))
            if not leader_exited(process, 0):
                wait_leader(process, deadline)
            while group_members(process.pid) - {process.pid} and deadline_now() < deadline:
                time.sleep(min(0.02, max(0, deadline - deadline_now())))
        survivors = group_members(process.pid) - {process.pid}
        code = process.wait()
        need(not survivors, "surviving owned group members " + str(sorted(survivors)))
        if terminate:
            need(not faults, "; ".join(faults))
        return code


def stop_group(process):
    finish_group(process, deadline_now() + GROUP_TEARDOWN_SECONDS, terminate=True)


def status(value):
    return str(value) if value >= 0 else "signal:" + str(-value)


def clean_entry(live, guarded=False):
    forbidden = {"MACDASH_ENGINE_PATHS", "MACDASH_BATTERY_WORKER", "MACDASH_SNAPSHOTS",
                 "MACDASH_SNAPSHOTS_ONLY", "MACDASH_SNAPSHOT_READINESS", "MAC_LOCK_OWNER", "MAC_LOCK_DIR",
                 "MACDASH_FAMILY_WORKER", "SNAPSHOT_DRAW_PROCESS"}
    if not live:
        forbidden.add("MACDASH_LIVE")
    if guarded:
        forbidden.remove("MAC_LOCK_OWNER")
    need(not forbidden.intersection(os.environ) and
         not any(k.startswith(("MACDASH_FIXTURE_", "MACDASH_WORKER_")) for k in os.environ),
         "inherited snapshot, fixture or lock controls")


def check_lock_holder(record, owner, parent, started, command, expected_command):
    fields(record, "owner pid purpose start since")
    need(type(owner) is str and re.fullmatch(r"run-[0-9a-f]{32}", owner) and record["owner"] == owner,
         "guarded child lock owner differs from current holder")
    need(type(record["pid"]) is int and record["pid"] == parent and parent > 1,
         "guarded child parent is not the current lock holder")
    need(record["purpose"] == LOCK_PURPOSE and type(record["since"]) is str and record["since"],
         "guarded child lock purpose or acquisition evidence differs")
    need(started and record["start"] == started, "guarded child current lock holder start differs")
    need(command == expected_command, "guarded child parent does not match the approved lock command")


def require_live_lock(config, *, deadline=None):
    need(config["offline"] is False and "MAC_LOCK_DIR" not in os.environ, "unapproved live lock directory override")
    owner = os.environ.get("MAC_LOCK_OWNER")
    parent = os.getppid()
    need(len(sys.argv) == 4 and sys.argv[1] == "_collect", "unapproved live lock child command")
    guard = config["guard"]
    approved = config["deadlineNS"] / 1_000_000_000
    until = approved if deadline is None else min(approved, deadline)
    pins = config["pins"]
    script = guard["lock"][-1]
    outer = Path(script).with_name("outer-lock.json")
    nested = str(outer) in pins
    expected_argv = [*guard["lock"], "run", "--purpose", LOCK_PURPOSE, "--", *guard["power"], *guard["locked"],
                     "child", str(Path(sys.argv[2]).with_name("preflight.log")), config["python"], "-IB",
                     str(Path(__file__).with_name("snapshot_engine.py")), *sys.argv[1:]]
    local_lock = None
    if nested or str(Path(__file__).with_name("snapshot_default.py")) in pins:
        source, script_pin = file_fact(script)
        need(script_pin == pins.get(script), "changed local lock implementation")
        spec = importlib.util.spec_from_file_location("snapshot_mac_lock", script)
        local_lock = importlib.util.module_from_spec(spec)
        exec(compile(source, script, "exec"), local_lock.__dict__)
        image = local_lock.process_arguments(os.getpid())["executable"]
        need(image in pins and digest_fact(image) == pins[image], "changed or unpinned lock interpreter image")
        expected_argv[0] = image
    expected = " ".join(expected_argv)
    lock = Path("/private/tmp") / ("moonport-mac-lock-%d" % os.getuid())

    def parent_field(name):
        evidence = subprocess.run(["/bin/ps", "-ww", "-p", str(parent), "-o", name + "="], env={"LC_ALL": "C"},
                                  capture_output=True, text=True, timeout=remaining(until))
        need(evidence.returncode == 0 and evidence.stdout.strip(), "missing current lock holder process evidence")
        return evidence.stdout.strip()

    def parent_command():
        if local_lock is not None:
            invocation = local_lock.process_arguments(parent)
            need(invocation["executable"] == image and invocation["argv"] == expected_argv,
                 "guarded child parent does not match the approved lock command")
        return parent_field("command")

    if nested:
        data, pin = file_fact(outer)
        need(pin == pins[str(outer)] and parent_command() == expected
             and int(parent_field("uid")) == os.getuid(), "changed nested lock input or immediate parent")
        started = parent_field("lstart")
        local_lock.verify_outer(lock, owner, parent, expected=parse(data))
        need(parent == os.getppid() and parent_field("lstart") == started and parent_command() == expected,
             "changed local lock parent during ancestor verification")
        remaining(until)
        return

    with directory(lock) as fd:
        folder = os.fstat(fd)
        need(folder.st_uid == os.getuid() and stat.S_IMODE(folder.st_mode) == 0o700, "unsafe current lock directory")
        guard_fd = os.open("guard", os.O_RDWR | NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        try:
            fcntl.flock(guard_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            need(validate_fd(guard_fd, lock / "guard", False).st_uid == os.getuid(), "unsafe current lock guard")
            record, binding = file_fact(lock / "lock.json")
            started = " ".join(parent_field("lstart").split())
            check_lock_holder(parse(record if record.endswith(b"\n") else record + b"\n"), owner, parent,
                              started, parent_command(), expected)
            need((lock / "lock.json").lstat().st_uid == os.getuid() and int(parent_field("uid")) == os.getuid()
                 and parent == os.getppid() and started == " ".join(parent_field("lstart").split())
                 and (local_lock is None or parent_command() == expected) and digest_fact(lock / "lock.json") == binding,
                 "guarded child lock holder changed during verification")
        finally:
            os.close(guard_fd)


def selector(full_id):
    match = re.fullmatch(re.escape(WORKER_ID) + r":([1-9][0-9]{0,18}):([1-9][0-9]{0,18})", full_id)
    need(match is not None and all(int(n) <= 2**63 - 1 for n in match.groups()), "invalid source-qualified worker identity")
    escaped = r"\/.*+?()[]{}^$|"
    return "^" + "".join("\\" + char if char in escaped else char for char in full_id) + "$"


def listing_id(data, raw_status):
    selection_log("listing", data, raw_status)
    candidates = [line for line in lines(data) if TEST[:-2] in line]
    need(len(candidates) == 1, "missing or repeated listing candidate")
    selector(candidates[0])
    return candidates[0]


def selection_status(case, code):
    valid = {
        "listing": code == 0, "select": code == 0, "no-opt-in": code in (0, 1),
        "wrong-candidate": code in (0, 1), "nonmatch": code in (0, 1, 69), "throw": code > 0 and code != 69,
    }
    need(valid[case], f"{case}: unexpected raw helper status {code}")


def selection_log(case, data, code):
    selection_status(case, code)
    log = lines(data, empty=True)
    run = "◇ Test run started."
    suite = "◇ Suite SerialTests started."
    test = f"◇ Test {TEST} started."
    metadata = ("↳ Testing Library Version: ", "↳ Target Platform: ")
    passed = " passed after " + DURATION + r" seconds\."
    suite_passed = re.escape("✔ Suite SerialTests") + passed
    run_passed = re.escape("✔ Test run with 1 test in 1 suite") + passed
    if case in ("no-opt-in", "wrong-candidate"):
        need(len(log) == 7 and log[0] == run and log[3:5] == [suite, f"➜ Test {TEST} skipped."],
             case + ": wrong disabled log or skip record")
        need(all(line.startswith(prefix) and line != prefix for line, prefix in zip(log[1:3], metadata)),
             case + ": wrong disabled metadata")
        need(re.fullmatch(suite_passed, log[5]) and re.fullmatch(run_passed, log[6]), case + ": wrong disabled completion")
        return
    need(not any(line.startswith(SKIPS) for line in log), case + ": unexpected skip event")
    need(not any(line.startswith(("SNAPSHOT-", "BATTERY-")) for line in log), case + ": unexpected draw output")
    events = [line for line in log if line.startswith(("◇", "✔", "✘"))]
    if case == "listing":
        need(not events, "listing produced test output")
        return
    if case == "nonmatch":
        need(not any((line.startswith("◇ Test ") and line != run) or
                     (line.startswith("✘ Test ") and not line.startswith("✘ Test run ")) or
                     "recorded an issue" in line or re.search(r"with [1-9][0-9]* issues?", line)
                     or TEST[:-2] in line for line in log), "nonmatch started a test or produced an issue")
        return
    need(events[:3] == [run, suite, test] and log[-1] == events[-1], "wrong selection test starts or trailer")
    if case == "select":
        endings = (re.escape(f"✔ Test {TEST}") + passed, suite_passed, run_passed)
        need(len(events) == 6, "expected one selected test, suite and run")
    else:
        failed = " failed after " + DURATION + r" seconds with 1 issue\."
        endings = tuple(re.escape("✘ " + label) + failed for label in
                        (f"Test {TEST}", "Suite SerialTests", "Test run with 1 test in 1 suite"))
        issue = re.escape(f"✘ Test {TEST} recorded an issue at ") + r"[^:]+:[1-9][0-9]*:[1-9][0-9]*: "
        need(len(events) == 7 and re.fullmatch(issue + re.escape("Caught error: body: " + THROW), events[3]),
             "throw missed exact caught issue")
    need(all(re.fullmatch(pattern, line) for pattern, line in zip(endings, events[-3:])), "wrong selection completion")
    known = set()
    for index, line in enumerate(log):
        if line in events:
            continue
        prefix = next((key for key in metadata if line.startswith(key) and line != key), None)
        if prefix is not None:
            need(prefix not in known and index < log.index(test), "wrong selection test metadata")
            known.add(prefix)
        else:
            need(case == "throw" and line.startswith("↳ ///") and index > log.index(events[-2]),
                 "unexpected selection log record")


def helper_vector(bundle, filter_value, worker=False, listing=False):
    argv = ["swiftpm-testing-helper", "--test-bundle-path", bundle, "--skip-build"]
    argv += ["--list-tests", "--verbose"] if listing else ["--filter", filter_value]
    if worker and not listing:
        argv += ["--no-parallel"]
    return argv + [bundle, "--testing-library", "swift-testing", *PINS]


def comparison_footer(states):
    return "".join(f"# only: {state}\n" for state in states) + f"# complete {len(states)} states (filtered)\n"


def footer(state):
    return comparison_footer((state,))


def comparison_row(line, state, reference):
    row = line.split("\t")
    need(len(row) == 9 and row[:5] == [state, "n/a", "0", "-", "-"] and (row[6], row[8]) == ("0 px", "-"),
         "wrong results.tsv columns")
    verdict = row[7]
    percentage = row[5]
    valid = verdict == "CHANGED" and re.fullmatch(r"[0-9]+\.[0-9]{4}", percentage) and float(percentage) <= 100
    need(valid or {"same": "0.0000", "SIZE-CHANGED": "100.0000", "NO-REF": "-"}.get(verdict) == percentage,
         "wrong results.tsv verdict or percentage")
    need((verdict != "NO-REF") == reference, "wrong reference membership")
    return (line + "\n").encode(), verdict


def comparison_rows(data, states, references):
    log = lines(data)
    count = len(states)
    need(log[0].split("\t") == COLUMNS, "bad results.tsv header")
    reason = "wrong results.tsv singleton or footer" if count == 1 else "wrong results.tsv row count or footer"
    need(len(log) == 2 + count * 2 and log[1 + count:] == comparison_footer(states).splitlines(), reason)
    return [comparison_row(line, state, reference)
            for line, state, reference in strict_zip(log[1:1 + count], states, references)]


def result_row(data, state, reference):
    return comparison_rows(data, (state,), (reference,))[0]


def png_structure(data, decode=False):
    need(data.startswith(b"\x89PNG\r\n\x1a\n"), "invalid PNG signature")
    offset = 8
    dimensions = None
    idat = []
    finished_idat = False
    while offset + 12 <= len(data):
        size, tag = struct.unpack_from(">I4s", data, offset)
        end = offset + 12 + size
        need(end <= len(data), "truncated PNG chunk")
        body = data[offset + 8:end - 4]
        crc = struct.unpack_from(">I", data, end - 4)[0]
        need(zlib.crc32(tag + body) == crc, "invalid PNG chunk CRC")
        if offset == 8:
            need(tag == b"IHDR" and size == 13, "missing PNG header")
            dimensions = struct.unpack_from(">II", body)
            need(all(dimensions), "nonpositive PNG dimensions")
            depth, color, compression, filtering, interlace = body[8:]
        else:
            need(tag != b"IHDR", "duplicate PNG header")
        if tag == b"IDAT":
            need(not finished_idat, "noncontiguous PNG image data")
            idat.append(body)
        elif idat:
            finished_idat = True
        if tag == b"IEND":
            need(size == 0 and end == len(data) and idat, "invalid PNG end or missing image data")
            if decode:
                png_scanlines(dimensions, depth, color, compression, filtering, interlace, idat)
                image_io(data, dimensions)
            return dimensions
        offset = end
    raise Invalid("missing PNG end")


def png_scanlines(dimensions, depth, color, compression, filtering, interlace, idat):
    formats = {0: (1, (1, 2, 4, 8, 16)), 2: (3, (8, 16)), 3: (1, (1, 2, 4, 8)),
               4: (2, (8, 16)), 6: (4, (8, 16))}
    need(color in formats and depth in formats[color][1] and compression == filtering == 0 and interlace in (0, 1),
         "invalid PNG scanline format")
    passes = ((0, 0, 1, 1),) if interlace == 0 else (
        (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
        (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2))
    width, height = dimensions
    shapes = []
    for x, y, dx, dy in passes:
        columns = (width - x + dx - 1) // dx
        rows = (height - y + dy - 1) // dy
        if columns > 0 and rows > 0:
            shapes.append((1 + (columns * depth * formats[color][0] + 7) // 8, rows))
    expected = sum(stride * rows for stride, rows in shapes)
    decoder = zlib.decompressobj()
    try:
        raw = decoder.decompress(b"".join(idat), expected + 1)
    except zlib.error as exc:
        raise Invalid("invalid PNG compressed image data: " + str(exc)) from exc
    need(len(raw) == expected and decoder.eof and not decoder.unused_data and not decoder.unconsumed_tail,
         "invalid PNG compressed image data length or stream closure")
    offset = 0
    for stride, rows in shapes:
        end = offset + stride * rows
        need(all(byte < 5 for byte in raw[offset:end:stride]), "invalid PNG scanline filter")
        offset = end


def image_io(data, dimensions):
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    io = ctypes.CDLL("/System/Library/Frameworks/ImageIO.framework/ImageIO")
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    pointer, index, size = ctypes.c_void_p, ctypes.c_long, ctypes.c_size_t

    def function(library, name, output, *inputs):
        method = getattr(library, name)
        method.restype = output
        method.argtypes = inputs
        return method

    create_data = function(cf, "CFDataCreate", pointer, pointer, ctypes.c_char_p, index)
    create_string = function(cf, "CFStringCreateWithCString", pointer, pointer, ctypes.c_char_p, ctypes.c_uint32)
    create_dict = function(cf, "CFDictionaryCreate", pointer, pointer, ctypes.POINTER(pointer),
                           ctypes.POINTER(pointer), index, pointer, pointer)
    equals = function(cf, "CFEqual", ctypes.c_ubyte, pointer, pointer)
    release = function(cf, "CFRelease", None, pointer)
    create_source = function(io, "CGImageSourceCreateWithData", pointer, pointer, pointer)
    source_type = function(io, "CGImageSourceGetType", pointer, pointer)
    count = function(io, "CGImageSourceGetCount", size, pointer)
    source_status = function(io, "CGImageSourceGetStatus", ctypes.c_int, pointer)
    index_status = function(io, "CGImageSourceGetStatusAtIndex", ctypes.c_int, pointer, size)
    create_image = function(io, "CGImageSourceCreateImageAtIndex", pointer, pointer, size, pointer)
    width = function(cg, "CGImageGetWidth", size, pointer)
    height = function(cg, "CGImageGetHeight", size, pointer)
    release_image = function(cg, "CGImageRelease", None, pointer)
    with contextlib.ExitStack() as stack:
        def owned(obj, cleanup=release):
            need(obj, "PNG ImageIO decode failed")
            stack.callback(cleanup, obj)
            return obj

        contents = owned(create_data(None, data, len(data)))
        png_type = owned(create_string(None, b"public.png", 0x08000100))
        source = owned(create_source(contents, None))
        actual_type = source_type(source)
        need(actual_type and equals(actual_type, png_type) and count(source) == 1 and
             source_status(source) == index_status(source, 0) == 0, "PNG ImageIO source incomplete or invalid")
        keys = (pointer * 1)(pointer.in_dll(io, "kCGImageSourceShouldCacheImmediately"))
        values = (pointer * 1)(pointer.in_dll(cf, "kCFBooleanTrue"))
        options = owned(create_dict(None, keys, values, 1, None, None))
        image = owned(create_image(source, 0, options), release_image)
        need((width(image), height(image)) == dimensions, "PNG decoded dimensions differ from header")


def ordered_server_window(name, pid):
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    pointer, index, type_id = ctypes.c_void_p, ctypes.c_long, ctypes.c_ulong

    def function(library, symbol, output, *inputs):
        method = getattr(library, symbol)
        method.restype = output
        method.argtypes = inputs
        return method

    copy_windows = function(cg, "CGWindowListCopyWindowInfo", pointer, ctypes.c_uint32, ctypes.c_uint32)
    get_type = function(cf, "CFGetTypeID", type_id, pointer)
    array_type = function(cf, "CFArrayGetTypeID", type_id)()
    dictionary_type = function(cf, "CFDictionaryGetTypeID", type_id)()
    string_type = function(cf, "CFStringGetTypeID", type_id)()
    number_type = function(cf, "CFNumberGetTypeID", type_id)()
    count = function(cf, "CFArrayGetCount", index, pointer)
    at = function(cf, "CFArrayGetValueAtIndex", pointer, pointer, index)
    get = function(cf, "CFDictionaryGetValue", pointer, pointer, pointer)
    create_string = function(cf, "CFStringCreateWithCString", pointer, pointer, ctypes.c_char_p, ctypes.c_uint32)
    equal = function(cf, "CFEqual", ctypes.c_ubyte, pointer, pointer)
    is_float = function(cf, "CFNumberIsFloatType", ctypes.c_ubyte, pointer)
    get_number = function(cf, "CFNumberGetValue", ctypes.c_ubyte, pointer, ctypes.c_int, ctypes.POINTER(ctypes.c_int64))
    release = function(cf, "CFRelease", None, pointer)
    window_name, owner_pid, window_id = (pointer.in_dll(cg, symbol) for symbol in
                                         ("kCGWindowName", "kCGWindowOwnerPID", "kCGWindowNumber"))

    def integer(record, key):
        value = get(record, key)
        number = ctypes.c_int64()
        if value and get_type(value) == number_type and not is_float(value) and get_number(value, 4, ctypes.byref(number)):
            return number.value
        return None

    with contextlib.ExitStack() as stack:
        token = create_string(None, name.encode("ascii"), 0x08000100)
        need(token, "could not represent D2 window name")
        stack.callback(release, token)
        windows = copy_windows(0, 0)  # kCGWindowListOptionAll, kCGNullWindowID
        need(windows, "D2 window server enumeration unavailable")
        stack.callback(release, windows)
        need(get_type(windows) == array_type, "invalid D2 window server enumeration")

        def records():
            for i in range(count(windows)):
                record = at(windows, i)
                need(record and get_type(record) == dictionary_type, "invalid D2 window server record")
                yield record

        match = None
        for record in records():
            title = get(record, window_name)
            if title and get_type(title) == string_type and equal(title, token):
                need(match is None, "ambiguous D2 server window name")
                match = record
        need(match and integer(match, owner_pid) == pid, "D2 named window missing or owned by another process")
        selected = integer(match, window_id)
        need(selected is not None and selected > 0 and
             sum(integer(record, window_id) == selected for record in records()) == 1,
             "D2 named window has no unique positive server ID")
        return {"name": name, "pid": pid, "windowID": selected}


def trial(line, state):
    parts = line.split("\t")
    need(len(parts) == 7 and parts[:3] == ["SNAPSHOT-READINESS", state, "candidate"] and parts[4] == "2"
         and all(re.fullmatch(r"(?:0|[1-9][0-9]*)", parts[i]) and int(parts[i]) <= 2**63 - 1 for i in (3, 5, 6))
         and int(parts[3]) <= 1_200_000_000, "invalid candidate readiness")


def ordered_draw_process(config):
    default = "swiftpm-testing-helper"
    line = config["envLines"][0]
    match = re.fullmatch(
        r"SNAPSHOT-ENV: process=(swiftpm-testing-helper|MoonportTests\.[A-Za-z0-9._-]+)"
        r" effective AppleLocale=en_US app-domain AppleLocale=unset", line)
    need(match is not None, "invalid frozen ordered draw process line")
    name = match[1]
    need(name == default or (config.get("familyDiagnostic") is True and not config["offline"]
                             and "ordered" in config and "parallelDrawing" not in config
                             and "drawHelperRoot" not in config and "protectedComparison" not in config),
         "custom process outside the live serial ordered family route")
    return name


def reserved_argv(env, config, reservation, worker_fd):
    need(reservation["state"] is None and worker_fd is not None, "family marker outside worker draw authority")
    env = dict(env, CFFIXED_USER_HOME=reservation["home"]["path"], TMPDIR=reservation["temp"]["path"],
               MACDASH_LIVE="1", MACDASH_SNAPSHOT_READINESS="candidate",
               MACDASH_ENGINE_PATHS=f"v2:{READ_FD}:{WRITE_FD}:{PATH_FD}",
               MACDASH_BATTERY_WORKER="draw-v1", MACDASH_WORKER_FD=str(worker_fd),
               MACDASH_FAMILY_WORKER=ORDERED_FAMILY_MARKER)
    argv = helper_vector(config["bundle"], config["selector"], worker=True)
    process = ordered_draw_process(config)
    if process != argv[0]:
        argv[0] = env["SNAPSHOT_DRAW_PROCESS"] = process
    return argv, env


class LaunchAuthority:
    def __init__(self, config, work, task, shared_home, family=False):
        need((task == "draw" and family or task in SELECTION_ORDER and not family)
             and config.get("offline") is False and config.get("familyDiagnostic") is True
             and "ordered" in config and not {"parallelDrawing", "drawHelperRoot", "protectedComparison"}.intersection(config),
             "unsupported snapshot launch authority")
        self.config = parse(frame(config))
        self.work = parse(frame(work))
        self.task = task
        self.shared_home = shared_home

    def verify_home(self):
        expected = self.config["sharedHome"]
        actual = validate_fd(self.shared_home, expected["path"], True)
        need((actual.st_dev, actual.st_ino) == (expected["device"], expected["inode"]) and
             actual.st_uid == os.geteuid() and stat.S_IMODE(actual.st_mode) == 0o700, "changed approved shared HOME")

    def authorize(self, role, cwd, executable, argv, env, fds, output=None, worker_socket=None, paths=None):
        config, work, task = self.config, self.work, self.task
        remaining(work["deadlineNS"] / 1_000_000_000)
        check_interruption()
        self.verify_home()
        approved_deadline(config)
        need(time.time() < config["guard"]["deadlineEpoch"], "approved wall deadline reached before exec")
        require_live_lock(config)
        need(cwd == config["cwd"] and role in ("helper", "comparator"),
             "pre-exec executable, role or cwd differs from authority")
        need(executable == config["helper" if role == "helper" else "comparator"] and
             digest_fact(executable) == config["pins"][executable], "pre-exec executable, role or cwd differs from authority")
        need(digest_fact(config["bundle"]) == config["pins"][config["bundle"]], "pre-exec bundle differs from authority")
        if role == "comparator":
            need(task == "draw" and output is not None, "comparison outside draw authority")
            r = work["reservation"]
            plan = parse(read(Path(work["root"]) / "plan.json"))
            need(digest_fact(Path(work["root"]) / "plan.json", empty=True)["sha256"] == r["planSHA"] and output in
                 {occurrence_output(plan, item) for item in plan["items"]}, "comparison outside worker occurrence")
            expected_argv = [config["comparator"], "snap-compare", "--out", str(output), "--ref", config["cwd"] + "/Tests/Snapshots"]
            expected_env, expected_fds = config["comparisonEnvironment"], ()
        elif task == "draw":
            worker_fd = worker_socket.fileno()
            r = work["reservation"]
            family_plan(Path(work["root"]), r, config)
            expected_argv, expected_env = reserved_argv(config["environment"], config, r, worker_fd)
            expected_fds = (READ_FD, WRITE_FD, PATH_FD, worker_fd)
            passed_paths(fds, *paths, worker_socket)
        else:
            plan = selection_plan(work, config, task)
            selected = plan["selector"] if plan else None
            expected_argv = helper_vector(config["bundle"], selected, worker=True, listing=task == "listing")
            expected_env = dict(config["environment"], CFFIXED_USER_HOME=work["home"], HOME=work["home"], TMPDIR=work["temp"] + "/",
                                MACDASH_LIVE="0" if task == "listing" else "1",
                                MACDASH_SNAPSHOT_READINESS="wrong-candidate" if task == "wrong-candidate" else "candidate")
            expected_fds = (worker_socket.fileno(),) if plan is not None else ()
            if plan is not None:
                worker_socket.getpeername()
                expected_env["MACDASH_WORKER_FD"] = str(worker_socket.fileno())
                if task != "no-opt-in":
                    expected_env["MACDASH_BATTERY_WORKER"] = plan["request"]
        need(env.get("HOME") == expected_env.get("HOME"), "pre-exec HOME differs from authority")
        need(argv == expected_argv and env == expected_env and fds == expected_fds, "pre-exec argv, environment or descriptors differ from authority")


class Journal:
    def __init__(self, work, launch):
        self.work = work
        self.root = Path(work["root"])
        self.obs = Path(work["observation"])
        self.launch = launch
        self.order = len(rows(self.obs / "journal.jsonl"))
        self.seq = len(rows(self.root / "witness.jsonl"))
        data = read(self.root / "channel.jsonl")
        complete, separator, tail = data.rpartition(b"\n")
        self.channel = len(lines(complete + separator, empty=True))
        self.channel_closed = bool(tail)

    def observe(self, kind, data, occurrence=None):
        self.order += 1
        append(self.obs / "journal.jsonl", {"index": self.order, "run": self.work["run"], "launch": self.launch,
                                           "occurrence": occurrence, "kind": kind, "data": data})

    def witness(self, kind, data, occurrence=None):
        self.seq += 1
        self.observe(kind, data, occurrence)
        append(self.root / "witness.jsonl", {"seq": self.seq, "kind": kind, "launch": self.launch,
                                            "occurrence": occurrence, "data": data})

    def message(self, direction, data, occurrence=None):
        need(not self.channel_closed, "channel frame after truncated wrapper")
        entry = {"direction": direction, "bytes": base64.b64encode(data).decode("ascii")}
        self.channel += 1
        self.observe("socket-frame", entry, occurrence)
        append(self.root / "channel.jsonl", entry)
        self.witness("channel", {"record": self.channel, "direction": direction, "sha256": sha(data)}, occurrence)

    def binding(self, role, path):
        proof = digest_fact(path, role == "compare.log", relative=self.root)
        return dict(proof, role=role)

    def artifact(self, role, path, occurrence=None):
        proof = self.binding(role, path)
        self.witness("artifact", proof, occurrence)
        return proof

    def close(self, artifacts, occurrence=None):
        closed = [self.binding(p["role"], self.root / p["path"]) for p in artifacts]
        need(closed == artifacts, "changed artifact binding at closure")
        self.witness("close", {"artifacts": closed}, occurrence)


def spawn(journal, config, role, argv, env, log, deadline, authority, pass_fds=(), occurrence=None,
          output_dir=None, worker_socket=None, paths=None, register=None):
    remaining(deadline)
    executable = config["helper" if role == "helper" else "comparator"]
    binary_sha = config["pins"][executable]["sha256"]
    need(digest_fact(executable) == config["pins"][executable], "changed executable " + executable)
    if role == "helper":
        need(digest_fact(config["bundle"]) == config["pins"][config["bundle"]], "changed bundle")
    proc = None
    registered = False
    try:
        with owned_transition(), Path(log).open("xb", buffering=0) as output:
            authority.authorize(role, config["cwd"], executable, argv, env, pass_fds, output_dir, worker_socket, paths)
            check_interruption()
            started = time.monotonic_ns()
            proc = subprocess.Popen(argv, executable=executable, env=env, cwd=config["cwd"], stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=subprocess.STDOUT, pass_fds=pass_fds, start_new_session=True)
            if role == "comparator":
                proc.engine_comparison_start = started
            if register is not None:
                register(occurrence, proc)
                registered = True
            record = {"role": role, "pid": proc.pid, "cwd": config["cwd"], "argv": argv,
                      "environment": env, "executable": executable, "executableSHA": binary_sha,
                      "bundleSHA": config["bundleSHA"] if role == "helper" else None}
            journal.witness("spawn", record, occurrence)
        check_interruption()
    except BaseException as exc:
        if proc is not None and not registered:
            finish_owned(journal, proc, role, occurrence, exc)
        raise
    return proc


def record_exit(journal, proc, role, occurrence=None):
    if not getattr(proc, "engine_exit_attempted", False):
        need(proc.returncode is not None, "unproved raw process exit")
        # The external row may exist even if the witness append raises.
        proc.engine_exit_attempted = True
        record = {"role": role, "pid": proc.pid, "status": status(proc.returncode)}
        journal.witness("exit", record, occurrence)
        if hasattr(proc, "engine_stop_signals"):
            journal.observe("process-teardown", {"role": role, "pid": proc.pid, "signals": proc.engine_stop_signals,
                                                  "groupMembers": sorted(group_members(proc.pid))}, occurrence)


def finish_owned(journal, proc, role, occurrence, primary):
    faults = []
    with owned_transition():
        try:
            stop_group(proc)
        except (OSError, Invalid, subprocess.SubprocessError) as exc:
            faults.append(str(exc))
            if proc.returncode is None and leader_exited(proc, 0):
                proc.wait()
        if proc.returncode is not None:
            try:
                record_exit(journal, proc, role, occurrence)
            except (OSError, Invalid, ValueError) as exc:
                faults.append(str(exc))
        for reason in list(faults):
            try:
                journal.observe("collection-error", {"reason": reason}, occurrence)
            except (OSError, Invalid, ValueError) as exc:
                faults.append(str(exc))
        if faults:
            raise Invalid(str(primary) + "; process cleanup: " + "; ".join(faults)) from primary


def reap(journal, proc, role, deadline, occurrence=None):
    try:
        code = finish_group(proc, deadline)
        with owned_transition():
            record_exit(journal, proc, role, occurrence)
        check_interruption()
        need(not getattr(proc, "engine_leader_first", False), role + " leader exited before an owned descendant")
        return code
    except BaseException as exc:
        failure = exc
        if isinstance(exc, subprocess.TimeoutExpired) or (isinstance(exc, Invalid) and str(exc) == "hard deadline reached"):
            failure = Invalid(role + " timed out")
        finish_owned(journal, proc, role, occurrence, failure)
        if failure is not exc:
            journal.observe("timeout", {"role": role, "pid": proc.pid}, occurrence)
            raise failure from exc
        raise


def rendered(journal, output, state, occurrence, ready, family_pixels):
    roles = (("png", "current/" + state + ".png"), ("rendered.tsv", "rendered.tsv"), ("timing.txt", "timing.txt"))
    need(set(os.listdir(output)) == {"current", "rendered.tsv", "timing.txt"}
         and os.listdir(output / "current") == [state + ".png"],
         "extra or missing rendered paths")
    path = output / roles[0][1]
    png, original = file_fact(path, relative=journal.root)
    dimensions = png_structure(png, decode=True)
    need(list(dimensions) == family_pixels, "family PNG dimensions differ from verified final sample")
    need(digest_fact(path, relative=journal.root) == original, "PNG changed during decode")
    need(read(output / "rendered.tsv") == (state + "\tok\n" + footer(state)).encode(), "wrong rendered singleton")
    timing = lines(read(output / "timing.txt"))
    need(len(timing) == 1 and re.fullmatch(r"render_seconds: [0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?", timing[0]),
         "invalid render timing record")
    proofs = []
    for index, (role, path) in enumerate(roles):
        proof = journal.artifact(role, output / path, occurrence)
        if role == "png":
            need(dict(original, role="png") == proof, "PNG binding changed after decode")
        local = dict(proof, path=path)
        del local["role"]
        need(frame(local) == frame(ready[index]), "ready file proof differs from actual " + role)
        proofs.append(proof)
    return proofs


def start_comparison(journal, config, output, deadline, authority, occurrence, register=None):
    argv = [config["comparator"], "snap-compare", "--out", str(output), "--ref", config["cwd"] + "/Tests/Snapshots"]
    proc = spawn(journal, config, "comparator", argv, config["comparisonEnvironment"], output / "compare.log",
                 deadline, authority, occurrence=occurrence, output_dir=output, register=register)
    return proc, deadline


def comparison_originals(journal, output, occurrence):
    paths = [(role, output / role) for role in COMPARISON_FILES[:2]]
    for role, member in paths:
        try:
            fact = journal.binding(role, member)
        except (Invalid, OSError, ValueError) as exc:
            data = {"role": role, "path": str(member), "proof": None, "error": str(exc)}
        else:
            data = {"role": role, "path": str(member), "proof": fact, "error": None}
        journal.observe("available-original", data, occurrence)


def comparison_result(journal, config, output, state, occurrence, proc, code):
    journal.witness("compare", {"pid": proc.pid, "status": status(code)}, occurrence)
    need(code == 0, "comparator returned " + status(code))
    has_reference = "Tests/Snapshots/" + state + ".png" in config["references"]
    _, verdict = result_row(read(output / "results.tsv"), state, has_reference)
    masks = os.listdir(output / "diff")
    need(masks == ([state + ".png"] if verdict == "CHANGED" else []), "wrong comparison mask membership")
    proofs = [journal.artifact(role, output / role, occurrence) for role in COMPARISON_FILES[:2]]
    if masks:
        mask = output / "diff" / masks[0]
        png_structure(read(mask))
        proofs.append(journal.artifact("mask", mask, occurrence))
    return proofs


def compare(journal, config, output, state, deadline, authority, occurrence=None):
    proc = None
    try:
        with owned_transition():
            proc, deadline = start_comparison(journal, config, output, deadline, authority, occurrence)
        check_interruption()
        code = reap(journal, proc, "comparator", deadline, occurrence)
        journal.observe("comparison-interval", {"pid": proc.pid, "startNS": proc.engine_comparison_start,
                                                 "endNS": time.monotonic_ns()}, occurrence)
    finally:
        if proc is not None and not getattr(proc, "engine_exit_attempted", False):
            finish_owned(journal, proc, "comparator", occurrence, sys.exc_info()[1])
        comparison_originals(journal, output, occurrence)
    return comparison_result(journal, config, output, state, occurrence, proc, code)


def check_receipt(entry, reservation, pid, index):
    fields(entry, "version run launch planSHA role state side home temp out pid index action actual result")
    need(frame({k: entry[k] for k in reservation}) == frame(reservation) and
         type(entry["pid"]) is int and entry["pid"] == pid and type(entry["index"]) is int and entry["index"] == index,
         "path receipt identity or order mismatch")
    fields(entry["result"], "status error")
    result = entry["result"]
    need(result == {"status": "ok", "error": None} or
         (result["status"] == "error" and type(result["error"]) is str and result["error"]),
         "invalid path receipt result")


def receipts(journal, reservation, pid, path):
    raw = rows(path)
    for index, entry in enumerate(raw, 1):
        check_receipt(entry, reservation, pid, index)
    return raw


def validation(entry, action, reservation, output):
    need(entry["action"] == action and entry["result"]["status"] == "ok", "missing successful " + action)
    actual = entry["actual"]
    fields(actual, "fixedHome nsHome fileManagerHome environmentTemp nativeTemp output")
    home = reservation["home"]
    need(actual["output"] == output, "invalid path validation output")
    need(actual["fixedHome"] == home["path"] and actual["environmentTemp"] == reservation["temp"]["path"] and
         type(actual["nativeTemp"]) is str and actual["nativeTemp"].startswith("/"),
         "invalid path validation evidence")
    for api in ("nsHome", "fileManagerHome"):
        observed = actual[api]
        fields(observed, "path device inode")
        path = observed["path"]
        alias = home["path"][len("/private"):]
        need(path in (home["path"], alias) and
             (path != alias or os.path.realpath("/tmp") == "/private/tmp") and
             frame(dict(observed, path=home["path"])) == frame(home), "home API does not identify the reservation")


def capture_group(group, reservation):
    need([row["action"] for row in group] == ["capture-destination", "capture-read", "capture-remove"],
         "wrong capture reservation, read or removal order")
    for row in group:
        fields(row["actual"], "path directory device inode length")
    dest, read_or_removed, final = [row["actual"] for row in group]
    directory_binding = dest["directory"]
    fields(directory_binding, "path device inode")
    parent = Path(directory_binding["path"])
    path = Path(dest["path"])
    need(parent.parent == Path(reservation["temp"]["path"]) and path.parent == parent and
         re.fullmatch(r"md-wincap-[A-Fa-f0-9-]{36}\.png", path.name) and
         all(type(directory_binding[k]) is int and directory_binding[k] > 0 for k in ("device", "inode")),
         "capture outside verified reservation")
    need(all(row["actual"]["path"] == dest["path"] and row["actual"]["directory"] == directory_binding for row in group),
         "capture receipt bindings changed")
    need(all(dest[key] is None for key in ("device", "inode", "length")) and group[0]["result"]["status"] == "ok",
         "capture destination was not absent")
    need(all(row["result"]["status"] == "ok" for row in group) and final == read_or_removed and
         all(type(final[k]) is int and final[k] > 0 for k in ("device", "inode", "length")),
         "invalid capture identity, read or removal")
    need(not os.path.lexists(parent), "capture directory still present")
    return str(parent)


def worker_receipts(segment, reservation, output, state, owner, raw_expected):
    need(len(segment) == (10 if raw_expected else 8), "wrong number of occurrence path receipts")
    validation(segment[0], "validate-home", reservation, reservation["out"]["path"])
    validation(segment[-1], "validate-home", reservation, reservation["out"]["path"])
    captures = segment[1:-1]
    if raw_expected:
        first, last = captures[0], captures[-1]
        need(type(owner) is dict, "missing Raw path owner")
        raw = {"path": owner["directory"], "device": owner["device"], "inode": owner["inode"]}
        need(Path(raw["path"]).parent == Path(reservation["temp"]["path"]) and
             [first["action"], last["action"]] == ["raw-create", "raw-remove"] and
             frame(first["actual"]) == frame(raw) == frame(last["actual"]) and
             first["result"]["status"] == last["result"]["status"] == "ok" and not os.path.lexists(raw["path"]),
             "Raw path receipts differ from owner or cleanup")
        captures = captures[1:-1]
    return [capture_group(captures[i:i + 3], reservation) for i in (0, 3)]


def require_vacant_descriptor(target):
    try:
        os.fstat(target)
    except OSError as exc:
        need(exc.errno == 9, "cannot check requested evidence descriptor")
    else:
        raise Invalid("reserved descriptor already in use")


def descriptor_copy(source, target):
    require_vacant_descriptor(target)
    os.dup2(source, target, inheritable=False)


def b64(raw):
    return base64.b64encode(raw).decode("ascii")


def lookup(parent, name):
    try:
        return os.stat(name, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        return None


def observed_stat(info):
    return dict(zip(("device", "inode", "length", "uid", "mode", "links"),
                    (info.st_dev, info.st_ino, info.st_size, info.st_uid, info.st_mode, info.st_nlink)))


class PathObserver:
    def __init__(self, journal, sock, source, path, reservation, held, pid, deadline, stack):
        self.journal = journal
        self.sock = sock
        self.source = source
        self.path = path
        self.reservation = reservation
        self.pid = pid
        self.deadline = deadline
        self.stack = stack
        self.held = held
        self.pending = b""
        self.seq = self.index = self.offset = 0
        self.active = None
        self.actions = []
        self.path_failure = False
        self.body = False
        self.terminal = None
        self.closed = False
        self.removing = None
        self.children = {}
        self.exchange_deadline = None
        self.capture_digests = None
        self.family_import = False
        self.family_archive = None
        self.ordered_raw = False
        self.d2_expectation = None
        self.d2_reads = []

    def begin(self, occurrence, raw_expected, d2_expectation):
        self.active = occurrence
        self.ordered_raw = raw_expected is True
        self.actions = (["validate-home"] + (["raw-create"] if raw_expected else []) +
                        ["capture-destination", "capture-read", "capture-remove"] * 2 +
                        (["raw-remove"] if raw_expected else []) + ["validate-home"])
        self.path_failure = False
        self.d2_expectation = d2_expectation
        self.d2_reads = []

    def measured(self, path, kind, objects, deadline, fd=None, parent=None, name=None):
        record = dict(path=path, kind=kind, lookup=None, descriptor=None, stat=None, statOutput=None, statExit=None)
        objects.append(record)
        bound = lookup(parent, name) if parent is not None else os.lstat(path)
        if bound is not None:
            record["lookup"] = observed_stat(bound)
        if kind == "absent":
            need(bound is None, "observer expected absence at " + path)
            return
        need(bound is not None, "observer missing object at " + path)
        current = os.fstat(fd)
        record["descriptor"] = observed_stat(current)
        need(record["lookup"] == record["descriptor"] and fd_path(fd) == path and current.st_uid == os.geteuid(),
             "observer replaced lookup or descriptor at " + path)
        if kind == "directory":
            need(stat.S_ISDIR(current.st_mode) and stat.S_IMODE(current.st_mode) == 0o700,
                 "observer unsafe directory at " + path)
        else:
            need(stat.S_ISREG(current.st_mode) and current.st_nlink == 1
                 and (kind == "archive-file" or current.st_size > 0),
                 "observer unsafe " + ("archive file" if kind == "archive-file" else "capture file") + " at " + path)
        with owned_transition():
            process = subprocess.Popen(["/usr/bin/stat", "-f", "%z %d %i", path], stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            check_interruption()
            output, _ = process.communicate(timeout=remaining(deadline))
        except subprocess.TimeoutExpired as exc:
            record["statOutput"] = b64(exc.output or b"")
            raise
        finally:
            with owned_transition():
                stop_group(process)
                record["statExit"] = process.returncode
        record.update(statOutput=b64(output), statExit=process.returncode)
        need(process.returncode == 0 and re.fullmatch(rb"[0-9]+ [0-9]+ [0-9]+\n", output),
             "observer independent stat failed at " + path)
        record["stat"] = list(map(int, output.split()))
        need(record["stat"] == [current.st_size, current.st_dev, current.st_ino] and
             fd_path(fd) == path and observed_stat(os.fstat(fd)) == record["descriptor"] and
             (second := (lookup(parent, name) if parent is not None else os.lstat(path))) is not None and
             observed_stat(second) == record["lookup"], "observer changed binding around independent stat at " + path)
        return current

    def measurement(self, request, entry, objects, deadline):
        action, actual, step = (request[k] for k in ("action", "actual", "step"))
        reservation = self.reservation
        failed = entry is not None and entry["result"]["status"] == "error"
        need(self.body and (self.active is not None or request["index"] <= 2), "unscheduled worker path observation")
        if request["index"] <= 2:
            need(action == ("validate-home", "validate-temp")[request["index"] - 1] and self.active is None,
                 "unscheduled initial worker validation")
        elif failed:
            self.path_failure = True
        elif self.path_failure:
            need(action in ("raw-remove", "capture-remove"), "new path use after a failed occurrence path operation")
        else:
            need(self.actions and action == self.actions[0], "unscheduled occurrence path observation")
            if step == "appended":
                del self.actions[0]
        if action.startswith("validate-"):
            need(step == "appended" and action in ("validate-home", "validate-temp"),
                 "unexpected observer validation")
            fields(actual, "fixedHome nsHome fileManagerHome environmentTemp nativeTemp output")
            if not failed:
                validation(entry, action, reservation, reservation["out"]["path"])
            for role in ("home", "temp", "out"):
                fact = reservation[role]
                bound = self.measured(fact["path"], "directory", objects, deadline, self.held[role])
                need((bound.st_dev, bound.st_ino) == (fact["device"], fact["inode"]), "observer changed reserved " + role)
            return
        temp = reservation["temp"]["path"]
        temp_fd = self.held["temp"]
        validate_fd(temp_fd, temp, True)
        raw = action in ("raw-create", "raw-remove")
        need(raw or action in ("capture-destination", "capture-read", "capture-body", "capture-remove"),
             "unknown observer action")
        if self.family_import and not raw and not failed:
            need(self.family_archive is not None, "missing iPhone archive acquisition barrier")
            _, measured, children = self.family_archive
            for (parent, name, fd), original in zip(children, measured[1:]):
                entry = lookup(parent, name)
                need(entry is not None and observed_stat(entry) == observed_stat(os.fstat(fd)) == original["descriptor"],
                     "iPhone archive removed or changed before both captures")
        if self.ordered_raw and not raw and not failed:
            owners = [(path, held[0]) for path, held in self.children.items() if Path(path).name.startswith("md-snap-batraw-")]
            need(len(owners) == 1, "missing held Raw directory during capture")
            path, fd = owners[0]
            validate_fd(fd, path, True)
        fields(actual, "path device inode" if raw else "path directory device inode length")
        if failed and (action != "capture-body" or actual["path"] is None or actual["directory"] is None):
            return
        path = actual["path"]
        directory = path if raw else actual["directory"]["path"]
        name = Path(directory).name
        pattern = (r"md-snap-batraw-" + str(self.pid) + r"\.[A-Fa-f0-9-]{36}") if raw else r"capture-[A-Fa-f0-9-]{36}"
        need(directory == temp + "/" + name and re.fullmatch(pattern, name), "observer unowned child path")
        if not raw:
            fields(actual["directory"], "path device inode")
            leaf = Path(path).name
            need(path == directory + "/" + leaf and re.fullmatch(r"md-wincap-[A-Fa-f0-9-]{36}\.png", leaf),
                 "observer unowned capture leaf")
        if action in ("raw-create", "capture-destination"):
            need(step == "appended" and directory not in self.children, "observer duplicate child creation")
            fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | NOFOLLOW, dir_fd=temp_fd)
            ownership = contextlib.ExitStack()
            self.stack.enter_context(ownership)
            ownership.callback(os.close, fd)
            self.children[directory] = (fd, ownership, None, None)
        need(directory in self.children, "observer has no owned child " + directory)
        fd, ownership, file_fd, prior = self.children[directory]
        if action.endswith("-remove") and step == "appended":
            if not raw:
                self.measured(path, "absent", objects, deadline, parent=fd, name=leaf)
            self.measured(directory, "absent", objects, deadline, parent=temp_fd, name=name)
            ownership.close()
            del self.children[directory]
            return
        info = self.measured(directory, "directory", objects, deadline, fd, temp_fd, name)
        claim = actual if raw else actual["directory"]
        need((info.st_dev, info.st_ino) == (claim["device"], claim["inode"]), "observer child identity differs")
        present = os.listdir(fd)
        if raw:
            need(not present, "observer Raw directory has unexpected members")
            return
        claim = (actual["device"], actual["inode"], actual["length"])
        if action == "capture-body":
            reason = entry["result"]["error"]
            need(failed and isinstance(reason, str), "observer missing capture body error")
            if reason.startswith("screencapture -l ") and " did not exit within 20 s" in reason:
                raise Invalid("observer capture process exit unproved")
            if file_fd is not None:
                need(prior == ("capture-read", claim) and present == [leaf],
                     "observer capture body differs from successful read")
                return
            self.children[directory] = (fd, ownership, None, (action, None))
            if present:
                # A failed body can leave an unread file. Observe it at its separate removal gate.
                need(present == [leaf], "observer capture directory has unexpected members")
                return
        if claim == (None, None, None):
            need(not present and (action != "capture-remove" or prior == ("capture-body", None)), "observer missing capture binding")
            self.measured(path, "absent", objects, deadline, parent=fd, name=leaf)
            return
        need(present == [leaf] and action in ("capture-read", "capture-remove"), "observer unexpected capture contents")
        if file_fd is None:
            need(action == "capture-read" or prior == ("capture-body", None), "observer never observed the capture read")
            file_fd = os.open(leaf, os.O_RDONLY | os.O_NONBLOCK | NOFOLLOW, dir_fd=fd)
            ownership.callback(os.close, file_fd)
            self.children[directory] = (fd, ownership, file_fd, (action, claim))
        else:
            need(action == "capture-remove" and prior == ("capture-read", claim), "observer capture use and removal facts differ")
        file_info = self.measured(path, "file", objects, deadline, file_fd, fd, leaf)
        need((file_info.st_dev, file_info.st_ino, file_info.st_size) == claim, "observer capture identity or length differs")
        if self.capture_digests is not None:
            proof = digest_fact(path)
            need((proof["device"], proof["inode"], proof["length"]) == claim,
                 "family transient bytes differ from held file")
            objects[-1]["original"] = proof
            if action == "capture-read":
                self.capture_digests[path] = proof
            elif prior is not None and prior[0] == "capture-read":
                need(self.capture_digests.get(path) == proof, "family transient changed before removal")

    def observe_d2(self, action, path, deadline):
        expected = self.d2_expectation
        need(expected["occurrence"] == self.active and expected["pid"] == self.pid,
             "D2 window observation outside its reserved occurrence")
        check_interruption()
        remaining(deadline)
        found = ordered_server_window(expected["name"], self.pid)
        check_interruption()
        remaining(deadline)
        prior = self.d2_reads[-1] if self.d2_reads else None
        if action == "capture-destination":
            need(len(self.d2_reads) < 2 and
                 (prior is None or (prior["after"] == found and prior["path"] != path)),
                 "D2 destination is repeated or its server window changed")
            self.d2_reads.append({"index": len(self.d2_reads) + 1, "before": found, "after": None, "path": path})
        else:
            need(prior is not None and prior["path"] == path and prior["after"] is None and prior["before"] == found,
                 "D2 read does not match its witnessed destination and server window")
            prior["after"] = found

    def service(self):
        need(not self.closed, "path observer already closed")
        chunk = self.sock.recv(4096)
        if not chunk:
            self.close()
            need(not self.pending and self.removing is None, "partial path request or pending removal at EOF")
            return
        if self.exchange_deadline is None:
            self.exchange_deadline = min(self.deadline, deadline_now() + 5)
        self.pending += chunk
        if b"\n" not in self.pending:
            return
        raw, extra = self.pending.split(b"\n", 1)
        raw += b"\n"
        self.pending = extra
        self.journal.observe("path-request", {"bytes": b64(raw)}, self.active)
        reply = b""
        request = {}
        objects = []
        error = None
        entry = None
        try:
            request = parse(raw)
            keys = "version run launch planSHA pid seq index step action"
            fields(request, keys + " actual")
            envelope = {k: request[k] for k in keys.split()}
            expected = {k: self.reservation[k] for k in ("version", "run", "launch", "planSHA")}
            expected.update(pid=self.pid, seq=self.seq + 1, index=self.index + 1)
            need(frame({k: envelope[k] for k in expected}) == frame(expected), "observer request identity or sequence differs")
            need(type(request["action"]) is str and request["step"] in ("appended", "removing") and not extra,
                 "observer invalid step or premature request")
            need(not select.select([self.sock], [], [], 0)[0], "observer premature request or EOF before reply")
            self.seq += 1
            step, action, actual = (request[k] for k in ("step", "action", "actual"))
            removal = action in ("raw-remove", "capture-remove")
            entry = None
            validate_fd(self.source, self.path, False)
            if step == "appended":
                row = os.pread(self.source, os.fstat(self.source).st_size - self.offset, self.offset)
                entry = parse(row)
                check_receipt(entry, self.reservation, self.pid, self.index + 1)
                need(entry["action"] == action and frame(entry["actual"]) == frame(actual),
                     "observer request differs from appended receipt")
                self.offset += len(row)
                self.index += 1
                if self.removing is not None:
                    need(self.removing == (action, frame(actual)), "capture identity, read or removal differs from observer permission"
                         if action == "capture-remove" else "Raw removal receipt differs from observer permission")
                    self.removing = None
                else:
                    need(not removal or entry["result"]["status"] == "error", "observer removal success lacks immediate permission")
            else:
                need(removal and self.removing is None and os.fstat(self.source).st_size == self.offset,
                     "observer invalid removal permission request")
                self.removing = (action, frame(actual))
            self.measurement(request, entry, objects, self.exchange_deadline)
            if (self.d2_expectation is not None and action in ("capture-destination", "capture-read")
                    and entry is not None and entry["result"]["status"] == "ok"):
                self.observe_d2(action, actual["path"], self.exchange_deadline)
        except (Invalid, OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError, Cancelled) as exc:
            error = str(exc)
        check = {k: request.get(k) for k in ("seq", "index", "step", "action")}
        self.journal.observe("path-check", dict(check, objects=objects, error=error), self.active)
        sent = 0
        send_error = None
        if all(k in request for k in ("version", "run", "launch", "planSHA", "pid", *check)):
            echo = {k: v for k, v in request.items() if k != "actual"}
            reply = frame(dict(echo, decision="ack" if error is None else "reject"))
            try:
                need(not select.select([self.sock], [], [], 0)[0], "observer premature request or EOF at reply")
                while sent < len(reply):
                    self.sock.settimeout(remaining(self.exchange_deadline))
                    count = self.sock.send(reply[sent:])
                    need(count > 0, "observer socket closed during reply")
                    sent += count
            except (Invalid, OSError, Cancelled) as exc:
                send_error = str(exc)
        else:
            send_error = "observer request cannot be answered"
        self.journal.observe("path-reply", {"bytes": b64(reply), "sent": sent, "error": send_error}, self.active)
        self.exchange_deadline = None
        need(error is None and send_error is None, error or send_error)

    def close(self):
        if not self.closed:
            self.closed = True
            self.journal.observe("path-eof", {"partial": b64(self.pending)}, self.active)

    def wait(self, peer=None):
        while not self.closed:
            until = self.exchange_deadline or self.deadline
            sockets = [self.sock] + ([peer] if peer is not None else [])
            ready, _, _ = select.select(sockets, [], [], remaining(until))
            need(ready, "path observer or worker channel timed out")
            if peer in ready and (self.sock not in ready or self.sock.recv(1, socket.MSG_PEEK)):
                return
            self.service()

    def poll_eof(self):
        if not self.closed and select.select([self.sock], [], [], 0)[0] and self.sock.recv(1, socket.MSG_PEEK) == b"":
            self.service()

    def permission(self):
        # The peer is at a W1 barrier. A path request cannot still be in flight.
        self.poll_eof()
        need(not self.closed and not self.pending and self.removing is None,
             "path observer closed or incomplete before worker permission")
        need(not select.select([self.sock], [], [], 0)[0], "unexpected path request or EOF at worker barrier")


class Transport:
    def __init__(self, journal, sock, deadline, observer, plan):
        self.journal = journal
        self.sock = sock
        self.deadline = deadline
        self.pending = b""
        self.observer = observer
        self.plan = plan
        self.closed = False

    def incoming_fragment(self):
        event_key = b'{"event":'
        if self.pending.startswith(event_key):
            value = self.pending[len(event_key):]
            events = ("body", "start", "phase", "ready", "terminal", "archive")
            return any(frame(event)[:-1].startswith(value) for event in events)
        # Swift's sorted-key frame shares its first three members with the outgoing plan.
        # The data member begins only an incoming event.
        identity = frame({key: self.plan[key] for key in ("attempt", "batch", "context")})
        header = identity[:-2] + b',"data":'
        return self.pending in (header, header + b'{')

    def send(self, raw, occurrence=None):
        sent = 0
        self.journal.observe("socket-send-intent", {"bytes": b64(raw)}, occurrence)
        try:
            while sent < len(raw):
                self.sock.settimeout(remaining(self.deadline))
                n = self.sock.send(raw[sent:])
                need(n > 0, "closed socket during send")
                sent += n
        except BaseException:
            self.journal.observe("socket-send-failed", {"bytes": base64.b64encode(raw[:sent]).decode()}, occurrence)
            raise
        self.journal.observe("socket-send-result", {"bytes": b64(raw)}, occurrence)
        self.journal.message("to-worker", raw, occurrence)

    def next(self):
        if self.observer is not None:
            self.observer.poll_eof()
        while b"\n" not in self.pending:
            if self.observer is not None:
                self.observer.wait(self.sock)
            self.receive()
            if self.closed:
                return None
        return self.buffered_event()

    def receive(self):
        self.sock.settimeout(remaining(self.deadline))
        chunk = self.sock.recv(4096)
        if chunk:
            self.journal.observe("socket-recv", {"bytes": base64.b64encode(chunk).decode()})
            self.pending += chunk
        else:
            self.closed = True
            self.journal.observe("socket-eof", {"partial": b64(self.pending), "direction": "from-worker",
                                                "active": self.observer.active if self.observer else None})
            if self.pending:
                # The raw fragment lives in the observation log. The channel holds an unfinished wrapper.
                tail = b'{"direction":"from-worker"' if self.incoming_fragment() else b'{'
                self.journal.channel_closed = True
                append_bytes(self.journal.root / "channel.jsonl", tail)
            need(not self.pending, "partial incoming worker frame")

    def buffered_event(self):
        raw, self.pending = self.pending.split(b"\n", 1)
        raw += b"\n"
        try:
            event = parse(raw)
        except (Invalid, ValueError):
            self.journal.message("from-worker", raw)
            raise
        item = event.get("item")
        occurrence = item.get("occurrence") if type(item) is dict and type(item.get("occurrence")) is str else None
        self.journal.message("from-worker", raw, occurrence)
        return event


def event_identity(plan, digest, pid, sequence):
    return {**{k: plan[k] for k in ("request", "run", "launch", "slot", "generation", "attempt", "batch", "context")},
            "planSHA": digest, "pid": pid, "seq": sequence}


def match_event(event, expected):
    fields(event, "event seq request planSHA pid run launch slot generation attempt batch context item data")
    need(frame({key: event[key] for key in expected}) == frame(expected) and type(event["data"]) is dict,
         "wrong worker event identity, sequence or prefix")


def worker_log(data, stages, env):
    log = lines(data)
    head = ["◇ Test run started.", "◇ Suite SerialTests started.", f"◇ Test {TEST} started."]
    tail = [f"✔ Test {TEST}", "✔ Suite SerialTests", "✔ Test run with 1 test in 1 suite"]
    events = [line for line in log if line.startswith(("◇ ", "✔ ", "✘ ", *SKIPS))]
    need(events[:3] == head and len(events) == 6 and events[-1] == log[-1] and
         all(re.fullmatch(re.escape(label) + " passed after " + DURATION + r" seconds\.", line)
             for label, line in zip(tail, events[3:])), "worker success test grammar is incomplete or skipped")
    progress = [line for line in log if line.startswith(("SNAPSHOT-ENV:", "SNAPSHOT-READINESS\t", "BATTERY-WORKER-FOOTPRINT "))]
    offset = 0
    for _, state, _, _, _, sample in stages:
        backdrop = state.startswith("content-backdrop-")
        before, after = (env[:2], []) if backdrop else (env[:3], env[-1:])
        size = len(before) + len(after) + 2
        group = progress[offset:offset + size]
        need(len(group) == size, "extra or missing worker trial, environment or footprint")
        need(group[:len(before)] == before and group[len(before) + 1:-1] == after, "worker environment changed")
        trial(group[len(before)], state)
        footprint = "BATTERY-WORKER-FOOTPRINT source={source} pid={pid} ordinal={ordinal} status={status} bytes={bytes} errno=-"
        need(group[-1] == footprint.format_map(sample), "worker log footprint differs from frame")
        offset += size
    need(offset == len(progress), "extra or missing worker trial, environment or footprint")


def family_plan(root, reservation, config):
    raw = read(root / "plan.json")
    plan = parse(raw)
    fields(plan, "version run context request selector launch slot generation attempt theme batch home out items controls")
    fields(reservation, "version run launch role state side home temp out planSHA")
    need(reservation["version"] == 1 and reservation["role"] == "worker"
         and reservation["state"] is None and reservation["side"] is None and reservation["planSHA"] == sha(raw),
         "family plan digest or reservation differs")
    for role, basename in (("home", "worker-home"), ("temp", "worker-temp"), ("out", "worker")):
        need(reservation[role] == directory_fact(root / basename, private=True), "family reservation path differs")
    group, _, _ = ordered_group(config)
    need(root.parent.name == f"group-{config['groupIndex']}", "family plan outside ordered group directory")
    expected = {"version": 1, "run": reservation["run"], "launch": reservation["launch"], "request": FAMILY_REQUEST,
                "context": digest_fact(root / "context.tsv", empty=True)["sha256"],
                "selector": config["selector"], "slot": 1, "attempt": 1,
                "theme": group["theme"], "batch": 1, "controls": [], "home": reservation["home"]["path"],
                "out": reservation["out"]["path"]}
    need(frame({key: plan[key] for key in expected}) == frame(expected)
         and selector(config["fullID"]) == config["selector"], "family plan envelope or selector differs")
    need(type(plan["items"]) is list and len(plan["items"]) == len(group["states"]), "family plan collapsed occurrences")
    identities = [plan[key] for key in ("run", "launch", "generation")]
    for ordinal, (item, state) in enumerate(zip(plan["items"], group["states"]), 1):
        fields(item, "ordinal occurrence state")
        need(type(item["ordinal"]) is int and item["ordinal"] == ordinal and item["state"] == state,
             "family plan reordered or replaced occurrence")
        identities.append(item["occurrence"])
    need(all(type(value) is str and str(uuid.UUID(value)) == value for value in identities)
         and len(set(identities)) == len(identities), "family plan identity is invalid or duplicated")
    return raw, plan


def family_archive(proof, item, output, observer, temporary, stack):
    fields(proof, "output root file owners resolverVerified")
    need(proof["output"] == str(output) and proof["resolverVerified"] is True,
         "iPhone import exclusive binding or resolver differs")
    reserved = observer.reservation["temp"]
    root, file = proof["root"], proof["file"]
    need(type(root) is str and type(file) is str and "\0" not in root and "\0" not in file,
         "invalid iPhone archive path")
    root_parts, file_parts, temp_parts = components(root), components(file), components(reserved["path"])
    root_name = root_parts[-1]
    suffix = root_name.removeprefix("moonport-snapshot-iphone-")
    need(root_parts[:-1] == temp_parts and file_parts[:-2] == root_parts and suffix != root_name
         and re.fullmatch(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", suffix),
         "iPhone archive outside reserved temporary directory or invalid component")
    owners = proof["owners"]
    need(type(owners) is list and len(owners) == 4, "missing iPhone archive ownership")
    for owner in owners:
        fields(owner, "device inode")
        need(all(type(v) is int and v > 0 for v in owner.values()), "invalid iPhone archive identity")
    need(len({(owner["device"], owner["inode"]) for owner in owners}) == 4, "repeated iPhone archive owner")
    need(owners[0] == {key: reserved[key] for key in ("device", "inode")},
         "iPhone archive parent identity differs from reserved temporary directory")

    objects, children = [], []
    try:
        paths = [root, file.rsplit("/", 1)[0], file]
        parent = temporary
        check_interruption()
        remaining(observer.deadline)
        observer.measured(reserved["path"], "directory", objects, observer.deadline, temporary)
        for index, path in enumerate(paths, 1):
            name = path.rsplit("/", 1)[1]
            need(os.listdir(parent) == [name] and lookup(parent, name) is not None,
                 "missing or extra iPhone archive entry before witness")
            is_directory = index < 3
            flags = os.O_RDONLY | NOFOLLOW | (os.O_DIRECTORY if is_directory else os.O_NONBLOCK)
            fd = os.open(name, flags, dir_fd=parent)
            stack.callback(os.close, fd)
            kind = "directory" if is_directory else "archive-file"
            check_interruption()
            remaining(observer.deadline)
            observer.measured(path, kind, objects, observer.deadline, fd, parent, name)
            children.append((parent, name, fd))
            parent = fd
        need([{"device": obj["descriptor"]["device"], "inode": obj["descriptor"]["inode"]} for obj in objects] == owners,
             "iPhone archive identities differ from independent witness")
        for parent, name, fd in children:
            need(os.listdir(parent) == [name], "iPhone archive membership changed before acknowledgment")
            info = lookup(parent, name)
            need(info is not None and observed_stat(info) == observed_stat(os.fstat(fd)),
                 "iPhone archive changed before acknowledgment")
    finally:
        observer.journal.observe("family-archive-acquired", {"proof": proof, "objects": objects}, item["occurrence"])
    return proof, objects, children


def family_archive_rollback(witness, item, observer, temporary, archive):
    need(witness is not None, "missing iPhone archive acquisition barrier")
    proof, measured, children = witness
    need(frame(proof) == frame(archive), "iPhone archive proof differs from witnessed acquisition")
    reserved = observer.reservation["temp"]
    parent = validate_fd(temporary, reserved["path"], True)
    need((parent.st_dev, parent.st_ino) == (reserved["device"], reserved["inode"]),
         "iPhone archive parent changed at rollback")
    removals = []
    for (parent, name, fd), original in zip(reversed(children), reversed(measured[1:])):
        current = observed_stat(os.fstat(fd))
        keys = ("device", "inode", "mode", "uid")
        need(all(current[key] == original["descriptor"][key] for key in keys),
             "held iPhone archive identity changed at rollback")
        if original["kind"] == "archive-file":
            need(current["links"] == 0 and current["length"] == original["descriptor"]["length"],
                 "owned iPhone archive file remains linked or changed")
        observer.measured(original["path"], "absent", removals, observer.deadline, parent=parent, name=name)
        removals[-1]["descriptor"] = current
    need(not os.listdir(temporary), "iPhone archive temporary residue after rollback")
    observer.journal.observe("family-archive-removed", {"objects": removals}, item["occurrence"])
    return {"acquisition": measured, "removal": removals}


def ordered_family_fixture(fixture, evidence, row, pid):
    fields(evidence, "family raw")
    need(evidence["family"] == row["family"], "ordered fixture family differs")
    owner = evidence["raw"]
    if row["raw"]:
        fields(owner, "suite directory device inode stored privateSettings")
        prefix = f"MoonportTests.settings.{pid}."
        need(type(owner["suite"]) is str and owner["suite"].startswith(prefix)
             and re.fullmatch(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}", owner["suite"][len(prefix):])
             and type(owner["directory"]) is str
             and Path(owner["directory"]).name == "md-snap-batraw-" + owner["suite"].removeprefix("MoonportTests.settings.")
             and all(type(owner[key]) is int and owner[key] > 0 for key in ("device", "inode"))
             and owner["stored"] is True and owner["privateSettings"] is True, "invalid Raw settings or owner identity")
    else:
        need(owner is None, "unexpected Raw settings owner")
    if row["storageSeed"] is not None:
        seed = row["storageSeed"]
        children = STORAGE_BARS if seed == "bars" else []
        need(frame(fixture) == frame({"storageSeeds": [seed, *children], "storageChildren": children,
                                      "storageParents": 1, "storageInteractions": 1, "storageBuilds": 1}),
             "Storage seed, build or owner order differs")
    elif row["phoneRoles"] is not None:
        fields(fixture, "phoneRoles phoneBuilds archive archiveRolledBack")
        imports = row["imports"]
        need(fixture["phoneRoles"] == row["phoneRoles"] and type(fixture["phoneBuilds"]) is int
             and fixture["phoneBuilds"] == 1 and fixture["archiveRolledBack"] is imports
             and (type(fixture["archive"]) is dict if imports else fixture["archive"] is None),
             "iPhone role order, build or archive rollback differs")
    else:
        need(fixture == {}, "unexpected ordered fixture evidence")


def record_ordered_raw_owner(owner, owners):
    need(all(owner["suite"] != prior["suite"] and owner["directory"] != prior["directory"] and
             (owner["device"], owner["inode"]) != (prior["device"], prior["inode"]) for prior in owners),
         "reused ordered Raw ownership")
    owners.append(owner)


def ordered_d2_expectation(item, row, plan_sha, pid):
    occurrence, state, theme = (item[key] for key in ("occurrence", "state", "theme"))
    need(state == row["state"] and theme in ("light", "dark") and state.endswith("-" + theme)
         and type(occurrence) is str and str(uuid.UUID(occurrence)) == occurrence
         and type(plan_sha) is str and re.fullmatch(r"[0-9a-f]{64}", plan_sha)
         and type(pid) is int and pid > 0, "invalid D2 reserved occurrence")
    input_fact = None
    if row["family"] == "process":
        card = {"content-processes-cpu-" + theme: "cpu", "content-processes-mem-" + theme: "memory"}.get(state)
        need(card is not None, "unknown D2 process input")
        input_fact = {"card": card, "mode": theme, "builds": 1, "sameModel": True}
    return {"occurrence": occurrence, "planSHA": plan_sha, "pid": pid, "name": "Moonport-D2-" + occurrence,
            "state": state, "input": input_fact}


def validate_ordered_d2(expected, d2, captures, png, ready):
    fields(d2, "worker parent")
    worker, parent = d2["worker"], d2["parent"]
    fields(worker, "version planSHA occurrence input reads")
    need(frame({key: worker[key] for key in ("version", "planSHA", "occurrence", "input")}) ==
         frame({"version": 1, "planSHA": expected["planSHA"], "occurrence": expected["occurrence"], "input": expected["input"]}),
         "D2 worker plan, occurrence or typed input differs")
    if expected["input"] is not None:
        need(ready["geometry"]["pixels"][0] == 1178, "D2 process width differs from the planned input")
    reads = worker["reads"]
    need(all(type(seq) is list and len(seq) == 2 for seq in (reads, parent, captures)),
         "D2 requires two complete capture observations")
    need(png["role"] == "png", "D2 published file is missing")
    ready_png = {key: value for key, value in png.items() if key != "role"}
    ready_png["path"] = "current/" + expected["state"] + ".png"
    need(frame(ready["files"][0]) == frame(ready_png), "D2 published PNG differs from worker file proof")
    stable = None
    for index, (claim, observation, pin) in enumerate(strict_zip(reads, parent, captures), 1):
        fields(claim, "index before selectedID after path length sha256")
        fields(observation, "index before after path")
        fields(pin, "path device inode length sha256")
        selected = claim["selectedID"]
        need(type(selected) is int and selected > 0 and type(pin["path"]) is str and pin["path"].startswith("/")
             and all(type(pin[key]) is int and pin[key] > 0 for key in ("device", "inode", "length"))
             and type(pin["sha256"]) is str and re.fullmatch(r"[0-9a-f]{64}", pin["sha256"]),
             "invalid D2 capture binding")
        target = {"name": expected["name"], "pid": expected["pid"], "windowID": selected}
        need((stable is None or stable == target) and
             all(frame(side) == frame(target) for side in
                 (claim["before"], claim["after"], observation["before"], observation["after"])),
             "D2 parent and worker server observations disagree")
        need(frame({"index": claim["index"], "path": claim["path"], "length": claim["length"], "sha256": claim["sha256"]})
             == frame({"index": index, "path": pin["path"], "length": pin["length"], "sha256": pin["sha256"]})
             and frame({"index": observation["index"], "path": observation["path"]}) ==
             frame({"index": index, "path": pin["path"]})
             and (pin["length"], pin["sha256"]) == (png["length"], png["sha256"]),
             "D2 selected capture differs from held original or published PNG")
        stable = target
    need(captures[0]["path"] != captures[1]["path"], "D2 capture source path reused")


def validate_ordered_d2_paths(reservation, segment, captures):
    path_rows = [row for row in segment if row["action"] in ("capture-destination", "capture-read", "capture-remove")]
    need(len(path_rows) == 6 and type(captures) is list and len(captures) == 2, "missing D2 capture receipt segment")
    for offset, pin in strict_zip((0, 3), captures):
        group = path_rows[offset:offset + 3]
        capture_group(group, reservation)
        actual = group[1]["actual"]
        need(frame({key: pin[key] for key in ("path", "device", "inode", "length")}) ==
             frame({key: actual[key] for key in ("path", "device", "inode", "length")}),
             "D2 capture pin does not match the witnessed read and removal")


def family_ready(data, item, output, observer, proc, row, last):
    fields(data, "assignment fixture geometry bindings counts files sample retirementTurns ordered")
    state, ordinal = item["state"], item["ordinal"]
    need(data["assignment"] == dict.fromkeys(("admitted", "entered", "prepared", "placed", "written", "restored"), state),
         "family actual assignment differs")
    geometry = data["geometry"]
    fields(geometry, "scale pixels")
    need(type(geometry["scale"]) is int and geometry["scale"] == 2 and type(geometry["pixels"]) is list
         and len(geometry["pixels"]) == 2 and all(type(v) is int and v > 0 for v in geometry["pixels"]),
         "family verified final geometry is invalid")
    counts = data["counts"]
    fields(counts, "bodies retiredBodies survivors pools callbacks")
    need(type(counts["bodies"]) is int and counts["bodies"] > 0 and
         frame({k: v for k, v in counts.items() if k != "bodies"}) ==
         frame({"retiredBodies": 0, "survivors": 0, "pools": 2, "callbacks": 1})
         and type(data["retirementTurns"]) is int and data["retirementTurns"] == (3 if ordinal == last else 0),
         "family cleanup or retirement is unproved")
    sample = data["sample"]
    fields(sample, "source pid ordinal status bytes errno")
    need(frame({k: v for k, v in sample.items() if k != "bytes"}) == frame({
        "source": "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint", "pid": proc.pid, "ordinal": ordinal,
        "status": 0, "errno": None}) and type(sample["bytes"]) is int and sample["bytes"] > 0,
        "invalid family footprint")
    ordered_family_fixture(data["fixture"], data["ordered"], row, proc.pid)
    chain = [output.parents[i] for i in (3, 2, 1, 0)] + [output, output / "current"]
    bindings = [directory_fact(path, private=True) for path in chain]
    need(data["bindings"] == bindings and bindings[0] == observer.reservation["out"],
         "family output chain differs")
    objects = []
    for path, binding in zip(chain, bindings):
        fd = observer.stack.enter_context(directory(path))
        info = observer.measured(str(path), "directory", objects, observer.deadline, fd)
        need((info.st_dev, info.st_ino) == (binding["device"], binding["inode"]), "family output binding changed")
    observer.journal.observe("family-directory-observation", {"objects": objects}, item["occurrence"])
    need(type(data["files"]) is list and len(data["files"]) == 3, "missing original family file proofs")
    return bindings


def family_protocol(journal, config, reservation, proc, parent, deadline, path_receipts, stages, observer, diagnostic,
                    temporary, stack):
    raw, plan = family_plan(journal.root, reservation, config)
    transport = Transport(journal, parent, deadline, observer, plan)
    digest = sha(raw)
    transport.send(raw)
    group, catalog_rows, catalog_sha = ordered_group(config)
    authority = {"planSHA": digest, "catalogSHA": catalog_sha, "theme": group["theme"], "states": group["states"]}
    transport.send(frame(authority))
    count = len(plan["items"])
    terminal = None
    ready_count = 2
    sequence = 0
    observer.capture_digests = {}
    captures = set()
    raw_owners = []
    archive = None
    prefix = diagnostic["prefix"]
    while (event := transport.next()) is not None:
        sequence += 1
        expected = event_identity(plan, digest, proc.pid, sequence)
        kind = event.get("event")
        need(terminal is None, "late family frame after terminal")
        if sequence == 1:
            match_event(event, dict(expected, event="body", item=None, data={}))
            observer.body = True
            continue
        detail = event["data"]
        if kind == "terminal":
            match_event(event, dict(expected, item=None))
            fields(detail, "result first secondary")
            if detail["result"] == "complete":
                need(diagnostic["active"] is None and len(prefix) == count and detail["first"] is None
                     and detail["secondary"] == [], "forged complete family terminal")
            else:
                need(detail["result"] == "stopped" and type(detail["secondary"]) is list, "invalid family stop terminal")
                for cause in [detail["first"], *detail["secondary"]]:
                    fields(cause, "phase reason")
                    need(all(type(v) is str and v for v in cause.values()), "empty family stop cause")
            terminal = observer.terminal = detail
            continue
        need(len(prefix) < count, "extra family occurrence after ordered prefix")
        item = dict(plan["items"][len(prefix)], theme=plan["theme"], prefix=list(prefix))
        row = catalog_rows[len(prefix)]
        imports = row["imports"]
        raw_expected = row["raw"]
        match_event(event, dict(expected, item=item))
        occurrence, state = item["occurrence"], item["state"]
        output = Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / occurrence
        current = receipts(journal, reservation, proc.pid, path_receipts)
        need(len(current) == observer.index, "unobserved family path work")
        if kind == "start":
            need(not detail and diagnostic["active"] is None and len(current) == ready_count
                 and not os.path.lexists(output), "duplicate family start or existing occurrence")
            validation(current[0], "validate-home", reservation, plan["out"])
            validation(current[1], "validate-temp", reservation, plan["out"])
            diagnostic["active"] = dict(item)
            d2_expected = ordered_d2_expectation(item, row, digest, proc.pid)
            observer.begin(occurrence, raw_expected, d2_expected)
            observer.family_import = imports
            archive = observer.family_archive = None
            reply = "begin"
        elif kind == "archive":
            need(imports and observer.active == occurrence and archive is None
                 and not observer.path_failure and not observer.children and len(current) == ready_count + 1
                 and observer.actions == ["capture-destination", "capture-read", "capture-remove"] * 2 + ["validate-home"],
                 "duplicate, reordered or unexpected iPhone archive acquisition barrier")
            validation(current[-1], "validate-home", reservation, reservation["out"]["path"])
            need(not transport.pending and not select.select([parent], [], [], 0)[0],
                 "premature family frame before archive witness")
            observer.permission()
            archive = family_archive(detail, item, output, observer, temporary, stack)
            diagnostic["active"]["archiveWitness"] = {"acquisition": archive[1]}
            reply = "archive-observed"
        elif kind == "ready":
            need(observer.active == occurrence and not observer.actions and not observer.path_failure and not observer.children,
                 "family ready before cleanup or before start")
            if imports:
                need(archive is not None, "missing iPhone archive acquisition barrier")
            d2_expected = observer.d2_expectation
            if d2_expected is not None:
                need(type(detail) is dict and "d2" in detail, "missing D2 ordered worker evidence")
                detail = dict(detail)
                d2 = {"worker": detail.pop("d2"), "parent": observer.d2_reads}
            bindings = family_ready(detail, item, output, observer, proc, row, count)
            segment = current[ready_count:]
            owner = detail["ordered"]["raw"]
            paths = worker_receipts(segment, reservation, output, state, owner, raw_expected)
            need(len(paths) == 2 and not captures.intersection(paths) and len(set(paths)) == 2, "reused family capture")
            captures.update(paths)
            if imports:
                diagnostic["active"]["archiveWitness"] = family_archive_rollback(
                    archive, item, observer, temporary, detail["fixture"]["archive"])
            facts = rendered(journal, output, state, occurrence, detail["files"], family_pixels=detail["geometry"]["pixels"])
            transient = [observer.capture_digests[r["actual"]["path"]] for r in segment if r["action"] == "capture-read"]
            need(len(transient) == 2 and all((p["length"], p["sha256"]) ==
                 (facts[0]["length"], facts[0]["sha256"]) for p in transient), "family capture bytes differ from original")
            if d2_expected is not None:
                validate_ordered_d2_paths(reservation, segment, transient)
                validate_ordered_d2(d2_expected, d2, transient, facts[0], detail)
                diagnostic["active"]["d2"] = d2
            if owner is not None:
                record_ordered_raw_owner(owner, raw_owners)
            diagnostic["active"].update(ready=detail, captures=transient, output=str(output))
            reply = "observed"
        else:
            raise Invalid("unexpected family event " + str(kind))
        need(not transport.pending and not select.select([parent], [], [], 0)[0], "premature family frame before barrier")
        observer.permission()
        check_interruption()
        remaining(deadline)
        transport.send(frame({"reply": reply, "seq": sequence, "planSHA": digest, "pid": proc.pid,
                              "generation": plan["generation"], "occurrence": occurrence}), occurrence)
        if reply == "archive-observed":
            observer.family_archive = archive
        if reply == "observed":
            prefix.append(occurrence)
            stages.append((output, state, occurrence, facts, {"setup": {"directories": bindings}}, detail["sample"]))
            diagnostic["actual"].append(diagnostic["active"])
            diagnostic["active"] = observer.active = None
            ready_count = len(current)
    return terminal, ready_count


def guard_log(path, config):
    raw = read(path, empty=False).decode("utf-8", "strict")
    need(re.search(r"^(?:display=[1-9][0-9]* )?scale=2\.0 awake=true console=true logged_in=true locked=false permission=true$",
                   raw, re.M) and "guard_exit=0 kind=child\n" in raw
         and config["guard"]["day"] + "\n" in raw
         and any(source in raw for source in ("Now drawing from 'AC Power'", "Now drawing from 'Battery Power'")),
         "unverified immediate preflight, display state or power")
    return raw


def check_reservation(reservation, stack, expect_empty=False):
    held = {}
    for role in ("home", "temp", "out"):
        fact = reservation[role]
        fd = stack.enter_context(directory(fact["path"]))
        st = os.fstat(fd)
        need(frame({"path": fact["path"], "device": st.st_dev, "inode": st.st_ino}) == frame(fact) and
             stat.S_IMODE(st.st_mode) == 0o700 and st.st_uid == os.geteuid(), "changed reserved " + role)
        if expect_empty:
            need(not os.listdir(fd), "used reserved " + role)
        held[role] = fd
    return held


def passed_paths(passed, sources, paths, worker_socket):
    prefix = (READ_FD, WRITE_FD, PATH_FD)
    need(passed[:3] == prefix and len(set(passed)) == len(passed) and
         passed[3:] == ((worker_socket.fileno(),) if worker_socket else ()) and min(passed) > 2,
         "invalid helper descriptor mapping")
    for fd, source, path, flags in zip(prefix[:2], sources[:2], paths,
                                       (os.O_RDONLY, os.O_WRONLY | os.O_APPEND)):
        info = validate_fd(fd, path, False)
        need(info == os.fstat(source) and fcntl.fcntl(fd, fcntl.F_GETFL) & (os.O_ACCMODE | os.O_APPEND) == flags,
             "invalid helper file descriptor access or provenance")
    for fd in passed[2:]:
        with socket.socket(fileno=os.dup(fd)) as endpoint:
            need(endpoint.family == socket.AF_UNIX and endpoint.getsockopt(socket.SOL_SOCKET, socket.SO_TYPE) == socket.SOCK_STREAM,
                 "invalid helper socket descriptor type")
            endpoint.getpeername()
    need(os.fstat(PATH_FD) == os.fstat(sources[2]), "invalid helper path socket descriptor provenance")


def verify_family_exit(config, reservation, raw, log, terminal, used, path_rows, observer, stages, diagnostic):
    helper_log = read(log)
    complete = terminal["result"] == "complete"
    if complete:
        need(raw == 0 and len(path_rows) == used == observer.index and not observer.children
             and not diagnostic["cleanupLog"], "family helper exit or cleanup evidence differs")
        worker_log(helper_log, stages, config["envLines"])
    else:
        need(0 < raw != 69 and observer.index == len(path_rows) and not observer.children,
             "family worker EOF, exit or stop disagrees with terminal")
        events = [line for line in lines(helper_log) if line.startswith(("◇ ", "✘ ", "✔ ", *SKIPS))]
        head = ["◇ Test run started.", "◇ Suite SerialTests started.", f"◇ Test {TEST} started."]
        tail = [f"✘ Test {TEST}", "✘ Suite SerialTests", "✘ Test run with 1 test in 1 suite"]
        need(len(events) >= 7 and events[:3] == head
             and all(line.startswith(f"✘ Test {TEST} recorded an issue at ") for line in events[3:-3])
             and all(re.fullmatch(re.escape(label) + r" failed after " + DURATION +
                     r" seconds with [1-9][0-9]* issues?\.", line) for label, line in zip(tail, events[-3:]))
             and terminal["first"]["reason"] in helper_log.decode("utf-8", "strict"),
             "family stopped helper log disagrees with terminal")
    if stages:
        occupied = {stage[0].name for stage in stages}
        active = diagnostic["active"]
        actual = set(os.listdir(stages[0][0].parent))
        need(occupied <= actual <= occupied | ({active["occurrence"]} if active and not complete else set()),
             "unexpected family attempt membership")
    need(not os.listdir(reservation["temp"]["path"]), "family temporary residue")


def close_family(journal, config, reservation, raw, log, terminal, used, path_rows, observer,
                 stages, stages_closed, diagnostic, deadline, authority, *, allow_pairs):
    verify_family_exit(config, reservation, raw, log, terminal, used, path_rows, observer, stages, diagnostic)
    paired = False
    if allow_pairs and terminal["result"] == "complete":
        _, _, _, version, limit = _ordered_inputs(config)
        paired = version == 1 and limit == 12
    close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority, paired=paired)


def verify_family_originals(journal, facts, phase_records):
    need([directory_fact(p["path"]) for p in phase_records["setup"]["directories"]] ==
         phase_records["setup"]["directories"], "replaced family directory chain before comparison")
    need([journal.binding(p["role"], journal.root / p["path"]) for p in facts] == facts,
         "replaced family original before comparison")


def occurrence_output(plan, item):
    return Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / item["occurrence"]


def comparison_reference(row, verdict):
    return {"status": 0, "row": row.decode().rstrip("\n").split("\t"), "verdict": verdict}


def record_family_comparison(journal, config, output, state, occurrence, facts, result, stages_closed):
    row, verdict = result_row(read(output / "results.tsv"),
                              state, "Tests/Snapshots/" + state + ".png" in config["references"])
    result["reference"] = comparison_reference(row, verdict)
    result["originals"] = facts
    journal.close(facts, occurrence)
    stages_closed.add(occurrence)


def close_family_pair(journal, config, pair, stages_closed, actual, deadline, authority):
    pending = {}
    try:
        for output, _, occurrence, facts, phase_records, _ in pair:
            check_interruption()
            verify_family_originals(journal, facts, phase_records)
            with owned_transition():
                check_interruption()
                pending[occurrence] = None
                start_comparison(journal, config, output, deadline, authority, occurrence, register=pending.__setitem__)
        for output, state, occurrence, facts, _, _ in pair:
            check_interruption()
            proc = pending[occurrence]
            code = reap(journal, proc, "comparator", deadline, occurrence)
            with owned_transition():
                del pending[occurrence]
                comparison_originals(journal, output, occurrence)
            check_interruption()
            facts.extend(comparison_result(journal, config, output, state, occurrence, proc, code))
            record_family_comparison(journal, config, output, state, occurrence, facts, actual[occurrence], stages_closed)
    finally:
        with owned_transition():
            primary = sys.exc_info()[1]
            cleanup_errors = []
            for output, _, occurrence, _, _, _ in pair:
                if occurrence not in pending:
                    continue
                proc = pending[occurrence]
                try:
                    if proc is not None and not getattr(proc, "engine_exit_attempted", False):
                        finish_owned(journal, proc, "comparator", occurrence, primary)
                    comparison_originals(journal, output, occurrence)
                except BaseException as exc:
                    cleanup_errors.append(str(exc))
            if cleanup_errors:
                raise Invalid(str(primary) + "; comparison cleanup: " + "; ".join(cleanup_errors)) from primary
    check_interruption()


def close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority, *, paired=False):
    actual = {item["occurrence"]: item for item in diagnostic["actual"]}
    if paired:
        # family_ready and rendered already bound these pixel dimensions to each original PNG.
        small = [math.prod(actual[stage[2]]["ready"]["geometry"]["pixels"]) <= 10_000_000 for stage in stages]
    index = 0
    while index < len(stages):
        if paired and index + 1 < len(stages) and small[index] and small[index + 1]:
            pair = stages[index:index + 2]
            close_family_pair(journal, config, pair, stages_closed, actual, deadline, authority)
            index += 2
            continue
        output, state, occurrence, facts, phase_records, _ = stages[index]
        verify_family_originals(journal, facts, phase_records)
        facts.extend(compare(journal, config, output, state, deadline, authority, occurrence))
        record_family_comparison(journal, config, output, state, occurrence, facts, actual[occurrence], stages_closed)
        index += 1
    for _, _, occurrence, facts, _, _ in stages:
        need([journal.binding(p["role"], journal.root / p["path"]) for p in facts] == facts,
             "changed family original after comparison " + occurrence)


def start_draw(journal, reservation, config, preflight, authority, log, receipt_path, deadline, stack, artifacts):
    root = journal.root
    reservation_path = receipt_path.with_name(reservation["launch"] + ".reservation.json")
    family_plan(root, reservation, config)
    need(frame(reservation) == read(reservation_path), "changed helper reservation input")
    held = check_reservation(reservation, stack, expect_empty=True)
    guard_log(preflight, config)
    journal.witness("guard", {"phase": "preflight", "reason": "recorded immediate preflight", "status": "0"})
    path = root / "guards" / (reservation["launch"] + ".log")
    write(path, read(preflight))
    artifacts.append(journal.artifact("guard.log", path))
    parent, child = socket.socketpair()
    stack.enter_context(parent)
    stack.enter_context(child)
    path_parent, path_child = socket.socketpair()
    stack.enter_context(path_parent)
    stack.enter_context(path_child)
    argv, env = reserved_argv(config["environment"], config, reservation, child.fileno())
    passed = (READ_FD, WRITE_FD, PATH_FD, child.fileno())
    observation = stack.enter_context(directory(journal.obs))
    receipt_input = os.open(receipt_path.name, os.O_RDONLY | NOFOLLOW, dir_fd=observation)
    stack.callback(os.close, receipt_input)
    validate_fd(receipt_input, receipt_path, False)
    with owned_transition(), contextlib.ExitStack() as copies:
        reservation_input = os.open(reservation_path.name, os.O_RDONLY | NOFOLLOW, dir_fd=observation)
        copies.callback(os.close, reservation_input)
        receipt_output = os.open(receipt_path.name, os.O_WRONLY | os.O_APPEND | NOFOLLOW, dir_fd=observation)
        copies.callback(os.close, receipt_output)
        sources = (reservation_input, receipt_output, path_child.fileno())
        for source, target in zip(sources, passed[:3]):
            descriptor_copy(source, target)
            copies.callback(os.close, target)
        passed_paths(passed, sources, (reservation_path, receipt_path), child)
        journal.observe("passed-descriptors", {"fds": list(passed)})
        proc = spawn(journal, config, "helper", argv, env, log, deadline, authority, passed,
                     worker_socket=child, paths=(sources, (reservation_path, receipt_path)))

        def close_helper():
            if not getattr(proc, "engine_exit_attempted", False):
                finish_owned(journal, proc, "helper", None, sys.exc_info()[1])

        stack.callback(close_helper)
        path_child.close()
        child.close()
    observer = PathObserver(journal, path_parent, receipt_input, receipt_path, reservation, held,
                            proc.pid, deadline, stack)
    return proc, parent, observer


def launch_draw(work, reservation, config, preflight, authority, family=False):
    need(family, "unsupported snapshot draw")
    journal = Journal(work, reservation["launch"])
    root = journal.root
    log = root / "swift-test.log"
    prefix = journal.obs / reservation["launch"]
    receipt_path = prefix.with_suffix(".receipts.jsonl")
    deadline = work["deadlineNS"] / 1_000_000_000
    error = None
    terminal = None
    raw = None
    stages = []
    artifacts = []
    stages_closed = set()
    diagnostic = {"prefix": [], "active": None, "actual": [], "cleanupLog": []}
    with contextlib.ExitStack() as stack:
        proc, parent, observer = start_draw(journal, reservation, config, preflight, authority, log,
                                            receipt_path, deadline, stack, artifacts)
        path_parent = observer.sock
        try:
            check_interruption()
            terminal, used = family_protocol(journal, config, reservation, proc, parent, deadline, receipt_path,
                                             stages, observer, diagnostic, observer.held["temp"], stack)
            if terminal is None and not observer.closed:
                ready, _, _ = select.select([path_parent], [], [], 0)
                if ready and path_parent.recv(1, socket.MSG_PEEK) == b"":
                    observer.service()
                if not observer.closed:
                    raise Invalid("worker EOF without a terminal while path observer remains connected")
            observer.wait()
            raw = reap(journal, proc, "helper", deadline)
        except (Invalid, OSError, ValueError, KeyError, IndexError, TypeError, Cancelled, subprocess.TimeoutExpired) as exc:
            error = str(exc)
            terminal = observer.terminal
            journal.observe("collection-error", {"reason": error})
            for endpoint in (parent, path_parent):
                with contextlib.suppress(OSError):
                    endpoint.shutdown(socket.SHUT_RDWR)
            if isinstance(exc, subprocess.TimeoutExpired) or error == "path observer or worker channel timed out":
                error = "helper timed out"
            try:
                finish_owned(journal, proc, "helper", None, exc)
            except Invalid as cleanup:
                error = str(cleanup)
            raw = proc.returncode
        if error is None and terminal is None:
            error = "worker EOF without a terminal"
            journal.observe("collection-error", {"reason": error})
        cleanup_errors = []
        try:
            artifacts.append(journal.artifact("swift-test.log", log))
            diagnostic["cleanupLog"] = [line for line in lines(read(log)) if line.startswith(
                ("IPHONE-CLEANUP ", "SNAPSHOT-CLEANUP ", "BATTERY-CLEANUP "))]
        except (Invalid, OSError, ValueError) as exc:
            cleanup_errors.append(str(exc))
            journal.observe("collection-error", {"reason": str(exc)})
        try:
            path_rows = receipts(journal, reservation, proc.pid, receipt_path)
            journal.observe("path-receipts", {"records": path_rows, "file": digest_fact(receipt_path, empty=True)})
            if error is None:
                close_family(journal, config, reservation, raw, log, terminal, used, path_rows, observer,
                             stages, stages_closed, diagnostic, deadline, authority,
                             allow_pairs=not cleanup_errors)
            elif stages and not cleanup_errors:
                close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority)
        except (Invalid, OSError, ValueError, Cancelled, subprocess.SubprocessError) as exc:
            cleanup_errors.append(str(exc))
            journal.observe("collection-error", {"reason": str(exc)})
        for _, _, occurrence, facts, _, _ in stages:
            if occurrence not in stages_closed:
                try:
                    journal.close(facts, occurrence)
                except (Invalid, OSError, ValueError) as exc:
                    cleanup_errors.append(str(exc))
                    journal.observe("collection-error", {"reason": str(exc)})
        try:
            journal.close(artifacts)
        except (Invalid, OSError, ValueError) as exc:
            cleanup_errors.append(str(exc))
            journal.observe("collection-error", {"reason": str(exc)})
        return {"pid": proc.pid, "helperExit": raw, "terminal": terminal, "diagnostic": diagnostic,
                "errors": ([error] if error else []) + cleanup_errors}


SELECTION_ORDER = ("listing", "select", "no-opt-in", "wrong-candidate", "nonmatch", "throw")


def selection_plan(work, config, case):
    if case == "listing":
        return None
    test_id = config["fullID"]
    if case == "nonmatch":
        test_id = test_id.replace(TEST, "liveCanaryIsolatedWorkerWV2DoesNotExist()")
        escaped = config["selector"].replace(r"liveCanaryIsolatedWorker\(\)", r"liveCanaryIsolatedWorkerWV2DoesNotExist\(\)")
    else:
        escaped = selector(test_id)
    return {"version": 1, "run": work["run"], "context": work["context"], "request": "throw-v1" if case == "throw" else "select-v1",
            "selector": escaped, "launch": work["launch"], "slot": 1, "generation": work["generation"],
            "attempt": 1, "theme": "dark", "batch": 1, "home": work["home"], "out": work["root"] + "/worker",
            "items": work["items"], "controls": []}


def check_selection_frames(case, channel, raw_plan, pid):
    frames = [parse(base64.b64decode(row["bytes"], validate=True)) for row in channel if row["direction"] == "from-worker"]
    if case not in ("select", "throw"):
        need(not frames, "disabled or unmatched selection produced a body")
        return
    need(len(frames) == 2, "selection did not emit one body and one terminal")
    plan = parse(raw_plan)
    digest = sha(raw_plan)
    sent = [base64.b64decode(row["bytes"], validate=True) for row in channel if row["direction"] == "to-worker"]
    need(sent == [raw_plan, frame({"planSHA": digest})], "wrong selection authority frames")
    match_event(frames[0], dict(event_identity(plan, digest, pid, 1), event="body", item=None, data={}))
    terminal = {"result": "selected", "first": None, "secondary": []}
    if case == "throw":
        terminal.update(result="stopped", first={"phase": "body", "reason": THROW})
    match_event(frames[1], dict(event_identity(plan, digest, pid, 2), event="terminal", item=None, data=terminal))
    need([row["direction"] for row in channel] == ["to-worker", "to-worker", "from-worker", "from-worker"],
         "unordered selection channel")


def launch_selection(work, case, config, preflight, authority):
    guard_log(preflight, config)
    root = Path(work["root"])
    plan = selection_plan(work, config, case)
    path = root / "plan.json"
    if plan is not None:
        raw_plan = frame(plan)
        need(read(path) == raw_plan, "changed selection plan")
    else:
        raw_plan = None
    deadline = work["deadlineNS"] / 1_000_000_000
    env = dict(config["environment"], CFFIXED_USER_HOME=work["home"], HOME=work["home"], TMPDIR=work["temp"] + "/",
               MACDASH_LIVE="0" if case == "listing" else "1",
               MACDASH_SNAPSHOT_READINESS="wrong-candidate" if case == "wrong-candidate" else "candidate")
    argv = helper_vector(config["bundle"], plan["selector"] if plan else None, worker=True, listing=case == "listing")
    channel = root / "channel.jsonl"
    write(channel, b"")
    with contextlib.ExitStack() as stack:
        child = None
        for name in ("home", "temp"):
            fd = stack.enter_context(directory(work[name]))
            need(not os.listdir(fd), "used selection reservation")
        if plan is not None:
            parent, child = socket.socketpair()
            stack.enter_context(parent)
            stack.enter_context(child)
            env["MACDASH_WORKER_FD"] = str(child.fileno())
            env["MACDASH_BATTERY_WORKER"] = plan["request"]
            if case == "no-opt-in":
                del env["MACDASH_BATTERY_WORKER"]
            pass_fds = (child.fileno(),)
        else:
            pass_fds = ()
        before = {"argv": argv, "cwd": config["cwd"], "executable": config["helper"], "environment": env,
                  "helperSHA": config["pins"][config["helper"]]["sha256"], "bundleSHA": config["bundleSHA"],
                  "passFDs": list(pass_fds)}
        need(digest_fact(config["helper"]) == config["pins"][config["helper"]] and
             digest_fact(config["bundle"]) == config["pins"][config["bundle"]],
             "changed selection helper or bundle")
        log = root / "swift-test.log"
        proc = None
        try:
            write(root / "exec.json", frame(before))
            with owned_transition(), log.open("xb", buffering=0) as handle:
                authority.authorize("helper", config["cwd"], config["helper"], argv, env, pass_fds, worker_socket=child)
                proc = subprocess.Popen(argv, executable=config["helper"], cwd=config["cwd"], env=env, pass_fds=pass_fds,
                                        stdin=subprocess.DEVNULL, stdout=handle, stderr=subprocess.STDOUT, start_new_session=True)
                write(root / "spawn.json", frame({"pid": proc.pid}))
            check_interruption()
            if plan is not None:
                child.close()
                for data in (raw_plan, frame({"planSHA": sha(raw_plan)})):
                    parent.settimeout(remaining(deadline))
                    try:
                        parent.sendall(data)
                    except BrokenPipeError:
                        need(case not in ("select", "throw"), "selected helper closed before authority")
                        append(channel, {"direction": "send-EPIPE", "bytes": base64.b64encode(data).decode()})
                        break
                    append(channel, {"direction": "to-worker", "bytes": base64.b64encode(data).decode()})
                pending = b""
                while True:
                    parent.settimeout(remaining(deadline))
                    fragment = parent.recv(4096)
                    if not fragment:
                        if pending:
                            append(channel, {"direction": "receive-partial", "bytes": base64.b64encode(pending).decode()})
                        need(not pending, "partial selection frame")
                        break
                    pending += fragment
                    while b"\n" in pending:
                        record, pending = pending.split(b"\n", 1)
                        append(channel, {"direction": "from-worker", "bytes": base64.b64encode(record + b"\n").decode()})
                exit_code = finish_group(proc, deadline)
            else:
                exit_code = finish_group(proc, deadline)
        finally:
            if proc is not None:
                try:
                    with owned_transition():
                        stop_group(proc)
                finally:
                    with owned_transition():
                        if proc.returncode is not None:
                            write(root / "exit.json", frame({"pid": proc.pid, "helperExit": proc.returncode}))
        check_selection_frames(case, rows(channel), raw_plan, proc.pid)
        selection_log(case, read(log), exit_code)
        need(not (root / "worker").exists() and all(not os.listdir(work[n]) for n in ("home", "temp")),
             "selection attempted draw or left artifacts")
        return {"pid": proc.pid, "helperExit": exit_code, "errors": []}
