"""Collect original snapshot and process evidence for one reserved launch at a time."""

import base64
import contextlib
from contextvars import ContextVar
import ctypes
import errno
import fcntl
import hashlib
import importlib.util
from itertools import zip_longest
import json
import math
import os
from pathlib import Path
import plistlib
import re
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import time
from typing import NamedTuple, Optional
import uuid
import zlib


class DrawPair(NamedTuple):
    follower: int
    leader_barrier: int
    follower_limit: int
    leader_lead: Optional[int] = None


NORMAL = "content-battery-normal-dark"
RAW = "content-battery-raw-dark"
STATES = (RAW, NORMAL, RAW)
CONTROLS = ((NORMAL, "A"), (NORMAL, "B"), (RAW, "A"), (RAW, "B"))
FAMILY_INTENT = "family-diagnostic"
FAMILY_REQUEST = "families-v1"
ORDERED_FAMILY_MARKER = "families-ordered-v1"
PARALLEL_DRAWING = "first-two-v1"
THEME_PAIRS = "theme-pairs-v1"
PROTECTED_BATCH = "adjacent-two-v1"
PROTECTED_ROOT_NAMES = {".build", "Package.swift", "Sources", "Tests", "tools"}
VOLUME_METADATA = {".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100"}
DRAW_HELPER_SIZE = 53_728
DRAW_HELPER_SHA = "a98f990b9bec14ec78ddb599f7250785f3e2f7fd8a79f908a03302d6d93b9be7"
DRAW_PAIRS = {
    PARALLEL_DRAWING: {1: DrawPair(2, 8, 3), 4: DrawPair(5, 8, 3)},
    THEME_PAIRS: {1: DrawPair(4, 4, 7, 3), 2: DrawPair(5, 7, 6, 6)},
}
GROUP_TEARDOWN_SECONDS = 4.8
# A guard or an in-flight stat can need teardown before the drawing helpers.
PAIRED_TEARDOWN_SECONDS = 3 * GROUP_TEARDOWN_SECONDS
FAMILY_STATES = ("content-storage-bars-dark", "content-iphone-import-dark", "content-storage-bars-dark")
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
SCRIPT = Path(__file__).with_name("snapshot_engine.py")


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


def ordered_schedule(raw, catalog, indexed, digest):
    return ordered_schedule_version(raw, catalog, indexed, digest)[0]


def ordered_schedule_version(raw, catalog, indexed, digest):
    schedule = parse(raw)
    fields(schedule, "version catalogSHA groups")
    version, groups = schedule["version"], schedule["groups"]
    need(type(version) is int and version in (1, 2) and schedule["catalogSHA"] == digest
         and type(groups) is list and groups, "ordered schedule is empty or differs from catalog")
    seen = set()
    for group in groups:
        fields(group, "theme states")
        theme, states = group["theme"], group["states"]
        need(theme in ("dark", "light") and type(states) is list and 1 <= len(states) <= catalog["limit"]
             and all(type(state) is str and indexed.get(state.encode(), (None,))[0] == theme for state in states),
             "ordered group theme, size or state is invalid")
        if version == 2:
            need(len(states) == 1 and states[0] not in seen, "independent groups require distinct singleton states")
            seen.add(states[0])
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
    if "parallelDrawing" in config:
        need(type(config["parallelDrawing"]) is str and config["parallelDrawing"] in DRAW_PAIRS and config["version"] == 2
             and config["offline"] is False and config.get("familyDiagnostic") is True
             and config["selection"] == {"mode": "fresh", "proof": None}
             and (first, count, len(groups), version, catalog["limit"]) == (1, 6, 6, 1, 12)
             and schedule_pin["sha256"] == "07d217633dbf8eb8a05c8c3be36d1435f4a1aa50fc122a26c00c0288d5fa9922"
             and catalog_pin["sha256"] == "3dddd91380589d386288181654a46e9945d01b0a4173f7b8556c972a11c0e49b"
             and config["bundleSHA"] == "50f3723e260ed671bd54d085c45615dadf9684a7bf52070949ea23860f79d67c",
             "parallel draws require the approved full 50-state calibration")
    if "protectedComparison" in config:
        protected_field(config)
        need([len(group["states"]) for group in groups] == [10, 12, 3, 10, 12, 3]
             and [group["theme"] for group in groups] == ["dark"] * 3 + ["light"] * 3
             and len({state for group in groups for state in group["states"]}) == 50,
             "protected comparison requires the six original groups and 50 unique states")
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


def protected_field(config):
    field = config["protectedComparison"]
    fields(field, "version proof batch")
    need(type(config.get("version")) is int and config["version"] == 2
         and config.get("offline") is False and config.get("familyDiagnostic") is True
         and config.get("selection") == {"mode": "fresh", "proof": None}
         and config.get("parallelDrawing") == THEME_PAIRS and "ordered" in config
         and type(config.get("drawHelperRoot")) is str,
         "protected comparison outside approved live theme pairs")
    need(type(field["version"]) is int and field["version"] == 1 and field["batch"] == PROTECTED_BATCH
         and type(field["proof"]) is str, "unsupported protected comparison field")
    components(field["proof"])
    proof = Path(field["proof"])
    root = proof.parent
    need(str(root).startswith("/private/tmp/") and proof.name == "protected.json"
         and config["cwd"] == str(root / "candidate") and field["proof"] in config["pins"],
         "protected proof, candidate or pin outside its canonical slot")
    outside = [config[key] for key in ("helper", "comparator", "check", "python", "drawHelperRoot")]
    outside.extend(config["inventories"].values())
    outside.extend(config["ordered"][key] for key in ("catalog", "schedule"))
    outside.extend((config["sharedHome"]["path"], config["guard"]["cwd"], config["guard"]["preflight"]))
    outside.extend(arg for command in ("lock", "power", "locked", "watchdog") for arg in config["guard"][command][::2])
    if "inputPath" in config:
        outside.extend((config["inputPath"], config["approval"]["path"]))
    need(all(not Path(path).is_relative_to(config["cwd"]) for path in outside), "mutable input under protected candidate")
    return proof


class DarwinStatFS(ctypes.Structure):
    # The 64-bit inode ABI in Darwin's sys/mount.h.
    _fields_ = [("block_size", ctypes.c_uint32), ("io_size", ctypes.c_int32),
                ("counts", ctypes.c_uint64 * 5), ("fsid", ctypes.c_int32 * 2),
                ("owner", ctypes.c_uint32), ("type", ctypes.c_uint32), ("flags", ctypes.c_uint32),
                ("subtype", ctypes.c_uint32), ("filesystem", ctypes.c_char * 16),
                ("target", ctypes.c_char * 1024), ("source", ctypes.c_char * 1024),
                ("reserved", ctypes.c_uint32 * 8)]


_mount_syscall = None


def mount_binding(fd):
    global _mount_syscall
    need(sys.platform == "darwin", "protected comparison requires Darwin")
    if _mount_syscall is None:
        library = ctypes.CDLL(None, use_errno=True)
        selector = "fstatfs$INODE64" if os.uname().machine == "x86_64" else "fstatfs"
        _mount_syscall = getattr(library, selector)
        _mount_syscall.argtypes = (ctypes.c_int, ctypes.POINTER(DarwinStatFS))
        _mount_syscall.restype = ctypes.c_int
    info = DarwinStatFS()
    if _mount_syscall(fd, ctypes.byref(info)) != 0:
        error = ctypes.get_errno()
        raise OSError(error, "descriptor filesystem check failed")
    return {"source": os.fsdecode(info.source), "target": os.fsdecode(info.target),
            "type": os.fsdecode(info.filesystem), "fsid": list(info.fsid),
            "readOnly": bool(info.flags & 1)}


def protected_stat(path, info):
    return {"path": str(path), "device": info.st_dev, "inode": info.st_ino,
            "type": stat.S_IFMT(info.st_mode), "links": info.st_nlink, "length": info.st_size,
            "uid": info.st_uid, "gid": info.st_gid, "mode": stat.S_IMODE(info.st_mode),
            "flags": info.st_flags, "mtimeNS": info.st_mtime_ns, "ctimeNS": info.st_ctime_ns}


def protected_identity(fd, path, is_directory):
    return protected_stat(path, validate_fd(fd, path, is_directory))


def streamed_sha(fd, length):
    digest = hashlib.sha256()
    offset = 0
    while offset < length:
        block = os.pread(fd, min(length - offset, 256 * 1024), offset)
        need(block, "short protected file read")
        digest.update(block)
        offset += len(block)
    need(not os.pread(fd, 1, offset), "protected file grew during read")
    return digest.hexdigest()


@contextlib.contextmanager
def opened_member(parent, path, *, is_directory=False):
    flags = os.O_RDONLY | NOFOLLOW | (os.O_DIRECTORY if is_directory else os.O_NONBLOCK)
    with contextlib.ExitStack() as stack:
        with owned_transition():
            fd = os.open(path.name, flags, dir_fd=parent)
            stack.callback(os.close, fd)
        before = protected_identity(fd, path, is_directory)
        yield fd, before
        need(protected_identity(fd, path, is_directory) == before, "changed opened member " + str(path))


def ordered_names(names):
    return sorted(names, key=str.encode)


def protected_tree(fd, root, *, mount=None, expected=None, hash_files=True):
    # First and last snapshots of each directory bracket all of its child observations.
    entries, metadata, seen = {}, {}, set()
    root_fact = protected_identity(fd, root, True)
    device = root_fact["device"]
    filesystem = mount if mount is not None else mount_binding(fd)
    if mount is not None:
        need(mount["readOnly"] is True and mount["target"] == str(root), "unproved protected mount")

    def walk(current, path, relative):
        before = protected_identity(current, path, True)
        need(before["device"] == device and mount_binding(current) == filesystem, "foreign protected directory")
        names = ordered_names(os.listdir(current))
        children = names
        if not relative:
            extras = set(names) - PROTECTED_ROOT_NAMES - {"Package.resolved"}
            need(PROTECTED_ROOT_NAMES <= set(names) and extras <= (VOLUME_METADATA if mount else set()),
                 "unexpected protected root membership")
            children = [name for name in names if name not in extras]
            for name in extras:
                member = path / name
                fact = protected_stat(member, os.stat(name, dir_fd=current, follow_symlinks=False))
                identity = (fact["device"], fact["inode"])
                need(fact["device"] == device and fact["type"] == stat.S_IFDIR and identity not in seen,
                     "foreign or aliased volume metadata")
                seen.add(identity)
                metadata[name] = fact
        entries[relative] = dict(before, children=children)
        for name in children:
            need(name not in ("", ".", "..") and not any(c in name for c in "/\r\n\t\0"),
                 "invalid protected tree name")
            member = path / name
            key = name if not relative else relative + "/" + name
            observed = protected_stat(member, os.stat(name, dir_fd=current, follow_symlinks=False))
            if not relative:
                kind = stat.S_IFREG if name in ("Package.swift", "Package.resolved") else stat.S_IFDIR
                need(observed["type"] == kind, "unexpected protected root entry type")
            identity = (observed["device"], observed["inode"])
            need(observed["device"] == device and identity not in seen, "foreign or aliased protected member")
            seen.add(identity)
            if observed["type"] == stat.S_IFDIR:
                with opened_member(current, member, is_directory=True) as (child, opened):
                    need(opened == observed, "protected directory replaced before open")
                    walk(child, member, key)
            else:
                need(observed["type"] == stat.S_IFREG and observed["links"] == 1,
                     "unexpected protected file type or links")
                if hash_files:
                    with opened_member(current, member) as (child, opened):
                        need(opened == observed and mount_binding(child) == filesystem,
                             "foreign or replaced protected file")
                        digest = streamed_sha(child, observed["length"])
                else:
                    approved = expected.get(key)
                    need(type(approved) is dict and "sha256" in approved, "protected member absent from proof")
                    digest = approved["sha256"]
                    need(type(digest) is str and re.fullmatch(r"[0-9a-f]{64}", digest), "malformed protected member digest")
                entries[key] = dict(observed, sha256=digest)
            need(protected_stat(member, os.stat(name, dir_fd=current, follow_symlinks=False)) == observed,
                 "protected member replaced during traversal")
        need(ordered_names(os.listdir(current)) == names and protected_identity(current, path, True) == before
             and mount_binding(current) == filesystem, "protected directory changed during traversal")
        if not relative:
            for name, fact in metadata.items():
                need(protected_stat(path / name, os.stat(name, dir_fd=current, follow_symlinks=False)) == fact,
                     "volume metadata changed during traversal")

    seen.add((device, root_fact["inode"]))
    walk(fd, root, "")
    return entries, metadata


def private_protected_root(root):
    root = Path(root)
    components(root)
    need(str(root).startswith("/private/tmp/"), "protected root outside private scratch")
    with directory(root) as fd:
        info = os.fstat(fd)
        need(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700, "nonprivate protected root")
        return {"path": str(root), "device": info.st_dev, "inode": info.st_ino,
                "uid": info.st_uid, "mode": stat.S_IMODE(info.st_mode)}


def backing_fact(fd, path, *, full=False):
    result = protected_identity(fd, path, False)
    need(result["uid"] == os.geteuid() and result["mode"] == 0o400
         and result["flags"] & stat.UF_IMMUTABLE and result["length"] > 0, "image backing is unprotected")
    if full:
        result["sha256"] = streamed_sha(fd, result["length"])
        need(protected_identity(fd, path, False) == {k: v for k, v in result.items() if k != "sha256"},
             "changed protected backing during digest")
    return result


def protection_manifest(path, *, expected=None, digest=None):
    if expected is not None:
        fields(expected, "path device inode length sha256")
        need(expected["path"] == str(path) and all(type(expected[k]) is int and expected[k] > 0
                                                 for k in ("device", "inode", "length"))
             and type(expected["sha256"]) is str and re.fullmatch(r"[0-9a-f]{64}", expected["sha256"]),
             "malformed protected manifest pin")
    data, pin = file_fact(path, private_mode=0o600, expected_size=None if expected is None else expected["length"])
    need((expected is None or frame(pin) == frame(expected)) and (digest is None or pin["sha256"] == digest),
         "protected manifest pin differs from approval")
    manifest = parse(data)
    fields(manifest, "version root mountpoint backing attachment mount entries volumeMetadata")
    need(type(manifest["version"]) is int and manifest["version"] == 1 and data == frame(manifest)
         and frame(manifest["root"]) == frame(private_protected_root(path.parent)), "noncanonical proof or replaced scratch")
    entries = manifest["entries"]
    need(type(entries) is list and entries and all(type(row) is list and len(row) == 2
         and type(row[0]) is str and type(row[1]) is dict for row in entries),
         "malformed protected proof entries")
    names = [row[0] for row in entries]
    need(names[0] == "" and names == ordered_names(set(names)), "unordered or duplicate protected proof names")
    mountpoint = manifest["mountpoint"]
    backing = manifest["backing"]
    mount = manifest["mount"]
    fields(mountpoint, "path device inode")
    fields(mount, "source target type fsid readOnly")
    fields(manifest["attachment"], "image entities mounted")
    fields(backing, "path device inode type links length uid gid mode flags mtimeNS ctimeNS sha256")
    need(type(backing["sha256"]) is str and re.fullmatch(r"[0-9a-f]{64}", backing["sha256"]),
         "malformed backing digest")
    candidate = str(path.parent / "candidate")
    need(mountpoint["path"] == candidate and mount["target"] == candidate and mount["readOnly"] is True
         and mount["type"] == "hfs" and type(mount["fsid"]) is list and len(mount["fsid"]) == 2
         and all(type(value) is int for value in mount["fsid"])
         and type(mountpoint["device"]) is int and mountpoint["device"] == manifest["root"]["device"]
         and type(mountpoint["inode"]) is int and mountpoint["inode"] > 0
         and backing["path"] == str(path.parent / "candidate.dmg")
         and manifest["attachment"]["image"] == backing["path"]
         and manifest["attachment"]["mounted"] == mount["source"]
         and type(mount["source"]) is str and re.fullmatch(r"/dev/disk[0-9]+(?:s[0-9]+)*", mount["source"]),
         "protected manifest paths, device or attachment differ")
    entities = manifest["attachment"]["entities"]
    need(type(entities) is list and all(type(value) is str and re.fullmatch(r"/dev/disk[0-9]+(?:s[0-9]+)*", value)
                                       for value in entities)
         and entities == sorted(set(entities)) and mount["source"] in entities,
         "malformed protected attachment devices")
    need(len({value.split("s", 1)[0] for value in (device.removeprefix("/dev/disk") for device in entities)}) == 1,
         "protected attachment describes multiple device roots")
    return manifest, pin


_protected_holds = ContextVar("protected_holds", default=None)


def protected_hold(stack, proof, manifest):
    root = Path(manifest["mount"]["target"])
    image = Path(manifest["backing"]["path"])
    # F_DUPFD_CLOEXEC guarantees the reserved draw slots are available after acquisition.
    with owned_transition():
        with directory(root) as root_open, directory(image.parent) as parent:
            with opened_member(parent, image) as (image_open, _):
                root_fd = fcntl.fcntl(root_open, fcntl.F_DUPFD_CLOEXEC, PATH_FD + 1)
                stack.callback(os.close, root_fd)
                image_fd = fcntl.fcntl(image_open, fcntl.F_DUPFD_CLOEXEC, PATH_FD + 1)
                stack.callback(os.close, image_fd)
    token = _protected_holds.set((proof, root_fd, image_fd))
    stack.callback(_protected_holds.reset, token)
    return root_fd, image_fd


class ProtectedView:
    def __init__(self, manifest, root_fd, image_fd):
        self.manifest = manifest
        self.root = Path(manifest["mount"]["target"])
        self.image = Path(manifest["backing"]["path"])
        self.mount = manifest["mount"]
        self.entries = dict(manifest["entries"])
        self.root_fd = root_fd
        self.image_fd = image_fd

    def check_paths(self, *, full=False):
        need(private_protected_root(self.root.parent) == self.manifest["root"], "replaced protected scratch")
        root = {k: v for k, v in self.entries[""].items() if k != "children"}
        approved = self.manifest["backing"]
        if not full:
            approved = {k: v for k, v in approved.items() if k != "sha256"}
        with directory(self.root) as root_fd, directory(self.image.parent) as parent:
            with opened_member(parent, self.image) as (image_fd, image):
                need(frame(protected_identity(root_fd, self.root, True)) == frame(root)
                     and protected_identity(self.root_fd, self.root, True) == root
                     and frame(mount_binding(root_fd)) == frame(self.mount)
                     and mount_binding(self.root_fd) == self.mount, "replaced or writable protected mount")
                need(image == {k: v for k, v in approved.items() if k != "sha256"}
                     and frame(backing_fact(self.image_fd, self.image, full=full)) == frame(approved)
                     and backing_fact(image_fd, self.image) == image, "replaced or mutable protected image")

    def check_tree(self, *, full=False):
        entries, metadata = protected_tree(self.root_fd, self.root, mount=self.mount,
                                           expected=self.entries, hash_files=full)
        need(frame([[name, entries[name]] for name in ordered_names(entries)]) == frame(self.manifest["entries"])
             and frame(metadata) == frame(self.manifest["volumeMetadata"]), "protected tree differs from proof")

    def file_pin(self, path):
        key = str(Path(path).relative_to(self.root))
        fact = self.entries.get(key)
        need(fact is not None and "sha256" in fact, "unproved mounted file " + str(path))
        return {name: fact[name] for name in ("path", "device", "inode", "length", "sha256")}

    def files_under(self, path):
        key = str(Path(path).relative_to(self.root))
        need("children" in self.entries.get(key, {}), "unproved mounted directory")
        return {name for name, fact in self.entries.items() if name.startswith(key + "/") and "sha256" in fact}

    @contextlib.contextmanager
    def open(self, path, *, is_directory=False):
        path = Path(path)
        relative = path.relative_to(self.root)
        need(relative.parts, "expected protected child")
        with contextlib.ExitStack() as stack:
            parent, current = self.root_fd, self.root
            for index, part in enumerate(relative.parts):
                current /= part
                dir_entry = is_directory or index < len(relative.parts) - 1
                approved = self.entries.get(str(current.relative_to(self.root)), {})
                fd, observed = stack.enter_context(opened_member(parent, current, is_directory=dir_entry))
                need(frame(observed) == frame({k: v for k, v in approved.items() if k not in ("sha256", "children")})
                     and mount_binding(fd) == self.mount, "changed mounted file or directory " + str(current))
                parent = fd
            yield fd
            need(mount_binding(fd) == self.mount, "mounted member filesystem changed")


@contextlib.contextmanager
def protection(config, *, lifetime=None, tree=False, full=None):
    if "protectedComparison" not in config:
        need(_protected_holds.get() is None, "unprotected authority within a protected candidate lifetime")
        yield None
        return
    proof = protected_field(config)
    expected = config["pins"][str(proof)]
    manifest, _ = protection_manifest(proof, expected=expected)
    with contextlib.ExitStack() as temporary:
        held = _protected_holds.get()
        if full is None:
            full = held is None and lifetime is None
        if held is None:
            data, pin = file_fact(config["inputPath"])
            approval, approval_pin = file_fact(config["approval"]["path"])
            raw = parse(data)
            authority = parse(approval)
            fields(authority, "version inputSHA intents")
            need(pin["sha256"] == config["inputSHA"] and approval_pin["sha256"] == config["approval"]["sha256"]
                 and type(authority["version"]) is int and authority["version"] == 1
                 and authority["intents"] == [FAMILY_INTENT]
                 and authority["inputSHA"] == sha(frame({key: value for key, value in raw.items() if key != "approval"}))
                 and frame({key: config.get(key) for key in raw}) == frame(raw)
                 and "protectedComparison" in raw, "protected comparison lacks independent raw approval")
            fds = protected_hold(lifetime if lifetime is not None else temporary, proof, manifest)
        else:
            need(held[0] == proof, "mixed protected candidate lifetimes")
            fds = held[1:]
        view = ProtectedView(manifest, *fds)
        view.check_paths(full=full)
        if tree or full:
            view.check_tree(full=full)
        check_interruption()
        try:
            yield view
        finally:
            primary = sys.exc_info()[1]
            try:
                view.check_paths()
                _, pin = _file_fact(proof, False, None, digest_only=True, private_mode=0o600)
                need(pin == expected, "protected manifest changed during use")
            except (Invalid, OSError, ValueError) as exc:
                if primary is None:
                    raise
                raise Invalid(str(primary) + "; protected recheck: " + str(exc)) from primary


def literal_state(state):
    need(type(state) is str and re.fullmatch(r"content-[a-z0-9-]+-(?:dark|light)", state),
         "comparison state is not a literal filename")
    return state


def protected_references(config, view, states, *, read_dimensions=False):
    folder = Path(config["cwd"]) / "Tests/Snapshots"
    key = str(folder.relative_to(view.root))
    expected = view.entries[key]["children"]
    result = {}
    with view.open(folder, is_directory=True) as parent:
        need(ordered_names(os.listdir(parent)) == expected, "changed comparison reference directory membership")
        for state in states:
            name = literal_state(state) + ".png"
            relative = key + "/" + name
            present = relative in config["references"]
            need(present == (name in expected) == (relative in view.entries), "changed comparison reference membership")
            if present:
                with view.open(folder / name) as fd:
                    result[state] = png_dimensions(fd) if read_dimensions else None
            else:
                try:
                    os.stat(name, dir_fd=parent, follow_symlinks=False)
                except FileNotFoundError:
                    continue
                raise Invalid("approved absent reference is present")
        need(ordered_names(os.listdir(parent)) == expected, "changed comparison reference directory membership")
    return result


@contextlib.contextmanager
def protected_launch(config, states=()):
    with protection(config) as view:
        if view is None:
            yield
            return
        bundle = config["bundle"]
        with view.open(bundle):
            need(view.file_pin(bundle) == config["pins"][bundle], "protected launch bundle differs from pin")
            if states:
                protected_references(config, view, states)
            yield


def draw_helper_layout(config):
    need(type(config["version"]) is int and config["version"] == 2 and config["offline"] is False
         and config.get("familyDiagnostic") is True and "ordered" in config
         and config["selection"] == {"mode": "fresh", "proof": None}
         and config.get("parallelDrawing") in (PARALLEL_DRAWING, THEME_PAIRS),
         "draw helper layout outside approved live pair modes")
    value = config["drawHelperRoot"]
    need(type(value) is str, "draw helper root must be a path string")
    components(value)
    components(config["cwd"])
    root = Path(value)
    match = re.fullmatch(r"draw-helpers-([0-9a-f]{32})", root.name)
    need(match is not None and root.parent == Path(config["cwd"]).parent
         and Path("/private/tmp") in root.parent.parents, "draw helper root outside private launch scratch")
    bundles = {index: root / f"org.moonport-rig.draw.r{match[1]}.g{index}.app" for index in range(1, 7)}
    return root, bundles


def draw_helper_files(bundle):
    return bundle / "Contents/MacOS/swiftpm-testing-helper", bundle / "Contents/Info.plist"


def check_draw_helper_directory(path, names):
    binding = directory_fact(path, private=True)
    with directory(path) as fd:
        info = validate_fd(fd, path, True)
        need((info.st_dev, info.st_ino) == (binding["device"], binding["inode"])
             and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700
             and set(os.listdir(fd)) == names, "changed draw helper directory layout " + str(path))


def check_draw_helpers(config, index=None):
    root, bundles = draw_helper_layout(config)
    need(digest_fact(config["inputPath"], empty=True)["sha256"] == config["inputSHA"]
         and digest_fact(config["approval"]["path"], empty=True)["sha256"] == config["approval"]["sha256"],
         "changed ordered input or approval before draw")
    pins = config["pins"]
    source = config["helper"]
    paths = {str(path) for bundle in bundles.values() for path in draw_helper_files(bundle)}
    need(source not in paths and source in pins and paths <= pins.keys(), "missing distinct draw helper pins")
    identities = {(pins[path]["device"], pins[path]["inode"]) for path in paths | {source}}
    need(len(identities) == len(paths) + 1, "duplicate draw helper file identity")
    directory_fact(root.parent, private=True)
    check_draw_helper_directory(root, {bundle.name for bundle in bundles.values()})
    original, proof = file_fact(source, expected_size=DRAW_HELPER_SIZE)
    need(proof == pins[source] and proof["sha256"] == DRAW_HELPER_SHA, "changed original Xcode draw helper")
    checked = {}
    for group in (bundles if index is None else (index,)):
        bundle = bundles[group]
        helper, plist = draw_helper_files(bundle)
        check_draw_helper_directory(bundle, {"Contents"})
        check_draw_helper_directory(plist.parent, {"MacOS", "Info.plist"})
        check_draw_helper_directory(helper.parent, {helper.name})
        metadata = plistlib.dumps({"CFBundleIdentifier": bundle.stem, "CFBundleExecutable": helper.name,
                                   "CFBundleName": "Moonport", "CFBundlePackageType": "APPL", "LSUIElement": True})
        copy, helper_pin = file_fact(helper, private_mode=0o700, expected_size=DRAW_HELPER_SIZE)
        info, plist_pin = file_fact(plist, private_mode=0o600, expected_size=len(metadata))
        need(helper_pin == pins[str(helper)] and plist_pin == pins[str(plist)] and copy == original and info == metadata,
             "changed draw helper copy or metadata " + str(bundle))
        checked[group] = helper_pin
    return checked


def draw_helper_index(config):
    index = config.get("groupIndex")
    need(type(index) is int and 1 <= index <= 6, "draw helper group outside approved range")
    return index


def draw_helper_binding(config, root, reservation, family):
    need(family is True, "draw helper layout outside family draw")
    index = draw_helper_index(config)
    family_plan(root, reservation, config)
    return check_draw_helpers(config, index)[index]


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


def paired_cutoff(config):
    guard = config["guard"]
    wall = deadline_now() + (guard["deadlineEpoch"] - time.time())
    # The watchdog floors its relative timeout before it is spawned.
    return min(guard["deadlineNS"] / 1_000_000_000, wall) - 1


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


def png_dimensions(fd):
    header = os.pread(fd, 33, 0)
    need(len(header) == 33 and header[:16] == b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR"
         and zlib.crc32(header[12:29]) == int.from_bytes(header[29:33], "big"), "invalid PNG header")
    width, height, depth, color, compression, filtering, interlace = struct.unpack_from(">IIBBBBB", header, 16)
    formats = {0: (1, 2, 4, 8, 16), 2: (8, 16), 3: (1, 2, 4, 8), 4: (8, 16), 6: (8, 16)}
    need(0 < width < 2 ** 31 and 0 < height < 2 ** 31 and depth in formats.get(color, ())
         and (compression, filtering) == (0, 0) and interlace in (0, 1), "invalid PNG dimensions or format")
    return width, height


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


def control_log(data, state, environment):
    log = lines(data)
    need(log[0] == "◇ Test run started." and re.fullmatch(
         "✔ Test run with 8 tests in 4 suites passed after " + DURATION + r" seconds\.", log[-1]),
         "invalid control run")
    active = set()
    completed = set()
    evidence = []
    for line in log[1:-1]:
        if line.startswith(("SNAPSHOT-ENV:", "SNAPSHOT-READINESS\t")):
            need(("Test", "contentStates()") in active, "detached control evidence")
            evidence.append(line)
        elif line.startswith(("◇ ", "✔ ", "✘ ", *SKIPS)):
            event = re.fullmatch(r"(◇|✔) (Test|Suite) ([^ ]+) (started\.|passed after " + DURATION + r" seconds\.)", line)
            need(event is not None, "unexpected control test event: " + line)
            marker, kind, name, outcome = event.groups()
            key = (kind, name)
            need(name in (SUITES if kind == "Suite" else TESTS), "extra control test: " + name)
            if marker == "◇":
                need(outcome == "started." and key not in active | completed, "duplicate control start")
                if name == "contentStates()":
                    need(("Suite", "SnapshotTests") in active, "control body outside its suite")
                active.add(key)
            else:
                need(outcome.startswith("passed after ") and key in active, "unmatched control completion")
                active.remove(key)
                completed.add(key)
    need(not active and len(completed) == 12, "incomplete control tests")
    need(len(evidence) == 5 and evidence[:3] == environment[:3] and evidence[-1] == environment[-1],
         "wrong control environment or trial count")
    trial(evidence[3], state)


def trial(line, state):
    parts = line.split("\t")
    need(len(parts) == 7 and parts[:3] == ["SNAPSHOT-READINESS", state, "candidate"] and parts[4] == "2"
         and all(re.fullmatch(r"(?:0|[1-9][0-9]*)", parts[i]) and int(parts[i]) <= 2**63 - 1 for i in (3, 5, 6))
         and int(parts[3]) <= 1_200_000_000, "invalid candidate readiness")


def hooks(state):
    return ["setup", "didEnter", "willPrepare", "willMakeBlock", "willSeed"] + (["didSeed"] if state == NORMAL else []) + [
        "didPrepare", "didBuild", "didPlace", "detached", "willWrite", "write", "fixtureCleanup",
        "willRestore", "didLeave", "dispatch", "runFinish", "cleanup"]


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


def reserved_argv(env, config, reservation, worker_fd=None, family=False):
    state = reservation["state"]
    worker = state is None
    env = dict(env, CFFIXED_USER_HOME=reservation["home"]["path"], TMPDIR=reservation["temp"]["path"],
               MACDASH_LIVE="1" if worker else "0", MACDASH_SNAPSHOT_READINESS="candidate",
               MACDASH_ENGINE_PATHS=f"v2:{READ_FD}:{WRITE_FD}:{PATH_FD}")
    if worker:
        env.update(MACDASH_BATTERY_WORKER="draw-v1", MACDASH_WORKER_FD=str(worker_fd))
    else:
        env.update(MACDASH_SNAPSHOTS=reservation["out"]["path"], MACDASH_SNAPSHOTS_ONLY=state)
    argv = helper_vector(config["bundle"], config["selector"] if worker else "SnapshotTests", worker)
    if family:
        need(worker and worker_fd is not None, "family marker outside worker draw authority")
        env["MACDASH_FAMILY_WORKER"] = ORDERED_FAMILY_MARKER if "ordered" in config else FAMILY_REQUEST
        if "ordered" in config and not config["offline"]:
            process = ordered_draw_process(config)
            if process != argv[0]:
                argv[0] = env["SNAPSHOT_DRAW_PROCESS"] = process
    return argv, env


class LaunchAuthority:
    def __init__(self, config, work, task, shared_home, family=False, verify_pair=None, operating_deadline=None):
        self.config = parse(frame(config))
        self.work = parse(frame(work))
        self.task = task
        self.shared_home = shared_home
        self.family = family
        self.verify_pair = verify_pair
        self.operating_deadline = operating_deadline

    def verify_home(self):
        expected = self.config["sharedHome"]
        actual = validate_fd(self.shared_home, expected["path"], True)
        need((actual.st_dev, actual.st_ino) == (expected["device"], expected["inode"]) and
             actual.st_uid == os.geteuid() and stat.S_IMODE(actual.st_mode) == 0o700, "changed approved shared HOME")

    def authorize(self, role, cwd, executable, argv, env, fds, output=None, worker_socket=None, paths=None, *,
                  batch=None, log_fd=None):
        config, work, task = self.config, self.work, self.task
        remaining(work["deadlineNS"] / 1_000_000_000)
        check_interruption()
        self.verify_home()
        if not config["offline"]:
            approved_deadline(config)
            need(time.time() < config["guard"]["deadlineEpoch"], "approved wall deadline reached before exec")
            require_live_lock(config, deadline=self.operating_deadline)
            if self.verify_pair is not None:
                self.verify_pair()
        need(cwd == config["cwd"] and role in ("helper", "comparator"),
             "pre-exec executable, role or cwd differs from authority")
        private_draw = role == "helper" and task == "draw" and "drawHelperRoot" in config
        if not private_draw:
            need(executable == config["helper" if role == "helper" else "comparator"] and
                 digest_fact(executable) == config["pins"][executable], "pre-exec executable, role or cwd differs from authority")
        protected = "protectedComparison" in config
        if not protected:
            need(digest_fact(config["bundle"]) == config["pins"][config["bundle"]], "pre-exec bundle differs from authority")
        states = ()
        if config["offline"]:
            for name in (config["python"], config["doubleScript"]):
                need(digest_fact(name) == config["pins"][name], "pre-exec offline interpreter or script differs from authority")
        if role == "comparator":
            need(task == "draw" and output is not None, "comparison outside draw authority")
            r = work["reservation"]
            if batch is not None:
                need(protected and self.family and self.verify_pair is not None and log_fd is not None,
                     "comparison batch outside paired launch authority")
                journal = Journal(work, r["launch"])
                descriptor = verify_comparison_batch(journal, config, output, batch, log_fd=log_fd)
                states = [item["state"] for item in descriptor["members"]]
            elif protected:
                states = (protected_singleton_state(config, work, output),)
            elif r["role"] == "control":
                need(str(output) == r["out"]["path"], "comparison outside control output")
            else:
                plan = parse(read(Path(work["root"]) / "plan.json"))
                need(digest_fact(Path(work["root"]) / "plan.json", empty=True)["sha256"] == r["planSHA"] and output in
                     {Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / item["occurrence"] for item in plan["items"]},
                     "comparison outside worker occurrence")
            expected_argv = [config["comparator"], "snap-compare", "--out", str(output), "--ref", config["cwd"] + "/Tests/Snapshots"]
            expected_env, expected_fds = config["comparisonEnvironment"], ()
        elif task == "draw":
            worker_fd = worker_socket.fileno() if worker_socket else None
            r = work["reservation"]
            if self.family and not private_draw:
                family_plan(Path(work["root"]), r, config)
            expected_argv, expected_env = reserved_argv(config["environment"], config, r, worker_fd, self.family)
            expected_fds = (READ_FD, WRITE_FD, PATH_FD) + ((worker_fd,) if worker_fd is not None else ())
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
        if private_draw:
            binding = draw_helper_binding(config, Path(work["root"]), work["reservation"], self.family)
            need(executable == binding["path"], "pre-exec draw helper differs from approved group")
        if protected:
            with protected_launch(config, states):
                pass
        if self.operating_deadline is not None:
            remaining(min(self.operating_deadline, paired_cutoff(config) - PAIRED_TEARDOWN_SECONDS))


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

    def artifact(self, role, path, occurrence=None, *, batch_id=None):
        proof = self.binding(role, path)
        self.witness("artifact", batch_event(proof, batch_id), occurrence)
        return proof

    def close(self, artifacts, occurrence=None, *, batch_id=None):
        closed = [self.binding(p["role"], self.root / p["path"]) for p in artifacts]
        need(closed == artifacts, "changed artifact binding at closure")
        self.witness("close", batch_event({"artifacts": closed}, batch_id), occurrence)


def batch_event(record, batch_id):
    return record if batch_id is None else dict(record, batchID=batch_id)


def protected_singleton_state(config, work, output):
    _, plan = family_plan(Path(work["root"]), work["reservation"], config)
    states = [item["state"] for item in plan["items"] if occurrence_output(plan, item) == output]
    need(len(states) == 1, "protected singleton outside worker occurrence")
    return states[0]


def spawn(journal, config, role, argv, env, log, deadline, authority, pass_fds=(), occurrence=None,
          output_dir=None, worker_socket=None, paths=None, register=None, *, family=False, batch=None):
    remaining(deadline)
    private_draw = role == "helper" and "drawHelperRoot" in config
    if private_draw:
        binding = draw_helper_binding(config, journal.root, journal.work["reservation"], family)
        executable, binary_sha = binding["path"], binding["sha256"]
    else:
        executable = config["helper" if role == "helper" else "comparator"]
        binary_sha = config["pins"][executable]["sha256"]
        need(digest_fact(executable) == config["pins"][executable], "changed executable " + executable)
    protected = "protectedComparison" in config
    states = ()
    batch_id = None
    if batch is not None:
        need(protected and role == "comparator" and occurrence is None and not pass_fds,
             "invalid shared comparison spawn arguments")
        descriptor = verify_comparison_batch(journal, config, output_dir, batch)
        batch_id = sha(frame(descriptor))
        states = [item["state"] for item in descriptor["members"]]
    elif protected and role == "comparator":
        states = (protected_singleton_state(config, journal.work, output_dir),)
    elif not protected and role == "helper":
        need(digest_fact(config["bundle"]) == config["pins"][config["bundle"]], "changed bundle")
    proc = None
    registered = False
    try:
        launch = protected_launch(config, states) if protected else contextlib.nullcontext()
        with owned_transition(), launch, Path(log).open("xb", buffering=0) as output:
            kwargs = {}
            if batch is not None:
                kwargs = {"batch": batch, "log_fd": output.fileno()}
                log_open = validate_fd(output.fileno(), log, False)
            authority.authorize(role, config["cwd"], executable, argv, env, pass_fds, output_dir, worker_socket, paths, **kwargs)
            if private_draw:
                remaining(deadline)
            check_interruption()
            started = time.monotonic_ns()
            proc = subprocess.Popen(argv, executable=executable, env=env, cwd=config["cwd"], stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=subprocess.STDOUT, pass_fds=pass_fds, start_new_session=True)
            if role == "comparator" and "ordered" in config and not config["offline"]:
                proc.engine_comparison_start = started
            if batch is not None:
                proc.engine_batch_id = batch_id
                proc.engine_batch_log = {"path": str(Path(log).relative_to(journal.root)), "device": log_open.st_dev,
                                         "inode": log_open.st_ino}
            if register is not None:
                register(occurrence, proc)
                registered = True
            record = {"role": role, "pid": proc.pid, "cwd": config["cwd"], "argv": argv,
                      "environment": env, "executable": executable, "executableSHA": binary_sha,
                      "bundleSHA": config["bundleSHA"] if role == "helper" else None}
            if private_draw:
                record["groupIndex"] = config["groupIndex"]
            if batch is not None:
                record.update(batchID=batch_id, reservation=parse(batch), log=proc.engine_batch_log, passFDs=list(pass_fds))
            journal.witness("spawn", record, occurrence)
            if config["offline"] and role == "comparator" and config.get("fault") == "comparator-post-spawn":
                marker = Path(output_dir) / "comparison-start.json"
                until = min(deadline, deadline_now() + 2)
                while not marker.exists():
                    time.sleep(min(0.01, remaining(until)))
                observed = parse(read(marker))
                need(observed["pid"] == proc.pid and proc.pid in group_members(proc.pid), "post-spawn comparator was not live")
                journal.observe("process-fault", {"pid": proc.pid, "operation": "post-spawn-recording"}, occurrence)
                raise Invalid("deliberate post-spawn recording error")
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
        journal.witness("exit", batch_event(record, getattr(proc, "engine_batch_id", None)), occurrence)
        if hasattr(proc, "engine_stop_signals"):
            journal.observe("process-teardown", {"role": role, "pid": proc.pid, "signals": proc.engine_stop_signals,
                                                  "groupMembers": sorted(group_members(proc.pid))}, occurrence)


def finish_owned(journal, proc, role, occurrence, primary, *, deadline=None):
    faults = []
    with owned_transition():
        try:
            if deadline is None:
                stop_group(proc)
            else:
                finish_group(proc, deadline, terminate=True)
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
            try:
                journal.observe("timeout", {"role": role, "pid": proc.pid}, occurrence)
            except (Invalid, OSError, ValueError, Cancelled) as observation:
                if getattr(proc, "engine_batch_id", None) is None:
                    raise
                raise Invalid(str(failure) + "; timeout observation: " + str(observation)) from failure
            raise failure from exc
        raise


def rendered(journal, output, state, occurrence=None, ready=None, live=False, family_pixels=None):
    roles = (("png", "current/" + state + ".png"), ("rendered.tsv", "rendered.tsv"), ("timing.txt", "timing.txt"))
    need(set(os.listdir(output)) == ({"current", "rendered.tsv", "timing.txt"} |
         ({"swift-test.log"} if occurrence is None else set())) and os.listdir(output / "current") == [state + ".png"],
         "extra or missing rendered paths")
    path = output / roles[0][1]
    png, original = file_fact(path, relative=journal.root)
    dimensions = png_structure(png, decode=True)
    if family_pixels is not None:
        need(list(dimensions) == family_pixels, "family PNG dimensions differ from verified final sample")
    if live:
        need(dimensions == (2268, 1872 if state == RAW else 1838), "wrong live PNG dimensions")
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
        if ready is not None:
            local = dict(proof, path=path)
            del local["role"]
            need(frame(local) == frame(ready[index]), "ready file proof differs from actual " + role)
        proofs.append(proof)
    return proofs


def start_comparison(journal, config, output, deadline, authority, occurrence, register=None, *, batch=None):
    argv = [config["comparator"], "snap-compare", "--out", str(output), "--ref", config["cwd"] + "/Tests/Snapshots"]
    if config["offline"] and config.get("fault") == "comparator-timeout":
        deadline = min(deadline, deadline_now() + 1)
    proc = spawn(journal, config, "comparator", argv, config["comparisonEnvironment"], output / "compare.log",
                 deadline, authority, occurrence=occurrence, output_dir=output, register=register, batch=batch)
    return proc, deadline


def comparison_originals(journal, output, occurrence, *, batch=None):
    paths = [(role, output / role) for role in COMPARISON_FILES[:2]]
    batch_id = None
    if batch is not None:
        frozen = parse(batch)
        batch_id = frozen["descriptor"]["sha256"]
        paths.extend((fact["role"], journal.root / fact["path"])
                     for fact in (frozen["descriptor"], frozen["rendered"], *frozen["copies"]))
        diff = output / "diff"
        if os.path.lexists(diff):
            try:
                with directory(diff) as fd:
                    paths.extend(("mask", diff / name) for name in ordered_names(os.listdir(fd)))
            except (Invalid, OSError, ValueError) as exc:
                journal.observe("available-original", {"batchID": batch_id, "role": "diff", "path": str(diff),
                                                       "proof": None, "error": str(exc)}, occurrence)
    for role, member in paths:
        try:
            fact = journal.binding(role, member)
        except (Invalid, OSError, ValueError) as exc:
            data = {"role": role, "path": str(member), "proof": None, "error": str(exc)}
        else:
            data = {"role": role, "path": str(member), "proof": fact, "error": None}
        journal.observe("available-original", batch_event(data, batch_id), occurrence)


def comparison_result(journal, config, output, state, occurrence, proc, code, *, batch=None):
    batch_id = getattr(proc, "engine_batch_id", None)
    journal.witness("compare", batch_event({"pid": proc.pid, "status": status(code)}, batch_id), occurrence)
    need(code == 0, "comparator returned " + status(code))
    if batch is not None:
        need(batch_id is not None and occurrence is None, "comparison batch lacks process binding")
        return native_batch_result(journal, config, output, batch, proc.engine_batch_log)
    if "protectedComparison" in config:
        with protected_launch(config, (state,)):
            pass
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
        if "ordered" in config and not config["offline"]:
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


def capture_group(group, reservation, missing=False):
    need([row["action"] for row in group] == (["capture-destination", "capture-body", "capture-remove"] if missing else
                                             ["capture-destination", "capture-read", "capture-remove"]),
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
    if missing:
        error = group[1]["result"]["error"]
        need(group[-1]["result"]["status"] == "ok" and all(read_or_removed[k] is None and final[k] is None
                                                          for k in ("device", "inode", "length")) and
             type(error) is str and re.fullmatch(r"screencapture -l 2147483647 exited [1-9][0-9]*.*", error, re.S),
             "wrong missing-window guard failure or cleanup")
    else:
        need(all(row["result"]["status"] == "ok" for row in group) and final == read_or_removed and
             all(type(final[k]) is int and final[k] > 0 for k in ("device", "inode", "length")),
             "invalid capture identity, read or removal")
    need(not os.path.lexists(parent), "capture directory still present")
    return str(parent)


def worker_receipts(segment, reservation, output, state, owner, raw_expected=None):
    raw_expected = state == RAW if raw_expected is None else raw_expected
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


def control_receipts(raw, reservation):
    need(len(raw) == (12 if reservation["state"] == RAW else 10), "wrong number of control path receipts")
    seen = []
    samples = []
    check = False
    guard = False
    owner = None
    removed = False
    index = 0
    while index < len(raw):
        entry = raw[index]
        action = entry["action"]
        if action == "validate-control":
            need(not check, "repeated control path validation")
            validation(entry, action, reservation, reservation["out"]["path"])
            check = True
        elif action == "raw-create":
            need(check and owner is None and not samples and reservation["state"] == RAW, "invalid control Raw creation order")
            owner = entry["actual"]
            fields(owner, "path device inode")
            need(entry["result"]["status"] == "ok" and Path(owner["path"]).parent == Path(reservation["temp"]["path"]) and
                 re.fullmatch(r"md-snap-batraw-" + str(entry["pid"]) + r"\.[A-Fa-f0-9-]{36}", Path(owner["path"]).name)
                 and all(type(owner[k]) is int and owner[k] > 0 for k in ("device", "inode")), "wrong control Raw destination")
        elif action == "raw-remove":
            need(owner is not None and not removed and len(samples) == 2 and
                 frame(owner) == frame(entry["actual"]) and entry["result"]["status"] == "ok" and
                 not os.path.lexists(owner["path"]), "invalid control Raw removal")
            removed = True
        else:
            group = raw[index:index + 3]
            missing = len(group) == 3 and group[1]["action"] == "capture-body"
            path = capture_group(group, reservation, missing)
            seen.append(path)
            if missing:
                need(not guard, "duplicate missing-window guard")
                guard = True
            else:
                need(check and (reservation["state"] == NORMAL or owner is not None and not removed),
                     "control capture before its setup or Raw ownership")
                samples.append(path)
            index += 2
        index += 1
    need(check and guard and len(samples) == 2 and len(set(seen)) == 3 and
         removed == (reservation["state"] == RAW), "incomplete control path lifecycle")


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


class DrawDescriptors:
    def __init__(self, stack):
        self.targets = (READ_FD, WRITE_FD, PATH_FD)
        self.held = []
        for fd in self.targets:
            require_vacant_descriptor(fd)
        anchor = os.open("/dev/null", os.O_RDONLY | os.O_CLOEXEC)
        if anchor in self.targets:
            try:
                self.anchor = fcntl.fcntl(anchor, fcntl.F_DUPFD_CLOEXEC, PATH_FD + 1)
            finally:
                os.close(anchor)
        else:
            self.anchor = anchor
        stack.callback(os.close, self.anchor)
        stack.callback(self.release)
        self.hold()

    def hold(self):
        for fd in self.targets:
            descriptor_copy(self.anchor, fd)
            self.held.append(fd)

    def release(self):
        while self.held:
            os.close(self.held.pop())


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
    def __init__(self, journal, sock, source, path, reservation, held, pid, deadline, stack, fault=None):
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
        self.fault = fault
        self.capture_digests = None
        self.family_import = False
        self.family_archive = None
        self.ordered_raw = False
        self.draw_intervals = None
        self.d2_expectation = None
        self.d2_reads = []

    def begin(self, occurrence, state, raw_expected=None, d2_expectation=None):
        self.active = occurrence
        raw = state == RAW if raw_expected is None else raw_expected
        self.ordered_raw = raw_expected is True
        self.actions = (["validate-home"] + (["raw-create"] if raw else []) +
                        ["capture-destination", "capture-read", "capture-remove"] * 2 +
                        (["raw-remove"] if raw else []) + ["validate-home"])
        self.path_failure = False
        self.capture_reads = 0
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
        worker = reservation["role"] == "worker"
        failed = entry is not None and entry["result"]["status"] == "error"
        if worker:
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
            need(step == "appended" and action in (("validate-home", "validate-temp") if worker else ("validate-control",)),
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
        received_ns = time.monotonic_ns() if self.draw_intervals is not None else None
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
            if action == "capture-remove" and step == "removing" and self.fault == "observer-withhold":
                ready, _, _ = select.select([self.sock], [], [], remaining(self.exchange_deadline))
                need(os.path.lexists(actual["path"]) and os.path.lexists(actual["directory"]["path"]),
                     "file removed while observer approval was withheld")
                raise Invalid("withheld path reply with capture still present" + (" after peer closure" if ready else ""))
        except (Invalid, OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError, Cancelled) as exc:
            error = str(exc)
        check = {k: request.get(k) for k in ("seq", "index", "step", "action")}
        self.journal.observe("path-check", dict(check, objects=objects, error=error), self.active)
        sent = 0
        send_error = None
        if all(k in request for k in ("version", "run", "launch", "planSHA", "pid", *check)):
            echo = {k: v for k, v in request.items() if k != "actual"}
            if self.fault == "observer-reorder-reply" and request["action"] == "capture-remove" and request["step"] == "removing":
                echo["seq"] += 1
            reply = frame(dict(echo, decision="ack" if error is None else "reject"))
            try:
                need(not select.select([self.sock], [], [], 0)[0], "observer premature request or EOF at reply")
                while sent < len(reply):
                    self.sock.settimeout(remaining(self.exchange_deadline))
                    count = self.sock.send(reply[sent:])
                    need(count > 0, "observer socket closed during reply")
                    sent += count
                acknowledged_ns = time.monotonic_ns() if self.draw_intervals is not None else None
                if echo["seq"] != request["seq"]:
                    need(select.select([self.sock], [], [], remaining(self.exchange_deadline))[0] and
                         self.sock.recv(1, socket.MSG_PEEK) == b"" and os.path.lexists(request["actual"]["path"]),
                         "peer released removal after reordered reply")
                    send_error = "reordered path reply rejected by peer before deletion"
            except (Invalid, OSError, Cancelled) as exc:
                send_error = str(exc)
        else:
            send_error = "observer request cannot be answered"
        self.journal.observe("path-reply", {"bytes": b64(reply), "sent": sent, "error": send_error}, self.active)
        self.exchange_deadline = None
        need(error is None and send_error is None, error or send_error)
        if self.draw_intervals is not None and entry is not None and entry["result"]["status"] == "ok":
            marker = None
            if action == "capture-destination" and self.active not in self.draw_intervals:
                marker, clock = "firstDestinationAck", acknowledged_ns
            elif action == "capture-read":
                self.capture_reads += 1
                if self.capture_reads == 2:
                    marker, clock = "secondReadRequest", received_ns
            if marker:
                witness = dict(envelope, monotonicNS=clock)
                self.draw_intervals.setdefault(self.active, {})[marker] = witness
                self.journal.observe("capture-interval", {"marker": marker, **witness}, self.active)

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
            events = ("body", "start", "phase", "ready", "terminal")
            if self.plan["request"] == FAMILY_REQUEST:
                events += ("archive",)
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


def phase_gate(hook, data, item, output, journal, prior):
    state = item["state"]
    raw = state == RAW
    flags = {
        "didEnter": {"state": state, "seed": "en", "forced": True},
        "willSeed": {"role": "raw" if raw else "normal", "language": "en"},
        "didBuild": {"state": state},
        "didPlace": {"state": state, "appearance": "dark", "scale": 2, "attached": True, "visible": False,
                     "trial": "candidate", "sentinelLive": True},
        "willWrite": {"trialRestored": True},
        "fixtureCleanup": {"rawRemoved": raw, "suiteCleared": raw},
        "willRestore": {"poolDrained": True, "sentinelLive": True, "appearance": "dark", "survivors": 0},
        "didLeave": {"state": state, "poolDrained": True, "appearanceRestored": True, "rawRestored": True,
                     "effectiveRestored": True, "callbackCalls": 1},
        "dispatch": {"familyDisposal": True},
        "willMakeBlock": {}, "write": {}, "runFinish": {},
    }
    if hook in flags:
        need(frame(data) == frame(flags[hook]), "wrong " + hook + " observation")
    elif hook == "setup":
        fields(data, "overlay localePinned homeVerified directories")
        need(all(data[k] is True for k in ("overlay", "localePinned", "homeVerified")), "missing setup validation")
        chain = [journal.root / "worker", output.parents[2], output.parents[1], output.parent, output, output / "current"]
        need(type(data["directories"]) is list and len(data["directories"]) == len(chain) and
             [binding.get("path") for binding in data["directories"]] == [str(p) for p in chain], "wrong stage directory chain")
        try:
            facts = [directory_fact(p) for p in chain]
        except FileNotFoundError:
            # A failed occurrence can unwind its stage without reaching ready.
            # This observation can never satisfy a later ready barrier.
            journal.observe("setup-chain", {"bindings": data["directories"], "present": False}, item["occurrence"])
            return False
        need(frame(data["directories"]) == frame(facts), "wrong stage directory chain")
        journal.observe("setup-chain", {"bindings": facts, "present": True}, item["occurrence"])
        return True
    elif hook == "willPrepare":
        fields(data, "state sharedEffective sharedStored")
        need(data["state"] == state and type(data["sharedEffective"]) is bool and
             re.fullmatch(r"nil|Optional\((?:[01]|true|false)\)", data["sharedStored"]), "invalid shared Raw evidence")
    elif hook == "didSeed":
        fields(data, "directory sharedSettings")
        normal = Path(data["directory"])
        need(not raw and data["sharedSettings"] is True and normal.parent.parent == output and
             normal.parent.name.startswith("content-") and uuid.UUID(normal.parent.name[8:]) and uuid.UUID(normal.name),
             "invalid seeded Normal namespace")
    elif hook == "didPrepare":
        fields(data, "state models display raw")
        need(data["state"] == state and type(data["models"]) is int and data["models"] == 1 and data["display"] == "en",
             "invalid prepared model")
        owner = data["raw"]
        if raw:
            fields(owner, "suite directory device inode stored privateSettings")
            suite = re.fullmatch(r"MoonportTests\.settings\.([1-9][0-9]*)\.([A-Fa-f0-9-]{36})", owner["suite"])
            need(suite and uuid.UUID(suite[2]) and Path(owner["directory"]).name == "md-snap-batraw-" + ".".join(suite.groups())
                 and owner["stored"] is True and owner["privateSettings"] is True, "invalid prepared Raw owner")
        else:
            need(owner is None, "Raw ownership during Normal")
    elif hook == "detached":
        fields(data, "bodies hostRemoved windowClosed")
        need(type(data["bodies"]) is int and data["bodies"] > 0 and
             data["hostRemoved"] is True and data["windowClosed"] is True, "invalid detached ownership")
    elif hook == "cleanup":
        expected = {"scrollerRestored": True, "survivors": 0, "callbackCalls": 1, "retiredBodies": 0,
                    "bodies": prior["detached"]["bodies"]}
        need(frame(data) == frame(expected), "unproved worker cleanup")


def worker_protocol(journal, config, reservation, proc, parent, deadline, path_receipts, stages, observer):
    raw_plan = read(journal.root / "plan.json")
    plan = parse(raw_plan)
    digest = sha(raw_plan)
    transport = Transport(journal, parent, deadline, observer, plan)
    transport.send(raw_plan)
    transport.send(frame({"planSHA": digest}))
    sequence = 0
    active = None
    terminal = None
    prefix = []
    path_index = 2
    captures = set()
    owners = []
    phases = {}
    setup_observed = False
    while (event := transport.next()) is not None:
        sequence += 1
        expected = event_identity(plan, digest, proc.pid, sequence)
        need(terminal is None, "late worker frame after terminal")
        kind = event.get("event")
        if sequence == 1:
            match_event(event, dict(expected, event="body", item=None, data={}))
            observer.body = True
            continue
        need(kind != "body", "duplicate worker body")
        if kind == "terminal":
            match_event(event, dict(expected, item=None))
            data = event["data"]
            fields(data, "result first secondary")
            if data["result"] == "complete":
                need(active is None and len(prefix) == 3 and data["first"] is None and data["secondary"] == [],
                     "forged complete worker terminal")
            else:
                need(data["result"] == "stopped" and type(data["secondary"]) is list, "invalid worker stop terminal")
                for cause in [data["first"], *data["secondary"]]:
                    fields(cause, "phase reason")
                    need(all(type(v) is str and v for v in cause.values()), "empty worker stop cause")
            terminal = data
            observer.terminal = data
            continue
        need(len(prefix) < len(plan["items"]), "extra occurrence")
        item = dict(plan["items"][len(prefix)], theme="dark", prefix=list(prefix))
        occurrence = item["occurrence"]
        match_event(event, dict(expected, item=item))
        data = event["data"]
        state = item["state"]
        output = Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / occurrence
        reply = None
        if kind == "start":
            need(active is None and not data, "duplicate or malformed start")
            current = receipts(journal, reservation, proc.pid, path_receipts)
            need(len(current) == path_index == observer.index, "unexpected or unobserved path work before start")
            validation(current[0], "validate-home", reservation, reservation["out"]["path"])
            validation(current[1], "validate-temp", reservation, reservation["out"]["path"])
            need(not os.path.lexists(output), "stage exists before start permission")
            active = occurrence
            observer.begin(occurrence, state)
            phases = {}
            setup_observed = False
            reply = "begin"
        elif kind == "phase":
            fields(data, "hook observations")
            order = hooks(state)
            hook = data["hook"]
            need(active == occurrence and len(phases) < len(order) and hook == order[len(phases)] and
                 type(data["observations"]) is dict, "missing, duplicate or unordered phase")
            observed = phase_gate(hook, data["observations"], item, output, journal, phases)
            if hook == "setup":
                setup_observed = observed
            phases[hook] = data["observations"]
        elif kind == "ready":
            fields(data, "hooks files sample counts retire retirementTurns")
            need(active == occurrence and list(phases) == hooks(state) and data["hooks"] == list(phases),
                 "ready before ordered cleanup")
            need(setup_observed, "ready has no observed setup directory binding")
            end = item["ordinal"] == 3
            sample = data["sample"]
            fields(sample, "source pid ordinal status bytes errno")
            need(frame({k: v for k, v in sample.items() if k != "bytes"}) == frame({
                "source": "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint", "pid": proc.pid,
                "ordinal": item["ordinal"], "status": 0, "errno": None}) and type(sample["bytes"]) is int and sample["bytes"] > 0,
                "invalid self footprint")
            expected_counts = {"attach": 1, "admit": 1, "bodies": phases["detached"]["bodies"], "retiredBodies": 0,
                               "callbackCalls": 1, "survivors": 0, "poolDrains": 2, "fixtureCleanups": 1, "leaves": 1}
            need(frame(data["counts"]) == frame(expected_counts) and data["retire"] is end and
                 type(data["retirementTurns"]) is int and data["retirementTurns"] == (3 if end else 0),
                 "invalid cleanup or retirement counts")
            current = receipts(journal, reservation, proc.pid, path_receipts)
            need(len(current) == observer.index and not observer.actions and not observer.path_failure,
                 "unobserved path receipts before ready")
            owner = phases["didPrepare"]["raw"]
            if owner is not None:
                need(owner["suite"].startswith(f"MoonportTests.settings.{proc.pid}.") and all(
                    owner["suite"] != prior["suite"] and owner["directory"] != prior["directory"] and
                    (owner["device"], owner["inode"]) != (prior["device"], prior["inode"]) for prior in owners),
                    "reused Raw ownership")
                owners.append(owner)
            segment = current[path_index:]
            for path in worker_receipts(segment, reservation, output, state, owner):
                need(path not in captures, "reused capture destination")
                captures.add(path)
            path_index = len(current)
            current_chain = [directory_fact(d["path"]) for d in phases["setup"]["directories"]]
            need(current_chain == phases["setup"]["directories"], "replaced stage directory before observed")
            need(type(data["files"]) is list and len(data["files"]) == 3, "missing ready file proofs")
            facts = rendered(journal, output, state, occurrence, data["files"], live=not config["offline"])
            need([r["actual"]["length"] for r in segment if r["action"] == "capture-read"] == [facts[0]["length"]] * 2,
                 "worker capture lengths disagree with original")
            stages.append((output, state, occurrence, facts, phases, sample))
            reply = "observed"
        else:
            raise Invalid("unexpected worker event " + str(kind))
        if reply is not None:
            need(not transport.pending and not select.select([parent], [], [], 0)[0],
                 "received premature frame before worker barrier")
            if config.get("fault") == "withhold-" + reply:
                raise Invalid("pending worker " + reply + " barrier withheld")
            observer.permission()
            transport.send(frame({"reply": reply, "seq": sequence, "planSHA": digest, "pid": proc.pid,
                                  "generation": plan["generation"], "occurrence": occurrence}), occurrence)
            if reply == "observed":
                prefix.append(occurrence)
                active = None
                observer.active = None
    return terminal, path_index


def worker_log(data, stages, env, ordered=False):
    log = lines(data)
    head = ["◇ Test run started.", "◇ Suite SerialTests started.", f"◇ Test {TEST} started."]
    tail = [f"✔ Test {TEST}", "✔ Suite SerialTests", "✔ Test run with 1 test in 1 suite"]
    events = [line for line in log if line.startswith(("◇ ", "✔ ", "✘ ", *SKIPS))]
    need(events[:3] == head and len(events) == 6 and events[-1] == log[-1] and
         all(re.fullmatch(re.escape(label) + " passed after " + DURATION + r" seconds\.", line)
             for label, line in zip(tail, events[3:])), "worker success test grammar is incomplete or skipped")
    progress = [line for line in log if line.startswith(("SNAPSHOT-ENV:", "SNAPSHOT-READINESS\t", "BATTERY-WORKER-FOOTPRINT "))]
    if not ordered:
        need(len(progress) == 18, "extra or missing worker trial, environment or footprint")
    offset = 0
    for _, state, _, _, _, sample in stages:
        backdrop = ordered and state.startswith("content-backdrop-")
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
    group = ordered_group(config)[0] if "ordered" in config else {"theme": "dark", "states": FAMILY_STATES}
    need("ordered" not in config or root.parent.name == f"group-{config['groupIndex']}",
         "family plan outside ordered group directory")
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


def family_ready(data, item, output, observer, proc, row=None, last=3):
    fields(data, "assignment fixture geometry bindings counts files sample retirementTurns" + (" ordered" if row else ""))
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
    fixture = data["fixture"]
    if row is not None:
        ordered_family_fixture(fixture, data["ordered"], row, proc.pid)
    elif state == FAMILY_STATES[0]:
        need(frame(fixture) == frame({"storageSeeds": ["bars", *STORAGE_BARS], "storageChildren": STORAGE_BARS,
                                      "storageParents": 1, "storageInteractions": 1, "storageBuilds": 1}),
             "Storage seed, build or owner order differs")
    else:
        fields(fixture, "phoneRoles phoneBuilds archive archiveRolledBack")
        need(fixture["phoneRoles"] == IMPORT_ROLES and type(fixture["phoneBuilds"]) is int and fixture["phoneBuilds"] == 1
             and fixture["archiveRolledBack"] is True, "iPhone import or archive rollback differs")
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


class FamilyObservationWithheld(Invalid):
    def __init__(self, receipts, proof):
        super().__init__("pending family observed barrier withheld")
        self.receipts = receipts
        self.proof = proof


def family_protocol(journal, config, reservation, proc, parent, deadline, path_receipts, stages, observer, diagnostic,
                    temporary, stack):
    family = family_plan(journal.root, reservation, config)
    _, plan = family
    transport = Transport(journal, parent, deadline, observer, plan)
    if "parallelDrawing" in config:
        observer.draw_intervals = {}
        diagnostic["begins"] = []
    protocol = family_exchange(journal, config, reservation, proc, transport, path_receipts, stages, diagnostic,
                               temporary, stack, family)
    event = None
    try:
        while True:
            begin = protocol.send(event)
            event = transport.next() if begin is None else None
    except StopIteration as closed:
        return closed.value


def family_exchange(journal, config, reservation, proc, transport, path_receipts, stages, diagnostic,
                    temporary, stack, family):
    raw, plan = family
    observer = transport.observer
    parent = transport.sock
    deadline = transport.deadline
    digest = sha(raw)
    transport.send(raw)
    authority = {"planSHA": digest}
    catalog_rows = None
    collection_row = None
    if "ordered" in config:
        group, catalog_rows, catalog_sha, schedule_version = ordered_group_version(config)
        authority.update(catalogSHA=catalog_sha, theme=group["theme"], states=group["states"])
        if schedule_version == 2:
            collection_row, = catalog_rows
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
    while (event := (yield)) is not None:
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
        row = catalog_rows[len(prefix)] if catalog_rows is not None else None
        imports = row["imports"] if row is not None else item["ordinal"] == 2
        raw_expected = row["raw"] if row is not None else None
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
            d2_expected = (ordered_d2_expectation(item, row, digest, proc.pid)
                           if row is not None and not config["offline"] else None)
            observer.begin(occurrence, state, raw_expected, d2_expected)
            observer.family_import = imports
            if row is not None:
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
            owner = detail["ordered"]["raw"] if row is not None else None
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
            if observer.draw_intervals is not None:
                witness = observer.draw_intervals[occurrence]
                start = witness["firstDestinationAck"]
                end = witness["secondReadRequest"]
                destinations = [r for r in segment if r["action"] == "capture-destination"]
                reads = [r for r in segment if r["action"] == "capture-read"]
                need(start["index"] == destinations[0]["index"] and end["index"] == reads[1]["index"]
                     and start["monotonicNS"] < end["monotonicNS"], "invalid draw interval path receipts")
            reply = "observed"
        else:
            raise Invalid("unexpected family event " + str(kind))
        need(not transport.pending and not select.select([parent], [], [], 0)[0], "premature family frame before barrier")
        observer.permission()
        check_interruption()
        remaining(deadline)
        if (config["offline"] and config.get("fault") in
                ("family-withhold-observed", "family-withhold-tampered", "family-withhold-cancelled")
                and reply == "observed" and item["ordinal"] == 2):
            proof = digest_fact(path_receipts)
            need(current == receipts(journal, reservation, proc.pid, path_receipts), "changed receipts at controlled stop")
            if config["fault"] == "family-withhold-cancelled":
                with owned_transition():
                    signal.raise_signal(signal.SIGTERM)
            raise FamilyObservationWithheld(current, proof)
        if reply == "begin":
            yield item["ordinal"]
            if "drawHelperRoot" in config:
                # A paired draw can wait at this barrier before it is granted.
                check_draw_helpers(config, draw_helper_index(config))
                check_interruption()
        transport.send(frame({"reply": reply, "seq": sequence, "planSHA": digest, "pid": proc.pid,
                              "generation": plan["generation"], "occurrence": occurrence}), occurrence)
        if reply == "archive-observed":
            observer.family_archive = archive
        if reply == "observed":
            if observer.draw_intervals is not None:
                diagnostic["active"]["drawInterval"] = observer.draw_intervals[occurrence]
            prefix.append(occurrence)
            stages.append((output, state, occurrence, facts, {"setup": {"directories": bindings}}, detail["sample"]))
            diagnostic["actual"].append(diagnostic["active"])
            diagnostic["active"] = observer.active = None
            ready_count = len(current)
        if reply == "begin" and observer.draw_intervals is not None:
            stamp = {"ordinal": item["ordinal"], "occurrence": occurrence, "pid": proc.pid, "planSHA": digest,
                     "monotonicNS": time.monotonic_ns()}
            diagnostic["begins"].append(stamp)
            journal.observe("draw-begin", stamp, occurrence)
    return terminal, ready_count, collection_row


def guard_log(path, config):
    raw = read(path, empty=False).decode("utf-8", "strict")
    if config["offline"]:
        need(raw == "offline immediate preflight passed\n", "changed offline guard log")
    else:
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


def unequal_samples(terminal, helper_log, segment, reservation, capture_digests, row):
    state = row["state"]
    first = terminal["first"]
    timing = re.fullmatch(re.escape(state + ": snapshot readiness comparing samples at ") + r"([0-9]+)" +
                          re.escape(" ns: captures differ (last difference: guarded PNG bytes differ)"), first["reason"])
    if first["phase"] != "draw" or terminal["secondary"] or timing is None or row["imports"]:
        return None
    log = lines(helper_log)
    events = [line for line in log if line.startswith(("◇ ", "✘ ", "✔ ", *SKIPS))]
    issue = re.escape(f"✘ Test {TEST} recorded an issue at ")
    location = r":[1-9][0-9]*:[1-9][0-9]*: "
    failure = f"↳ {state}: snapshot failed, run stopped: " + first["reason"].removeprefix(state + ": ")
    if not (len(events) == 8 and re.fullmatch(issue + r"SnapshotSupport\.swift" + location + "Issue recorded", events[3])
            and log[log.index(events[3]) + 1] == failure
            and [line for line in log if ": snapshot failed, run stopped: " in line] == [failure]
            and re.fullmatch(issue + r"SnapshotBatteryWorker\.swift" + location +
                             re.escape("Caught error: draw: " + first["reason"]), events[4])
            and all(line.endswith(" with 2 issues.") for line in events[-3:])):
        return None
    try:
        need(len(segment) == (9 if row["raw"] else 7), "wrong stopped occurrence path receipt count")
        validation(segment[0], "validate-home", reservation, reservation["out"]["path"])
        if row["raw"]:
            created, removed = segment[1], segment[-1]
            need(created["action"] == "raw-create" and removed["action"] == "raw-remove"
                 and created["result"]["status"] == removed["result"]["status"] == "ok"
                 and created["actual"] == removed["actual"] and not os.path.lexists(removed["actual"]["path"]),
                 "stopped occurrence Raw path cleanup differs")
            segment = segment[2:-1]
        else:
            segment = segment[1:]
        facts = []
        directories = []
        for i in (0, 3):
            directories.append(capture_group(segment[i:i + 3], reservation))
            claim = segment[i + 1]["actual"]
            proof = capture_digests.get(claim["path"])
            need(proof is not None and all(proof[key] == claim[key] for key in ("path", "device", "inode", "length")),
                 "stopped occurrence capture proof differs from receipt")
            facts.append(proof)
        need(directories[0] != directories[1] and facts[0]["sha256"] != facts[1]["sha256"],
             "stopped occurrence does not prove two unequal captures")
    except Invalid:
        return None
    return {"elapsedNS": int(timing[1]), "captures": facts}


def verify_family_exit(config, reservation, raw, log, terminal, used, path_rows, observer, stages, diagnostic):
    helper_log = read(log)
    complete = terminal["result"] == "complete"
    if complete:
        need(raw == 0 and len(path_rows) == used == observer.index and not observer.children
             and not diagnostic["cleanupLog"], "family helper exit or cleanup evidence differs")
        worker_log(helper_log, stages, config["envLines"], "ordered" in config)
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
    return helper_log


def close_family(journal, config, reservation, proc, raw, log, terminal, used, path_rows, observer,
                 stages, stages_closed, diagnostic, deadline, authority, collection_row, *, allow_pairs, pair_retired=False):
    helper_log = verify_family_exit(config, reservation, raw, log, terminal, used, path_rows, observer, stages, diagnostic)
    complete = terminal["result"] == "complete"
    paired = False
    protected = "protectedComparison" in config
    if not protected and allow_pairs and complete and config["offline"] is False and "ordered" in config:
        _, _, _, version, limit = _ordered_inputs(config)
        paired = version == 1 and limit == 12
    close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority, paired=paired,
                        batches=protected and allow_pairs and complete and pair_retired)
    active = diagnostic["active"]
    if (collection_row is not None and not complete and raw == 1 and not diagnostic["cleanupLog"]
            and active is not None and active["state"] == collection_row["state"] and "ready" not in active
            and not diagnostic["prefix"] and not diagnostic["actual"] and observer.active == active["occurrence"]
            and observer.closed and not observer.pending and observer.removing is None and not observer.path_failure
            and observer.actions == ["validate-home"] and used == 2):
        proof = unequal_samples(terminal, helper_log, path_rows[used:], reservation, observer.capture_digests, collection_row)
        if proof is not None:
            temp = reservation["temp"]
            info = validate_fd(observer.held["temp"], temp["path"], True)
            need((info.st_dev, info.st_ino) == (temp["device"], temp["inode"]) and not os.listdir(observer.held["temp"]),
                 "stopped occurrence temporary directory changed or retained residue")
            authority.verify_home()
            diagnostic["unequalSamples"] = proof


def verify_family_originals(journal, facts, phase_records):
    need([directory_fact(p["path"]) for p in phase_records["setup"]["directories"]] ==
         phase_records["setup"]["directories"], "replaced family directory chain before comparison")
    need([journal.binding(p["role"], journal.root / p["path"]) for p in facts] == facts,
         "replaced family original before comparison")


def occurrence_output(plan, item):
    return Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / item["occurrence"]


def batch_descriptor(config, reservation, plan, ordinal, output, originals):
    need(config["groupIndex"] in (1, 4, 2, 5) and type(ordinal) is int
         and 1 <= ordinal < len(plan["items"]) and len(originals) == 2,
         "batch outside adjacent paired-family plan")
    items = plan["items"][ordinal - 1:ordinal + 1]
    states = [literal_state(item["state"]) for item in items]
    need(len(set(states)) == len({item["occurrence"] for item in items}) == 2, "duplicate batch member")
    return {"version": 1, "inputSHA": config["inputSHA"], "run": plan["run"], "launch": plan["launch"],
            "group": config["groupIndex"], "generation": plan["generation"], "planSHA": reservation["planSHA"],
            "destination": str(output), "members": [dict(item, originals=facts)
            for item, facts in strict_zip(items, originals)]}


def batch_rendered(states):
    return ("".join(state + "\tok\n" for state in states) + comparison_footer(states)).encode()


def batch_member_facts(journal, plan, item, originals, directories):
    source = occurrence_output(plan, item)
    state = literal_state(item["state"])
    files = (("png", source / "current" / (state + ".png")),
             ("rendered.tsv", source / "rendered.tsv"), ("timing.txt", source / "timing.txt"))
    need([journal.binding(role, path) for role, path in files] == originals
         and [directory_fact(d["path"]) for d in directories] == directories,
         "batch family original files or directories changed")
    with directory(source) as parent, directory(source / "current") as current:
        need(set(os.listdir(parent)) == {"current", "rendered.tsv", "timing.txt"}
             and os.listdir(current) == [state + ".png"], "unexpected batch original directory membership")
        with opened_member(current, files[0][1]) as (fd, observed):
            original = originals[0]
            need((observed["device"], observed["inode"], observed["length"]) ==
                 (original["device"], original["inode"], original["length"]), "batch original replaced before header read")
            return png_dimensions(fd)


def copy_batch_original(journal, original, destination):
    source = journal.root / original["path"]
    with directory(source.parent) as parent:
        with opened_member(parent, source) as (fd, observed):
            need((observed["device"], observed["inode"], observed["length"]) ==
                 (original["device"], original["inode"], original["length"]), "batch original replaced before copy")
            digest = hashlib.sha256()
            offset = 0
            with destination.open("xb") as sink:
                while offset < observed["length"]:
                    block = os.pread(fd, min(256 * 1024, observed["length"] - offset), offset)
                    need(block and sink.write(block) == len(block), "short batch original copy")
                    digest.update(block)
                    offset += len(block)
            need(not os.pread(fd, 1, offset) and digest.hexdigest() == original["sha256"],
                 "batch copy source differs from original")
    copy = journal.binding("comparison-copy", destination)
    need(copy["length"] == original["length"] and copy["sha256"] == original["sha256"]
         and (copy["device"], copy["inode"]) != (original["device"], original["inode"]),
         "batch copy bytes or independence differ")
    return copy


def stage_comparison_batch(journal, config, pair, actual):
    root = journal.root
    reservation = journal.work["reservation"]
    _, plan = family_plan(root, reservation, config)
    ordinal = actual[pair[0][2]]["ordinal"]
    comparisons = root / "comparisons"
    if not os.path.lexists(comparisons):
        private_dir(comparisons)
    output = private_dir(comparisons / str(ordinal))
    current = private_dir(output / "current")
    originals = [stage[3] for stage in pair]
    original_dirs = [stage[4]["setup"]["directories"] for stage in pair]
    descriptor = batch_descriptor(config, reservation, plan, ordinal, output, originals)
    members = descriptor["members"]
    need([(stage[2], stage[1]) for stage in pair] == [(m["occurrence"], m["state"]) for m in members],
         "batch does not match adjacent plan entries")
    states = [item["state"] for item in members]
    pixels = [actual[item["occurrence"]]["ready"]["geometry"]["pixels"] for item in members]
    directories = [directory_fact(path, private=True) for path in (root, comparisons, output, current)]
    for stage in pair:
        verify_family_originals(journal, stage[3], stage[4])
    copies = [copy_batch_original(journal, facts[0], current / (state + ".png"))
              for state, facts in strict_zip(states, originals)]
    for stage in pair:
        verify_family_originals(journal, stage[3], stage[4])
    write(output / "descriptor.json", frame(descriptor))
    write(output / "rendered.tsv", batch_rendered(states))
    record = {"ordinal": ordinal, "directories": directories, "originalDirectories": original_dirs,
              "pixels": pixels, "copies": copies, "descriptor": journal.binding("descriptor.json", output / "descriptor.json"),
              "rendered": journal.binding("rendered.tsv", output / "rendered.tsv")}
    return output, frame(record)


def verify_comparison_batch(journal, config, output, batch, *, log_fd=None, complete=False):
    need("protectedComparison" in config, "batch outside protected comparison authority")
    frozen = parse(batch)
    fields(frozen, "ordinal directories originalDirectories pixels copies descriptor rendered")
    root, reservation = journal.root, journal.work["reservation"]
    ordinal = frozen["ordinal"]
    need(type(ordinal) is int and output == root / "comparisons" / str(ordinal), "changed batch output reservation")
    current = output / "current"
    need([directory_fact(path, private=True) for path in (root, output.parent, output, current)] == frozen["directories"],
         "replaced comparison batch directory")
    names = {"current", "descriptor.json", "rendered.tsv"}
    if log_fd is not None or complete:
        names.add("compare.log")
    if complete:
        names.update(("diff", "results.tsv"))
    need(set(os.listdir(output)) == names, "unexpected comparison batch output")
    if log_fd is not None:
        need(validate_fd(log_fd, output / "compare.log", False).st_size == 0, "comparison batch log is not newly empty")
    _, plan = family_plan(root, reservation, config)
    data, pin = file_fact(output / "descriptor.json", relative=root, private_mode=0o600)
    need(dict(pin, role="descriptor.json") == frozen["descriptor"], "changed comparison descriptor")
    descriptor = parse(data)
    originals = [item["originals"] for item in descriptor["members"]]
    need(data == frame(batch_descriptor(config, reservation, plan, ordinal, output, originals)),
         "comparison descriptor does not match frozen plan")
    states = [item["state"] for item in descriptor["members"]]
    need(set(os.listdir(current)) == {state + ".png" for state in states}, "unexpected comparison batch copies")
    pixels = [batch_member_facts(journal, plan, item, item["originals"], directories)
              for item, directories in strict_zip(descriptor["members"], frozen["originalDirectories"])]
    need([list(size) for size in pixels] == frozen["pixels"], "batch geometry differs from original ready images")
    with protection(config) as view:
        references = protected_references(config, view, states, read_dimensions=True)
    need(all(math.prod(size) <= 10_000_000 for size in [*pixels, *references.values()]), "comparison batch exceeds small-image bound")
    copies = [journal.binding("comparison-copy", current / (state + ".png")) for state in states]
    need(copies == frozen["copies"] and all((copy["length"], copy["sha256"]) == (facts[0]["length"], facts[0]["sha256"])
         for copy, facts in strict_zip(copies, originals)), "batch copies differ from retained originals")
    separate = {(fact["device"], fact["inode"]) for fact in [*copies, *(facts[0] for facts in originals)]}
    need(len(separate) == 4, "batch copies are aliased")
    rendered, rendered_fact = file_fact(output / "rendered.tsv", relative=root, private_mode=0o600)
    need(rendered == batch_rendered(states) and dict(rendered_fact, role="rendered.tsv") == frozen["rendered"],
         "changed batch rendered input")
    need([directory_fact(path, private=True) for path in (root, output.parent, output, current)] == frozen["directories"]
         and set(os.listdir(output)) == names and set(os.listdir(current)) == {state + ".png" for state in states},
         "comparison batch layout changed during validation")
    return descriptor


def batch_sizes(config, actual):
    states = [literal_state(item["state"]) for item in actual]
    with protection(config) as view:
        references = protected_references(config, view, states, read_dimensions=True)
    small = []
    for item in actual:
        pixels = item["ready"]["geometry"]["pixels"]
        need(type(pixels) is list and len(pixels) == 2 and all(type(n) is int and n > 0 for n in pixels),
             "invalid original comparison dimensions")
        reference = references.get(item["state"])
        small.append(math.prod(pixels) <= 10_000_000 and (reference is None or math.prod(reference) <= 10_000_000))
    return small


def native_batch_result(journal, config, output, batch, log):
    descriptor = verify_comparison_batch(journal, config, output, batch, complete=True)
    frozen = parse(batch)
    states = [item["state"] for item in descriptor["members"]]
    data, results = file_fact(output / "results.tsv", relative=journal.root)
    compared = comparison_rows(data, states, ["Tests/Snapshots/" + state + ".png" in config["references"]
                                               for state in states])
    mask_names = [state + ".png" for state, (_, verdict) in strict_zip(states, compared) if verdict == "CHANGED"]
    logfile = journal.binding("compare.log", output / "compare.log")
    need({key: logfile[key] for key in ("path", "device", "inode")} == log, "comparison batch log was replaced")
    artifacts = [frozen["descriptor"], frozen["rendered"], *frozen["copies"], logfile, dict(results, role="results.tsv")]
    diff = output / "diff"
    with directory(diff) as fd:
        need(set(os.listdir(fd)) == set(mask_names), "wrong batch comparison mask membership")
        for state, pixels in strict_zip(states, frozen["pixels"]):
            path = diff / (state + ".png")
            if path.name not in mask_names:
                continue
            image, mask = file_fact(path, relative=journal.root)
            need(list(png_structure(image)) == pixels, "batch mask dimensions differ")
            artifacts.append(dict(mask, role="mask"))
        need(set(os.listdir(fd)) == set(mask_names), "changed batch comparison mask membership")
    return descriptor, compared, artifacts


def comparison_reference(row, verdict):
    return {"status": 0, "row": row.decode().rstrip("\n").split("\t"), "verdict": verdict}


def close_comparison_batch(journal, config, pair, actual, stages_closed, deadline, authority):
    output, batch = stage_comparison_batch(journal, config, pair, actual)
    proc = None
    failure = None

    def register(occurrence, process):
        nonlocal proc
        need(occurrence is None, "shared comparator assigned an occurrence")
        proc = process

    try:
        with owned_transition():
            proc, deadline = start_comparison(journal, config, output, deadline, authority, None, register, batch=batch)
        check_interruption()
        code = reap(journal, proc, "comparator", deadline)
        batch_id = proc.engine_batch_id
        descriptor, compared, artifacts = comparison_result(journal, config, output, None, None, proc, code, batch=batch)
        need(sha(frame(descriptor)) == batch_id, "comparison batch changed after launch")
        for fact in artifacts:
            need(journal.artifact(fact["role"], journal.root / fact["path"], batch_id=batch_id) == fact,
                 "changed shared comparison artifact")
        journal.close(artifacts, batch_id=batch_id)
        links = []
        for row, ((_, _, occurrence, facts, phases, _), (native, verdict)) in enumerate(strict_zip(pair, compared), 1):
            verify_family_originals(journal, facts, phases)
            link = {"batchID": batch_id, "pid": proc.pid, "row": row}
            journal.close(facts, occurrence)
            stages_closed.add(occurrence)
            journal.witness("comparison-link", link, occurrence)
            links.append((link, native, verdict))
    except BaseException as exc:
        failure = exc
        raise
    finally:
        cleanup = []
        with owned_transition():
            if proc is not None and not getattr(proc, "engine_exit_attempted", False):
                try:
                    finish_owned(journal, proc, "comparator", None, failure)
                except (OSError, Invalid, ValueError, subprocess.SubprocessError) as exc:
                    cleanup.append(str(exc))
            try:
                comparison_originals(journal, output, None, batch=batch)
            except (OSError, Invalid, ValueError) as exc:
                cleanup.append(str(exc))
        if cleanup:
            message = "; ".join(cleanup)
            if failure is not None:
                message = str(failure) + "; comparison cleanup: " + message
            raise Invalid(message) from failure
    check_interruption()
    # Both members become visible only after all native, artifact and process evidence passes.
    for (_, _, occurrence, facts, _, _), (link, native, verdict) in strict_zip(pair, links):
        actual[occurrence].update(originals=facts, comparison=link, reference=comparison_reference(native, verdict))


def comparison_closure(freeze, actual, seal):
    config = freeze["config"]
    reservation, = freeze["reservations"]
    work = {"root": freeze["root"], "observation": freeze["observation"], "run": freeze["run"],
            "reservation": reservation}
    journal = Journal(work, reservation["launch"])
    _, plan = family_plan(journal.root, reservation, config)
    items = plan["items"]
    need(len(actual) == len(items) and all(all(member.get(key) == value for key, value in item.items())
                                          for member, item in strict_zip(actual, items)),
         "comparison closure does not cover the ordered plan")
    output_root = Path(plan["out"])
    for name in (plan["run"], plan["generation"], "1"):
        with directory(output_root) as fd:
            need(os.listdir(fd) == [name], "surplus family comparison output directory")
        output_root /= name
    with directory(output_root) as fd:
        need(set(os.listdir(fd)) == {item["occurrence"] for item in items}, "surplus or missing comparison occurrence directory")
    witness = rows(journal.root / "witness.jsonl")
    external = rows(journal.obs / "journal.jsonl")
    need(all(entry["seq"] == pos and entry["launch"] == plan["launch"] for pos, entry in enumerate(witness, 1))
         and all(entry["index"] == pos and entry["launch"] == plan["launch"] and entry["run"] == plan["run"]
                 for pos, entry in enumerate(external, 1)), "comparison journal or witness sequence differs")

    def event(entry):
        return entry["kind"], entry["occurrence"], entry["data"]

    helpers = [event(entry) for entry in witness if entry["kind"] in ("spawn", "exit")
               and entry["data"].get("role") == "helper"]
    need([(kind, owner) for kind, owner, _ in helpers] == [("spawn", None), ("exit", None)]
         and "batchID" not in helpers[0][2], "extra or incomplete helper process evidence")
    helper_pid = helpers[0][2]["pid"]
    need(type(helper_pid) is int and helper_pid > 0
         and helpers[1][2] == {"role": "helper", "pid": helper_pid, "status": status(0)},
         "helper retirement differs from spawn")
    paired = config["groupIndex"] in (1, 4, 2, 5)
    retirement = [event(entry) for entry in external if entry["kind"] == "draw-retired"]
    if paired:
        need(len(retirement) == 1 and retirement[0][1] is None, "missing or surplus paired retirement evidence")
        retired = retirement[0][2]
        fields(retired, "pid planSHA monotonicNS")
        need(retired["pid"] == helper_pid and retired["planSHA"] == reservation["planSHA"]
             and type(retired["monotonicNS"]) is int and retired["monotonicNS"] > 0,
             "paired retirement differs from helper or plan")
    else:
        need(not retirement, "unexpected paired retirement evidence")
    spawns = iter(entry["data"] for entry in witness if entry["kind"] == "spawn"
                  and entry["data"].get("role") == "comparator")
    file_pins = {f["path"]: f for f in seal["files"]}
    directory_pins = {d["path"]: d for d in seal["directories"]}
    need(len(file_pins) == len(seal["files"]) and len(directory_pins) == len(seal["directories"]),
         "duplicate comparison seal entries")
    expected_compare_files = set()
    expected_batches = set()
    original_events = []
    comparison_events = []

    def sealed(facts):
        for fact in facts:
            path = str(journal.root / fact["path"])
            need(file_pins.get(path) == dict({key: value for key, value in fact.items() if key != "role"}, path=path),
                 "comparison artifact differs from recursive seal")

    def member_closure(member, item, files, compared):
        occurrence = item["occurrence"]
        native, verdict = compared
        need(member["reference"] == comparison_reference(native, verdict) and member["originals"] == files,
             "comparison occurrence provenance differs from actual files or native row")
        original_events.extend(("artifact", occurrence, fact) for fact in files[:3])
        comparison_events.append(("close", occurrence, {"artifacts": files}))
        sealed(files)

    def available(facts, occurrence, batch_id=None):
        comparison_events.extend(("available-original", occurrence, batch_event({
            "role": fact["role"], "path": str(journal.root / fact["path"]), "proof": fact, "error": None}, batch_id))
                                 for fact in facts)

    small = batch_sizes(config, actual) if paired else [False] * len(items)
    index = 0
    while index < len(items):
        use_batch = index + 1 < len(items) and small[index] and small[index + 1]
        item = items[index]
        occurrence = None if use_batch else item["occurrence"]
        output = (journal.root / "comparisons" / str(item["ordinal"]) if use_batch else occurrence_output(plan, item))
        spawn_record = next(spawns, None)
        need(spawn_record is not None, "missing comparator spawn")
        pid = spawn_record["pid"]
        need(type(pid) is int and pid > 0, "invalid comparator process identity")
        expected_spawn = {"role": "comparator", "pid": pid, "cwd": config["cwd"],
                          "argv": [config["comparator"], "snap-compare", "--out", str(output),
                                   "--ref", config["cwd"] + "/Tests/Snapshots"],
                          "environment": config["comparisonEnvironment"], "executable": config["comparator"],
                          "executableSHA": config["pins"][config["comparator"]]["sha256"], "bundleSHA": None}
        if use_batch:
            frozen = spawn_record["reservation"]
            descriptor, compared, artifacts = native_batch_result(journal, config, output, frame(frozen), spawn_record["log"])
            batch_id = sha(frame(descriptor))
            expected_spawn.update(batchID=batch_id, reservation=frozen, log=spawn_record["log"], passFDs=[])
            expected_batches.add((batch_id, output))
            need(all(directory_pins.get(d["path"]) == d for d in frozen["directories"]),
                 "shared comparison directories differ from closure")
            sealed(artifacts)
            comparison_events.extend((
                ("spawn", None, expected_spawn),
                ("exit", None, batch_event({"role": "comparator", "pid": pid, "status": status(0)}, batch_id)),
                ("compare", None, batch_event({"pid": pid, "status": status(0)}, batch_id))))
            comparison_events.extend(("artifact", None, batch_event(fact, batch_id)) for fact in artifacts)
            comparison_events.append(("close", None, {"batchID": batch_id, "artifacts": artifacts}))
            for row, (member, expected, bound, native) in enumerate(zip(actual[index:index + 2], items[index:index + 2],
                                                                         descriptor["members"], compared), 1):
                link = {"batchID": batch_id, "pid": pid, "row": row}
                need(member["comparison"] == link and member["ready"]["geometry"]["pixels"] == frozen["pixels"][row - 1]
                     and member["ready"]["bindings"] == frozen["originalDirectories"][row - 1]
                     and all(directory_pins.get(d["path"]) == d for d in frozen["originalDirectories"][row - 1]),
                     "wrong occurrence comparison batch link or original binding")
                member_closure(member, expected, bound["originals"], native)
                comparison_events.append(("comparison-link", expected["occurrence"], link))
            descriptor_fact, rendered_fact, first_copy, second_copy, log_fact, results_fact, *masks = artifacts
            available([results_fact, log_fact, descriptor_fact, rendered_fact, first_copy, second_copy,
                       *sorted(masks, key=lambda fact: fact["path"].encode())], None, batch_id)
            index += 2
        else:
            state = item["state"]
            member = actual[index]
            need("comparison" not in member and set(os.listdir(output)) ==
                 {"current", "rendered.tsv", "timing.txt", "diff", "results.tsv", "compare.log"},
                 "wrong singleton occurrence comparison layout")
            native = result_row(read(output / "results.tsv"), state, "Tests/Snapshots/" + state + ".png" in config["references"])
            mask_names = [state + ".png"] if native[1] == "CHANGED" else []
            with directory(output / "diff") as fd:
                need(os.listdir(fd) == mask_names, "wrong singleton closure mask membership")
            with directory(output / "current") as fd:
                need(os.listdir(fd) == [state + ".png"], "wrong singleton closure current membership")
            paths = [("png", "current/" + state + ".png"), ("rendered.tsv", "rendered.tsv"), ("timing.txt", "timing.txt")]
            paths.extend((name, name) for name in COMPARISON_FILES[:2])
            paths.extend(("mask", "diff/" + name) for name in mask_names)
            files = [journal.binding(role, output / path) for role, path in paths]
            artifacts = files[3:]
            comparison_events.extend((
                ("spawn", occurrence, expected_spawn),
                ("exit", occurrence, {"role": "comparator", "pid": pid, "status": status(0)})))
            available(artifacts[:2], occurrence)
            comparison_events.append(("compare", occurrence, {"pid": pid, "status": status(0)}))
            comparison_events.extend(("artifact", occurrence, fact) for fact in artifacts)
            member_closure(member, item, files, native)
            index += 1
        expected_compare_files.update(str(journal.root / fact["path"]) for fact in artifacts)
    draw_artifacts = []
    for role, path in (("guard.log", "guards/" + plan["launch"] + ".log"), ("swift-test.log", "swift-test.log")):
        fact = file_pins.get(str(journal.root / path))
        need(fact is not None, "missing draw log in comparison seal")
        draw_artifacts.append(dict(fact, path=path, role=role))
    draw_events = [("artifact", None, fact) for fact in draw_artifacts] + [("close", None, {"artifacts": draw_artifacts})]
    external_only = {"available-original", "draw-retired"}
    expected_lifecycle = [helpers[0], *original_events, helpers[1], *retirement, *comparison_events]
    witnessed = [entry for entry in expected_lifecycle if entry[0] not in external_only]
    for stream, ordered in ((witness, witnessed), (external, expected_lifecycle)):
        draw = []
        lifecycle = []
        for entry in stream:
            kind, _, data = record = event(entry)
            if record in draw_events:
                draw.append(record)
            elif kind in ("spawn", "exit", "compare", "artifact", "close", "comparison-link") or kind in external_only or "batchID" in data:
                lifecycle.append(record)
        need(draw == draw_events and lifecycle == ordered, "missing, surplus or misordered comparison lifecycle evidence")
    comparisons = journal.root / "comparisons"
    if expected_batches:
        with directory(comparisons) as fd:
            need(set(os.listdir(fd)) == {path.name for _, path in expected_batches}, "surplus comparison batch directory")
    else:
        need(not os.path.lexists(comparisons), "surplus comparison output root")
    actual_compare_files = {path for path in file_pins if Path(path).is_relative_to(journal.root)
                            and (Path(path).is_relative_to(comparisons)
                                 or Path(path).name in COMPARISON_FILES[:2] or Path(path).parent.name == "diff")}
    need(actual_compare_files == expected_compare_files, "unaccounted native comparison files in recursive seal")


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


def close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority, *, paired=False, batches=False):
    actual = {item["occurrence"]: item for item in diagnostic["actual"]}
    if paired:
        # family_ready and rendered already bound these pixel dimensions to each original PNG.
        small = [math.prod(actual[stage[2]]["ready"]["geometry"]["pixels"]) <= 10_000_000 for stage in stages]
    if batches:
        need(config["groupIndex"] in (1, 4, 2, 5) and len(stages) == len(ordered_group(config)[0]["states"]),
             "batch comparison requires a complete retired paired group")
        small = batch_sizes(config, [actual[stage[2]] for stage in stages])
    index = 0
    while index < len(stages):
        if (paired or batches) and index + 1 < len(stages) and small[index] and small[index + 1]:
            pair = stages[index:index + 2]
            if batches:
                close_comparison_batch(journal, config, pair, actual, stages_closed, deadline, authority)
            else:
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


def close_withheld_family(journal, config, reservation, proc, observer, withheld, path_rows, receipt_path,
                          stages, stages_closed, diagnostic, deadline, authority):
    check_interruption()
    remaining(deadline)
    need(proc.returncode is not None and proc.engine_exit_attempted and not group_members(proc.pid),
         "family helper teardown unproved after controlled stop")
    need(path_rows == withheld.receipts and len(path_rows) == observer.index
         and digest_fact(receipt_path) == withheld.proof and not observer.children and not observer.actions
         and not observer.path_failure, "changed path receipts after controlled family stop")
    temp = reservation["temp"]
    info = validate_fd(observer.held["temp"], temp["path"], True)
    need((info.st_dev, info.st_ino) == (temp["device"], temp["inode"]) and not os.listdir(observer.held["temp"]),
         "changed or nonempty family temporary directory after controlled stop")
    authority.verify_home()
    for path, proof in config["pins"].items():
        need(digest_fact(path) == proof, "changed family input after controlled stop " + path)
    _, plan = family_plan(journal.root, reservation, config)
    first, active, _ = plan["items"]
    need(len(stages) == len(diagnostic["actual"]) == 1 and diagnostic["prefix"] == [first["occurrence"]]
         and stages[0][2] == first["occurrence"] and diagnostic["actual"][0]["occurrence"] == first["occurrence"]
         and diagnostic["active"]["occurrence"] == active["occurrence"]
         and set(os.listdir(stages[0][0].parent)) == {first["occurrence"], active["occurrence"]},
         "unexpected acknowledged prefix after controlled family stop")
    close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority)


def start_draw(journal, reservation, config, preflight, authority, family, log, receipt_path, deadline, stack, artifacts,
               slots=None, register=None):
    root = journal.root
    worker = reservation["role"] == "worker"
    reservation_path = receipt_path.with_name(reservation["launch"] + ".reservation.json")
    if family:
        family_plan(root, reservation, config)
    need(frame(reservation) == read(reservation_path), "changed helper reservation input")
    held = check_reservation(reservation, stack, expect_empty=True)
    guard_log(preflight, config)
    journal.witness("guard", {"phase": "preflight", "reason": "recorded immediate preflight", "status": "0"})
    path = root / "guards" / (reservation["launch"] + ".log")
    write(path, read(preflight))
    artifacts.append(journal.artifact("guard.log", path))
    if worker:
        parent, child = socket.socketpair()
        stack.enter_context(parent)
        stack.enter_context(child)
    else:
        parent = child = None
    path_parent, path_child = socket.socketpair()
    stack.enter_context(path_parent)
    stack.enter_context(path_child)
    argv, env = reserved_argv(config["environment"], config, reservation, child.fileno() if worker else None, family)
    if family and config["offline"] and config.get("fault") == "family-wrong-marker":
        env["MACDASH_FAMILY_WORKER"] = "wrong-family-marker"
    passed = (READ_FD, WRITE_FD, PATH_FD) + ((child.fileno(),) if worker else ())
    observation = stack.enter_context(directory(journal.obs))
    receipt_input = os.open(receipt_path.name, os.O_RDONLY | NOFOLLOW, dir_fd=observation)
    stack.callback(os.close, receipt_input)
    validate_fd(receipt_input, receipt_path, False)
    with owned_transition():
        try:
            with contextlib.ExitStack() as copies:
                reservation_input = os.open(reservation_path.name, os.O_RDONLY | NOFOLLOW, dir_fd=observation)
                copies.callback(os.close, reservation_input)
                receipt_output = os.open(receipt_path.name, os.O_WRONLY | os.O_APPEND | NOFOLLOW, dir_fd=observation)
                copies.callback(os.close, receipt_output)
                sources = (reservation_input, receipt_output, path_child.fileno())
                if slots is not None:
                    slots.release()
                for source, target in zip(sources, passed[:3]):
                    descriptor_copy(source, target)
                    copies.callback(os.close, target)
                passed_paths(passed, sources, (reservation_path, receipt_path), child)
                journal.observe("passed-descriptors", {"fds": list(passed)})
                def register_helper(_occurrence, proc):
                    register(proc, parent, path_parent)

                proc = spawn(journal, config, "helper", argv, env, log, deadline, authority, passed,
                             worker_socket=child, paths=(sources, (reservation_path, receipt_path)),
                             register=register_helper if register is not None else None, family=family)

                if register is None:
                    def close_helper():
                        if not getattr(proc, "engine_exit_attempted", False):
                            finish_owned(journal, proc, "helper", None, sys.exc_info()[1])

                    stack.callback(close_helper)
                path_child.close()
                if worker:
                    child.close()
        finally:
            if slots is not None and not slots.held:
                slots.hold()
    observer = PathObserver(journal, path_parent, receipt_input, receipt_path, reservation, held,
                            proc.pid, deadline, stack, config.get("fault") if config["offline"] else None)
    return proc, parent, observer


def launch_draw(work, reservation, config, preflight, authority, family=False):
    journal = Journal(work, reservation["launch"])
    root = journal.root
    worker = reservation["role"] == "worker"
    output = Path(reservation["out"]["path"])
    log = root / "swift-test.log" if worker else output / "swift-test.log"
    prefix = journal.obs / reservation["launch"]
    receipt_path = prefix.with_suffix(".receipts.jsonl")
    deadline = work["deadlineNS"] / 1_000_000_000
    if config["offline"] and config.get("fault") == "helper-timeout" and not worker:
        deadline = min(deadline, deadline_now() + 0.4)
    error = None
    withheld = None
    terminal = None
    raw = None
    stages = []
    artifacts = []
    stages_closed = set()
    diagnostic = {"prefix": [], "active": None, "actual": [], "cleanupLog": []}
    with contextlib.ExitStack() as stack:
        proc, parent, observer = start_draw(journal, reservation, config, preflight, authority, family, log,
                                            receipt_path, deadline, stack, artifacts)
        path_parent = observer.sock
        try:
            check_interruption()
            if worker:
                if family:
                    terminal, used, collection_row = family_protocol(journal, config, reservation, proc, parent, deadline,
                                                                     receipt_path, stages, observer, diagnostic,
                                                                     observer.held["temp"], stack)
                else:
                    terminal, used = worker_protocol(journal, config, reservation, proc, parent, deadline, receipt_path,
                                                     stages, observer)
                if terminal is None and not observer.closed:
                    ready, _, _ = select.select([path_parent], [], [], 0)
                    if ready:
                        if path_parent.recv(1, socket.MSG_PEEK) == b"":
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
                if endpoint is None:
                    continue
                with contextlib.suppress(OSError):
                    endpoint.shutdown(socket.SHUT_RDWR)
            if isinstance(exc, subprocess.TimeoutExpired) or error == "path observer or worker channel timed out":
                error = "helper timed out"
            try:
                finish_owned(journal, proc, "helper", None, exc)
            except Invalid as cleanup:
                error = str(cleanup)
            else:
                if isinstance(exc, FamilyObservationWithheld):
                    withheld = exc
            raw = proc.returncode
        if error is None and not worker and raw != 0:
            error = "control helper returned " + status(raw)
            journal.observe("collection-error", {"reason": error})
        if error is None and worker and terminal is None:
            error = "worker EOF without a terminal"
            journal.observe("collection-error", {"reason": error})
        cleanup_errors = []
        try:
            artifacts.append(journal.artifact("swift-test.log", log))
            if family:
                diagnostic["cleanupLog"] = [line for line in lines(read(log)) if line.startswith(
                    ("IPHONE-CLEANUP ", "SNAPSHOT-CLEANUP ", "BATTERY-CLEANUP "))]
        except (Invalid, OSError, ValueError) as exc:
            cleanup_errors.append(str(exc))
            journal.observe("collection-error", {"reason": str(exc)})
        try:
            path_rows = receipts(journal, reservation, proc.pid, receipt_path)
            journal.observe("path-receipts", {"records": path_rows, "file": digest_fact(receipt_path, empty=True)})
            terminal_ok = terminal is not None and terminal["result"] == "complete"
            if error is None and family:
                close_family(journal, config, reservation, proc, raw, log, terminal, used, path_rows, observer,
                             stages, stages_closed, diagnostic, deadline, authority, collection_row,
                             allow_pairs=not cleanup_errors)
            elif withheld is not None and not cleanup_errors:
                close_withheld_family(journal, config, reservation, proc, observer, withheld, path_rows, receipt_path,
                                      stages, stages_closed, diagnostic, deadline, authority)
            elif error is not None and family and "ordered" in config and stages and not cleanup_errors:
                close_family_prefix(journal, config, stages, stages_closed, diagnostic, deadline, authority)
            elif error is None and worker and terminal_ok:
                need(raw == 0 and len(path_rows) == used == observer.index and not observer.children,
                     "worker exit or additional path work after complete terminal")
                worker_log(read(log), stages, config["envLines"])
                need(set(os.listdir(stages[0][0].parent)) == {stage[0].name for stage in stages},
                     "unexpected worker attempt membership")
                need(not os.listdir(reservation["temp"]["path"]), "worker temporary residue")
                for stage, state, occurrence, facts, phase_records, _ in stages:
                    need([directory_fact(p["path"]) for p in phase_records["setup"]["directories"]] ==
                         phase_records["setup"]["directories"], "replaced stage chain before comparator")
                    need([journal.binding(p["role"], root / p["path"]) for p in facts] == facts,
                         "replaced staged artifact before comparator")
                    facts.extend(compare(journal, config, stage, state, deadline, authority, occurrence))
                    journal.close(facts, occurrence)
                    stages_closed.add(occurrence)
            elif error is None and worker:
                need(terminal is not None and terminal["result"] == "stopped" and 0 < raw != 69,
                     "worker EOF, exit or stop disagrees with terminal")
                for _, _, occurrence, facts, _, _ in stages:
                    journal.close(facts, occurrence)
                    stages_closed.add(occurrence)
            elif error is None:
                need(raw == 0, "control helper returned " + status(raw))
                control_log(read(log), reservation["state"], config["envLines"])
                control_receipts(path_rows, reservation)
                need(len(path_rows) == observer.index and not observer.children, "unobserved control path receipts")
                need(not os.listdir(reservation["temp"]["path"]), "control temporary residue")
                artifacts.extend(rendered(journal, output, reservation["state"], live=not config["offline"]))
                png = next(p for p in artifacts if p["role"] == "png")
                need([r["actual"]["length"] for r in path_rows if r["action"] == "capture-read"] == [png["length"]] * 2,
                     "control capture lengths disagree with original")
                artifacts.extend(compare(journal, config, output, reservation["state"], deadline, authority))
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
        result = {"pid": proc.pid, "helperExit": raw, "terminal": terminal,
                  "errors": ([error] if error else []) + cleanup_errors}
        if family:
            result["diagnostic"] = diagnostic
        return result


class PairedDraw:
    def __init__(self, job, authority, stack, deadline):
        self.job = job
        self.config, self.work = job["config"], job["work"]
        self.reservation = self.work["reservation"]
        self.authority = authority
        self.stack = stack
        self.journal = Journal(self.work, self.reservation["launch"])
        self.log = self.journal.root / "swift-test.log"
        self.receipt_path = self.journal.obs / (self.reservation["launch"] + ".receipts.jsonl")
        self.deadline = deadline
        self.endpoints = ()
        self.proc = self.transport = self.observer = self.protocol = None
        self.begin = self.terminal = self.used = self.retired = None
        self.reaped = self.close_attempted = False
        self.stages, self.artifacts, self.stages_closed = [], [], set()
        self.diagnostic = {"prefix": [], "active": None, "actual": [], "cleanupLog": [],
                           "starts": [], "begins": [], "retired": None}
        self.errors = []

    def register(self, proc, parent, path_parent):
        self.proc = proc
        self.endpoints = (parent, path_parent)

    def start(self, slots):
        remaining(self.deadline)
        family = family_plan(self.journal.root, self.reservation, self.config)
        proc, parent, self.observer = start_draw(self.journal, self.reservation, self.config, self.job["preflight"],
                                                 self.authority, True, self.log, self.receipt_path, self.deadline,
                                                 self.stack, self.artifacts, slots, self.register)
        self.observer.draw_intervals = {}
        self.transport = Transport(self.journal, parent, self.deadline, self.observer, family[1])
        self.protocol = family_exchange(self.journal, self.config, self.reservation, proc, self.transport,
                                        self.receipt_path, self.stages, self.diagnostic, self.observer.held["temp"],
                                        self.stack, family)
        next(self.protocol)

    def event(self, event):
        try:
            self.begin = self.protocol.send(event)
        except StopIteration as closed:
            self.terminal, self.used, _ = closed.value
            need(self.terminal is not None, "paired worker EOF without a terminal")
        if self.observer.terminal and self.observer.terminal["result"] == "stopped":
            raise Invalid("paired worker stopped: " + self.observer.terminal["first"]["reason"])
        if self.begin is not None:
            stamp = {"ordinal": self.begin, "occurrence": self.observer.active, "pid": self.proc.pid,
                     "planSHA": self.reservation["planSHA"], "monotonicNS": time.monotonic_ns()}
            self.diagnostic["starts"].append(stamp)
            self.journal.observe("draw-start-held", stamp, self.observer.active)

    def permission(self):
        transport = self.transport
        need(not transport.pending and not select.select([transport.sock], [], [], 0)[0],
             "paired worker sent premature data or EOF before begin")
        self.observer.permission()
        check_interruption()
        remaining(min(self.deadline, paired_cutoff(self.config) - PAIRED_TEARDOWN_SECONDS))

    def retire(self):
        need(not (group_members(self.proc.pid) - {self.proc.pid}), "paired helper leader exited before an owned descendant")
        with owned_transition():
            code = finish_group(self.proc, self.deadline)
            self.reaped = True
            record_exit(self.journal, self.proc, "helper")
        check_interruption()
        need(code == 0 and not getattr(self.proc, "engine_leader_first", False)
             and self.terminal is not None and self.terminal["result"] == "complete"
             and self.observer.terminal == self.terminal, "paired helper did not retire cleanly")
        self.prepare_close()
        info = validate_fd(self.observer.source, self.receipt_path, False)
        need(info.st_size == self.observer.offset and not self.observer.pending and self.observer.removing is None
             and not self.observer.actions, "unobserved paired path receipt tail")
        temp = self.reservation["temp"]
        info = validate_fd(self.observer.held["temp"], temp["path"], True)
        need((info.st_dev, info.st_ino) == (temp["device"], temp["inode"]) and not os.listdir(self.observer.held["temp"]),
             "paired temporary directory changed or retained residue")
        verify_family_exit(self.config, self.reservation, code, self.log, self.terminal, self.used,
                           self.path_rows, self.observer, self.stages, self.diagnostic)
        self.retired = time.monotonic_ns()
        self.diagnostic["retired"] = {"pid": self.proc.pid, "planSHA": self.reservation["planSHA"],
                                      "monotonicNS": self.retired}
        self.journal.observe("draw-retired", self.diagnostic["retired"])

    def prepare_close(self):
        self.close_attempted = True
        self.artifacts.append(self.journal.artifact("swift-test.log", self.log))
        self.diagnostic["cleanupLog"] = [line for line in lines(read(self.log)) if line.startswith(
            ("IPHONE-CLEANUP ", "SNAPSHOT-CLEANUP ", "BATTERY-CLEANUP "))]
        self.path_rows = receipts(self.journal, self.reservation, self.proc.pid, self.receipt_path)
        self.receipt_binding = digest_fact(self.receipt_path, empty=True)
        self.journal.observe("path-receipts", {"records": self.path_rows, "file": self.receipt_binding})

    def outcome(self):
        return {"pid": self.proc.pid if self.proc else None, "helperExit": self.proc.returncode if self.proc else None,
                "terminal": self.observer.terminal if self.observer else None,
                "errors": self.errors, "diagnostic": self.diagnostic}


def require_draw_overlap(leader, follower, *, policy):
    left, right = (result["diagnostic"] for result in (leader, follower))
    need(leader["pid"] != follower["pid"] and leader["helperExit"] == follower["helperExit"] == 0
         and left["retired"]["planSHA"] != right["retired"]["planSHA"],
         "parallel draws do not have distinct successful helpers")

    def gate(diagnostic, phase, ordinal):
        stamp = diagnostic[phase][ordinal - 1]
        retired = diagnostic["retired"]
        need(stamp["ordinal"] == ordinal and stamp["pid"] == retired["pid"] and stamp["planSHA"] == retired["planSHA"],
             "invalid parallel draw gate identity or order")
        return stamp["monotonicNS"]

    barrier = policy.leader_barrier
    need(0 < gate(left, "starts", barrier) <= gate(right, "starts", 1)
         <= gate(left, "begins", barrier) <= gate(right, "begins", 1),
         "missing paired begin gate evidence")
    retired = left["retired"]["monotonicNS"]
    if policy.leader_lead is not None:
        for ordinal in range(1, policy.follower_limit + 1):
            began = gate(right, "begins", ordinal)
            need(began >= retired or gate(left, "begins", ordinal + policy.leader_lead) <= began,
                 "follower began before the required leader draw")
    beyond_limit = policy.follower_limit + 1
    need(gate(right, "begins", beyond_limit) >= retired,
         f"follower began draw {beyond_limit} before leader retirement")
    spans = []
    for result, diagnostic in ((leader, left), (follower, right)):
        intervals = []
        for item in diagnostic["actual"]:
            interval = item["drawInterval"]
            a, b = interval["firstDestinationAck"], interval["secondReadRequest"]
            need(a["pid"] == b["pid"] == result["pid"] == diagnostic["retired"]["pid"]
                 and a["planSHA"] == b["planSHA"] == diagnostic["retired"]["planSHA"]
                 and a["action"] == "capture-destination" and b["action"] == "capture-read"
                 and 0 < a["monotonicNS"] < b["monotonicNS"] <= diagnostic["retired"]["monotonicNS"],
                 "invalid parallel capture interval identity or order")
            intervals.append((a["monotonicNS"], b["monotonicNS"]))
        spans.append(intervals)
    need(any(max(a, c) < min(b, d) for a, b in spans[0] for c, d in spans[1]),
         "paired workers did not overlap independent captures")


def drive_paired_draws(leader, follower, slots, follower_guard, *, policy):
    leader.start(slots)
    concurrent = False
    while follower.retired is None or leader.retired is None:
        check_interruption()
        sockets = []
        timeout = remaining(min(leader.deadline, paired_cutoff(leader.config) - PAIRED_TEARDOWN_SECONDS))
        waiting_exit = False
        for lane in (leader, follower):
            if lane.transport is None or lane.retired is not None:
                continue
            transport, observer = lane.transport, lane.observer
            if transport.closed and observer.closed:
                if leader_exited(lane.proc, 0):
                    lane.retire()
                    continue
                waiting_exit = True
            if b"\n" in transport.pending:
                timeout = 0
            elif not transport.closed:
                sockets.append(transport.sock)
            if observer.body and not observer.closed:
                sockets.append(observer.sock)
            if observer.exchange_deadline is not None:
                timeout = min(timeout, remaining(observer.exchange_deadline))
        if waiting_exit:
            timeout = min(timeout, 0.02)
        if leader.retired is not None and follower.retired is not None:
            return
        if leader.retired is not None and follower.begin is not None:
            timeout = 0
        ready, _, _ = select.select(sockets, [], [], timeout)
        for lane in (leader, follower):
            if lane.transport is None or lane.retired is not None:
                continue
            transport, observer = lane.transport, lane.observer
            if transport.sock in ready:
                need(lane.begin is None, "premature worker frame or EOF at held begin")
                transport.receive()
                if transport.closed:
                    lane.event(None)
            if b"\n" in transport.pending:
                lane.event(transport.buffered_event())
            if observer.sock in ready:
                need(lane.begin is None, "premature path work or EOF at held begin")
                observer.service()
                need(not observer.closed or len(lane.diagnostic["prefix"]) == len(transport.plan["items"]),
                     "paired path EOF during draw")
            if observer.exchange_deadline is not None:
                remaining(observer.exchange_deadline)
        if leader.begin == policy.leader_barrier and follower.transport is None:
            leader.permission()
            follower_guard(follower.journal)
            leader.permission()
            follower.start(slots)
        if not concurrent and leader.begin == policy.leader_barrier and follower.begin == 1:
            leader.permission()
            follower.permission()
            leader.event(None)
            follower.permission()
            follower.event(None)
            concurrent = True
        for lane in (leader, follower):
            if lane.begin is None or (not concurrent and
               (lane is follower or lane.begin == policy.leader_barrier)):
                continue
            if lane is follower and leader.retired is None:
                if lane.begin > policy.follower_limit:
                    need(lane.begin == policy.follower_limit + 1, "unexpected follower progress while leader live")
                    continue
                if policy.leader_lead is not None and len(leader.diagnostic["begins"]) < lane.begin + policy.leader_lead:
                    continue
            lane.permission()
            lane.event(None)


def stop_paired_draws(lanes, primary, cutoff):
    errors = []
    with owned_transition():
        outstanding = [lane for lane in lanes if lane.proc is not None and not lane.reaped]
        for lane in outstanding:
            for endpoint in lane.endpoints:
                with contextlib.suppress(OSError):
                    endpoint.shutdown(socket.SHUT_RDWR)
            if lane.proc.returncode is None:
                try:
                    os.killpg(lane.proc.pid, signal.SIGTERM)
                    lane.proc.engine_stop_signals = [signal.SIGTERM.value]
                except ProcessLookupError:
                    pass
                except OSError as exc:
                    errors.append(str(exc))
        for lane in outstanding:
            try:
                until = min(cutoff, paired_cutoff(lane.config))
                finish_owned(lane.journal, lane.proc, "helper", None, primary, deadline=until)
                lane.reaped = True
            except BaseException as exc:
                errors.append(str(exc))
    return errors


def launch_paired_draws(jobs, authorities, follower_guard, slots, deadline, cutoff, *, policy):
    failure = (Invalid, OSError, ValueError, KeyError, IndexError, TypeError, Cancelled, subprocess.SubprocessError)
    with contextlib.ExitStack() as stack:
        lanes = [PairedDraw(job, authority, stack, deadline) for job, authority in strict_zip(jobs, authorities)]
        errors = []
        try:
            drive_paired_draws(*lanes, slots, follower_guard, policy=policy)
            require_draw_overlap(*(lane.outcome() for lane in lanes), policy=policy)
        except BaseException as exc:
            cleanup = stop_paired_draws(lanes, exc, cutoff)
            if not isinstance(exc, failure):
                raise
            errors.extend([str(exc), *cleanup])
        for lane in lanes:
            lane.errors.extend(errors)
            try:
                if lane.proc is not None and not lane.close_attempted:
                    lane.prepare_close()
            except failure as exc:
                errors.append(str(exc))
        if not errors:
            if "protectedComparison" in lanes[0].config:
                try:
                    need(all(lane.reaped and lane.retired is not None and lane.proc.returncode == 0
                             and digest_fact(lane.receipt_path, empty=True) == lane.receipt_binding for lane in lanes),
                         "paired comparison requires both retired draws and unchanged receipts")
                except failure as exc:
                    errors.append(str(exc))
        if not errors:
            for lane in lanes:
                try:
                    need(digest_fact(lane.receipt_path, empty=True) == lane.receipt_binding,
                         "changed paired path receipts after retirement")
                    close_family(lane.journal, lane.config, lane.reservation, lane.proc, lane.proc.returncode, lane.log,
                                 lane.terminal, lane.used, lane.path_rows, lane.observer, lane.stages,
                                 lane.stages_closed, lane.diagnostic, lane.deadline, lane.authority, None, allow_pairs=True,
                                 pair_retired=True)
                except failure as exc:
                    errors.append(str(exc))
                    break
        for lane in lanes:
            for _, _, occurrence, facts, _, _ in lane.stages:
                if occurrence not in lane.stages_closed:
                    try:
                        lane.journal.close(facts, occurrence)
                    except failure as exc:
                        errors.append(str(exc))
            try:
                lane.journal.close(lane.artifacts)
            except failure as exc:
                errors.append(str(exc))
        with owned_transition():
            for lane in lanes:
                for error in list(errors):
                    try:
                        lane.journal.observe("collection-error", {"reason": error})
                    except failure as exc:
                        errors.append(str(exc))
            for lane in lanes:
                lane.errors[:] = errors
            return [lane.outcome() for lane in lanes]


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
        protected = "protectedComparison" in config
        need(digest_fact(config["helper"]) == config["pins"][config["helper"]] and
             (protected or digest_fact(config["bundle"]) == config["pins"][config["bundle"]]),
             "changed selection helper or bundle")
        log = root / "swift-test.log"
        proc = None
        try:
            launch = protected_launch(config) if protected else contextlib.nullcontext()
            with launch:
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
