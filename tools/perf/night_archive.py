"""Plan or verify the external archive of one reviewed overnight result."""

import argparse
from contextlib import contextmanager, ExitStack
import ctypes
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import stat
import subprocess
import sys
import unicodedata
import uuid
from xml.parsers.expat import ExpatError


SPEC = importlib.util.spec_from_file_location("night_protection",
                                               Path(__file__).with_name("night_protection.py"))
protection = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(protection)
directory, regular, stamp = protection.directory, protection.regular, protection.stamp
require, identity = protection.require, protection.identity

CHUNK = 128 * 1024
HEX_ID = re.compile(r"[a-f0-9]{32}")
DISK_ID = re.compile(r"disk[0-9]+(?:s[0-9]+)*")
GATE_TRACE = re.compile(
    r"(?:G[23457]|G10|G6-(?:page|table|hover)|"
    r"GP-(?:cpu|memory|storage|battery|security|backups|system|history))-(?:cand|base)[1-7]\.trace")
MTAUDIT_TRACE = re.compile(
    r"[0-9]{2,}-(?:cpu|memory|storage|battery|security|backups|system|history|"
    r"home|iphone|iphone-device|report|settings)-(?:swiftui|tp)\.trace")
LEAK_SAMPLE = re.compile(r"leaks-.+\.txt")
GATE_EXPORTS = ("toc", "time-profile", "hitches", "coreanimation-commit-interval",
                "coreanimation-server-interval")
STOP_SIGNALS = {signal.SIGINT, signal.SIGTERM}


def check_id(value):
    require(isinstance(value, str) and HEX_ID.fullmatch(value), "invalid run or attempt ID")
    return value


def canonical_uuid(value):
    require(isinstance(value, str) and re.fullmatch(
        r"(?:[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})",
        value), "invalid volume UUID")
    parsed = uuid.UUID(value)
    require(parsed.int != 0, "zero volume UUID")
    return str(parsed)


class UniquePlist(dict):
    def __setitem__(self, key, value):
        require(key not in self, f"duplicate diskutil key {key}")
        super().__setitem__(key, value)


def diskutil(*args):
    result = subprocess.run(["/usr/sbin/diskutil", *args], check=True, timeout=10,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        data = plistlib.loads(result.stdout, dict_type=UniquePlist)
    except (ExpatError, plistlib.InvalidFileException) as exc:
        raise ValueError("invalid diskutil plist") from exc
    require(isinstance(data, dict), "invalid diskutil response")
    return data


def read_volume(mount):
    return diskutil("info", "-plist", os.fspath(mount))


def disk_id(value):
    require(isinstance(value, str) and DISK_ID.fullmatch(value), "invalid disk identifier")
    return value


def disk_image(info):
    protocol = info.get("BusProtocol")
    return isinstance(protocol, str) and protocol.casefold().replace(" ", "") == "diskimage"


def apfs_stores(container, volume, volume_uuid, mount, read_disk):
    listing = read_disk("apfs", "list", "-plist", container)
    containers = listing.get("Containers")
    require(isinstance(containers, list) and len(containers) == 1
            and isinstance(containers[0], dict), "ambiguous APFS container")
    container_info = containers[0]
    require(container_info.get("ContainerReference") == container, "APFS container changed")
    volumes = container_info.get("Volumes")
    require(isinstance(volumes, list) and all(isinstance(item, dict) for item in volumes),
            "invalid APFS volumes")
    found = [item for item in volumes if item.get("DeviceIdentifier") == volume]
    require(len(found) == 1 and canonical_uuid(found[0].get("APFSVolumeUUID")) == volume_uuid
            and found[0].get("MountPoint") == os.fspath(mount), "APFS volume identity changed")
    stores = container_info.get("PhysicalStores")
    require(isinstance(stores, list) and stores and all(isinstance(item, dict) for item in stores),
            "missing APFS physical stores")
    devices = tuple(sorted(disk_id(item.get("DeviceIdentifier")) for item in stores))
    require(len(set(devices)) == len(devices) and container not in devices,
            "ambiguous APFS physical stores")
    return devices


def volume_identity(mount, volume_uuid, info, read_disk):
    require(info.get("MountPoint") == os.fspath(mount), "diskutil mount point does not match")
    require(info.get("Internal") is False, "volume is internal or location is unknown")
    require(canonical_uuid(info.get("VolumeUUID")) == volume_uuid, "volume UUID does not match")
    require(not disk_image(info), "disk images cannot receive archives")
    volume = disk_id(info.get("DeviceIdentifier"))
    container = info.get("APFSContainerReference")
    if container is not None or info.get("FilesystemType") == "apfs":
        container = disk_id(container)
        stores = apfs_stores(container, volume, volume_uuid, mount, read_disk)
    else:
        require(info.get("VirtualOrPhysical") == "Physical", "volume has no physical backing")
        stores = (volume,)
    backing = []
    for store in stores:
        fields = info if store == volume else read_disk("info", "-plist", store)
        require(fields.get("DeviceIdentifier") == store and fields.get("Internal") is False
                and not disk_image(fields), "invalid backing store")
        whole = disk_id(fields.get("ParentWholeDisk"))
        whole_info = fields if whole == store else read_disk("info", "-plist", whole)
        require(whole_info.get("WholeDisk") is True and whole_info.get("DeviceIdentifier") == whole
                and whole_info.get("ParentWholeDisk") == whole and whole_info.get("Internal") is False
                and whole_info.get("VirtualOrPhysical") == "Physical" and not disk_image(whole_info),
                "archive backing disk is not external physical media")
        backing.append((store, whole))
    return volume, container, tuple(backing)


def component(name):
    require(protection.is_text(name) and name not in {".", ".."} and "/" not in name
            and not any(0xd800 <= ord(char) <= 0xdfff for char in name),
            f"unsafe path component {name!r}")
    return name


def alias_key(name):
    return unicodedata.normalize("NFD", name).casefold()


def unambiguous(names, selected):
    aliases = set()
    for name in selected:
        component(name)
        key = alias_key(name)
        require(key not in aliases, f"ambiguous filesystem name {name!r}")
        aliases.add(key)
    seen = set()
    for name in names:
        key = alias_key(name)
        if key in aliases:
            require(key not in seen and name in selected, f"ambiguous filesystem name {name!r}")
            seen.add(key)


def leaf_info(parent, name):
    return os.stat(name, dir_fd=parent, follow_symlinks=False)


def checked_file(info, device, name):
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_dev == device,
            f"{name}: expected a singly linked regular file on the same device")


def checked_directory(info, device, name):
    require(stat.S_ISDIR(info.st_mode) and info.st_dev == device,
            f"{name}: expected a directory on the same device")


def reopen(path, pinned, parent=None, device=None):
    with directory(path, parent=parent, device=device) as current:
        require(identity(os.fstat(current)) == identity(os.fstat(pinned)),
                f"{path}: directory identity changed")


def payload_roots(result, kind):
    family = kind.split(":", 1)[0]
    if family == "dwaudit":
        return {}
    container = {"mtaudit": "traces", "leakcheck": "samples"}.get(family)
    names = set(os.listdir(result))
    if container:
        unambiguous(names, {container})
        if container not in names:
            return {}
        info = leaf_info(result, container)
        checked_directory(info, os.fstat(result).st_dev, container)
        with directory(container, parent=result, device=info.st_dev) as fd:
            selected = named_payloads(fd, family)
        return {(container, *path): is_dir for path, is_dir in selected.items()}
    return named_payloads(result, family)


def named_payloads(parent, family):
    names = set(os.listdir(parent))
    result = {}
    if family == "leakcheck":
        result.update((name, False) for name in names if LEAK_SAMPLE.fullmatch(name))
    else:
        trace = GATE_TRACE if family == "gate" else MTAUDIT_TRACE
        suffixes = GATE_EXPORTS if family == "gate" else ("toc",)
        for name in names:
            if trace.fullmatch(name):
                result[name] = True
                for suffix in suffixes:
                    export = f"{name[:-len('.trace')]}-{suffix}.xml"
                    if export in names:
                        result[export] = False
    unambiguous(names, set(result))
    return {(name,): is_dir for name, is_dir in result.items()}


class Tree:
    def __init__(self, fd, kind, step):
        self.device = os.fstat(fd).st_dev
        self.root = stamp(os.fstat(fd))
        self.roots = payload_roots(fd, kind) if kind is not None else None
        self.dirs = {}
        self.files = {}
        self.directory_ids = {self.root[:2]}
        if self.roots is None:
            pending = self.descendants(fd, ())
        else:
            pending = list(self.roots.items())
            for container in {path[:-1] for path in self.roots if len(path) > 1}:
                self.add_directory(fd, container)
        while pending:
            step("scan")
            path, is_dir = pending.pop()
            if is_dir:
                with directory(Path(*path), parent=fd, device=self.device) as child:
                    self.record_directory(path, os.fstat(child))
                    pending.extend(self.descendants(child, path))
            else:
                with directory(Path(*path[:-1]), parent=fd, device=self.device) as parent:
                    checked_file(leaf_info(parent, path[-1]), self.device, "/".join(path))
                    with regular(parent, path[-1]) as (_, info):
                        checked_file(info, self.device, "/".join(path))
                        self.files[path] = stamp(info)
        require(self.root == stamp(os.fstat(fd)), "payload root changed during scan")

    def add_directory(self, fd, path):
        with directory(Path(*path), parent=fd, device=self.device) as child:
            self.record_directory(path, os.fstat(child))

    def record_directory(self, path, info):
        ident = identity(info)
        require(ident not in self.directory_ids, f"{'/'.join(path)}: duplicate directory identity")
        self.directory_ids.add(ident)
        self.dirs[path] = stamp(info)

    def descendants(self, fd, path):
        names = set(os.listdir(fd))
        unambiguous(names, names)
        return [((*path, name), stat.S_ISDIR(leaf_info(fd, name).st_mode)) for name in names]

    def assert_unchanged(self, fd, kind, step):
        current = Tree(fd, kind, step)
        require((self.root, self.roots, self.dirs, self.files)
                == (current.root, current.roots, current.dirs, current.files),
                "payload membership, type or file metadata changed")

    def recheck_root(self, fd):
        require(stamp(os.fstat(fd)) == self.root, "payload root changed after scan")


class Run:
    def __init__(self, stack, out, night, run_id, revision, *, exclusive):
        self.out, self.night = protection.absolute(out), protection.absolute(night)
        self.run_id = check_id(run_id)
        require(protection.is_number(revision), "invalid registry revision")
        self.revision = revision
        self.out_fd = stack.enter_context(directory(self.out))
        with protection.locked(self.out, self.night) as (_, night_path, registry_fd, data):
            require(identity(os.fstat(registry_fd)) == identity(os.fstat(self.out_fd)),
                    "out root identity changed")
            registered = protection.find_run(data, night_path, run_id)
            self.path, self.kind = registered["path"], registered["kind"]
            self.ident = registered["device"], registered["inode"]
        for name in Path(self.path).parts:
            component(name)
        self.source = stack.enter_context(
            directory(self.path, parent=self.out_fd, device=os.fstat(self.out_fd).st_dev))
        if exclusive:
            try:
                fcntl.flock(self.source, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise ValueError("result archive is busy") from exc
        with self.eligible():
            pass

    def recheck(self):
        reopen(self.out, self.out_fd)
        reopen(self.path, self.source, parent=self.out_fd, device=self.ident[0])
        require(identity(os.fstat(self.source)) == self.ident, "registered result identity changed")

    @contextmanager
    def eligible(self):
        with protection.eligible(self.out, self.night, self.run_id, self.revision) as row:
            require(row["path"] == self.path and row["kind"] == self.kind, "registered result changed")
            self.recheck()
            yield row


class Mount:
    def __init__(self, stack, run, mount, volume_uuid, read, read_disk, volumes):
        self.path = protection.absolute(mount)
        self.night = run.night
        self.uuid = canonical_uuid(volume_uuid)
        require(self.path.parent == volumes, "expected a direct mount beneath /Volumes")
        component(self.path.name)
        self.night_fd = stack.enter_context(directory(run.night))
        self.parent = stack.enter_context(directory(volumes))
        unambiguous(set(os.listdir(self.parent)), {self.path.name})
        self.fd = stack.enter_context(directory(self.path.name, parent=self.parent))
        self.device = os.fstat(self.fd).st_dev
        require(self.device not in (os.fstat(self.parent).st_dev, run.ident[0],
                                    os.fstat(self.night_fd).st_dev),
                "mount shares the parent, result or scheduler device")
        self.read, self.read_disk = read, read_disk
        self.recheck_path()
        self.identity = self.probe()
        self.recheck_path()

    def probe(self):
        return volume_identity(self.path, self.uuid, self.read(self.path), self.read_disk)

    def recheck_path(self):
        reopen(self.night, self.night_fd)
        reopen(self.path.parent, self.parent)
        unambiguous(set(os.listdir(self.parent)), {self.path.name})
        reopen(self.path.name, self.fd, parent=self.parent)

    def recheck(self):
        self.recheck_path()
        require(self.probe() == self.identity, "archive volume identity changed")
        self.recheck_path()


def result(status, run_id, revision, tree=None):
    return dict(status=status, run_id=run_id, revision=revision,
                payload_roots=sorted("/".join(path) for path in (tree.roots if tree else ())),
                file_count=len(tree.files) if tree else 0,
                total_bytes=sum(item[2] for item in tree.files.values()) if tree else 0)


def idle(_):
    pass


class Cancelled(ValueError):
    def __init__(self, signum):
        self.signum = signum
        super().__init__(f"interrupted by {signal.Signals(signum).name}")


class Operation:
    def __init__(self, run_id, revision, point=idle):
        self.report = result("ERROR", run_id, revision)
        self.point = point
        self.signum = None
        self.committed = False

    def stop(self, signum, _):
        if self.signum is None and not self.committed:
            self.signum = signum

    def step(self, name):
        self.point(name)
        if self.signum is not None and not self.committed:
            raise Cancelled(self.signum)

    @contextmanager
    def signals(self):
        previous = {}
        try:
            for signum in STOP_SIGNALS:
                previous[signum] = signal.signal(signum, self.stop)
            yield
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)

    def publish(self, parent, pending, final):
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
        try:
            pending_signals = signal.sigpending() & STOP_SIGNALS
            if self.signum or pending_signals:
                raise Cancelled(self.signum or min(pending_signals))
            publish_exclusive(parent, pending, final)
            self.committed = True
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)
        os.fsync(parent)
        self.step("after-publish")


def publish_exclusive(parent, pending, final):
    # Darwin provides a single atomic rename that fails if the final name exists.
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    rename_excl = 0x00000004
    if rename(parent, os.fsencode(pending), parent, os.fsencode(final), rename_excl):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), final)


def plan(out, night, run_id, revision, *, step=idle):
    with ExitStack() as stack:
        run = Run(stack, out, night, run_id, revision, exclusive=False)
        tree = Tree(run.source, run.kind, step)
        with run.eligible():
            tree.assert_unchanged(run.source, run.kind, step)
        return result("PLAN" if tree.files else "EMPTY", run_id, revision, tree)


def encode(document):
    return (json.dumps(document, sort_keys=True, separators=(",", ":")) + "\n").encode()


def create_file(parent, name):
    return os.open(name, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600, dir_fd=parent)


def write_complete(fd, body):
    require(os.write(fd, body) == len(body), "short archive write")


def write_document(parent, name, body):
    fd = create_file(parent, name)
    try:
        write_complete(fd, body)
        os.fsync(fd)
        return stamp(os.fstat(fd))
    finally:
        os.close(fd)


def hash_file(root, tree, path, step, *, target=None):
    name = path[-1]
    with directory(Path(*path[:-1]), parent=root, device=tree.device) as parent:
        checked_file(leaf_info(parent, name), tree.device, name)
        with regular(parent, name) as (stream, info):
            checked_file(info, tree.device, name)
            require(stamp(info) == tree.files[path], f"{name}: file changed before read")
            digest, size = hashlib.sha256(), 0
            while True:
                step("copy-chunk" if target is not None else "hash-chunk")
                chunk = stream.read(CHUNK)
                if not chunk:
                    break
                size += len(chunk)
                require(size <= info.st_size, f"{name}: file grew during read")
                digest.update(chunk)
                if target is not None:
                    write_complete(target, chunk)
            require(size == info.st_size, f"{name}: incomplete read")
            return "/".join(path), size, digest.hexdigest()


def copy_tree(source, tree, payload, device, step):
    for path in sorted(tree.dirs):
        step("create-directory")
        with directory(Path(*path[:-1]), parent=payload, device=device) as parent:
            os.mkdir(path[-1], mode=0o700, dir_fd=parent)
            os.fsync(parent)
    rows = []
    for path in sorted(tree.files, key="/".join):
        step("create-file")
        with directory(Path(*path[:-1]), parent=payload, device=device) as parent:
            fd = create_file(parent, path[-1])
            try:
                rows.append(hash_file(source, tree, path, step, target=fd))
                os.fsync(fd)
            finally:
                os.close(fd)
            os.fsync(parent)
    return tuple(rows)


def archive_path(run, attempt_id):
    return Path("MoonportArchives", "v1", run.run_id, check_id(attempt_id))


def receipt_name(run, attempt_id):
    return f".night-protection-archive-{run.run_id}-{check_id(attempt_id)}.json"


def manifest(run, mount, attempt_id, tree, rows):
    return encode(dict(version=1, run_id=run.run_id, attempt_id=attempt_id, volume_uuid=mount.uuid,
                       directories=sorted("/".join(path) for path in tree.dirs),
                       files=[dict(path=path, size=size, sha256=digest) for path, size, digest in rows]))


def receipt(run, mount, attempt_id, archive_revision, manifest_body, tree):
    return dict(version=1, run_id=run.run_id, attempt_id=attempt_id, volume_uuid=mount.uuid,
                revision=archive_revision, path=run.path, kind=run.kind, device=run.ident[0],
                inode=run.ident[1], manifest=str(archive_path(run, attempt_id) / "manifest.json"),
                manifest_sha256=hashlib.sha256(manifest_body).hexdigest(), file_count=len(tree.files),
                total_bytes=sum(item[2] for item in tree.files.values()))


def read_document(parent, name, limit):
    device = os.fstat(parent).st_dev
    checked_file(leaf_info(parent, name), device, name)
    with regular(parent, name) as (stream, info):
        checked_file(info, device, name)
        require(info.st_size <= limit, f"{name}: unexpected document size")
        body = stream.read(limit + 1)
        require(len(body) == info.st_size, f"{name}: incomplete document read")
        return body, stamp(info)


def check_document(parent, name, expected):
    body, saved = read_document(parent, name, len(expected))
    require(body == expected, f"{name}: document differs from verified payload")
    return saved


def check_file_stamp(parent, name, saved):
    info = leaf_info(parent, name)
    checked_file(info, os.fstat(parent).st_dev, name)
    require(stamp(info) == saved, f"{name}: document changed")


def archive_directory(stack, mount, relative, *, operation=None):
    parent = mount.fd
    chain = []
    for index, name in enumerate(relative.parts, 1):
        names = set(os.listdir(parent))
        unambiguous(names, {name})
        last = index == len(relative.parts)
        if operation is not None and (name not in names or last):
            try:
                os.mkdir(name, mode=0o700, dir_fd=parent)
            except FileExistsError:
                if last:
                    raise
                require(name in os.listdir(parent), f"{name}: destination alias")
            if last:
                operation.report["attempt_id"] = name
            os.fsync(parent)
        parent = stack.enter_context(directory(name, parent=parent, device=mount.device))
        chain.append(parent)
    return chain


class Readback:
    def __init__(self, archive, payload, source, manifest_body, rows, step):
        self.manifest = check_document(archive, "manifest.json", manifest_body)
        self.archive = stamp(os.fstat(archive))
        self.assert_archive_names(archive)
        self.tree = Tree(payload, None, step)
        require(self.tree.dirs.keys() == source.dirs.keys()
                and self.tree.files.keys() == source.files.keys(), "archive tree differs from source")
        for path, row in zip(sorted(self.tree.files, key="/".join), rows):
            step("readback-file")
            require(hash_file(payload, self.tree, path, step) == row,
                    f"{row[0]}: archive readback does not match source")
        step("readback-complete")

    @staticmethod
    def assert_archive_names(archive):
        require(set(os.listdir(archive)) == {"payload", "manifest.json"},
                "attempt directory contains unexpected entries")

    def recheck(self, mount, relative, chain, payload):
        parent = mount.fd
        for name, pinned in zip(relative.parts, chain):
            unambiguous(set(os.listdir(parent)), {name})
            reopen(name, pinned, parent=parent, device=mount.device)
            parent = pinned
        archive = chain[-1]
        reopen("payload", payload, parent=archive, device=mount.device)
        require(stamp(os.fstat(archive)) == self.archive, "attempt directory changed")
        self.assert_archive_names(archive)
        check_file_stamp(archive, "manifest.json", self.manifest)
        self.tree.recheck_root(payload)


def copy(out, night, run_id, revision, mount, volume_uuid, *, operation=None,
         read=read_volume, read_disk=diskutil, volumes=Path("/Volumes")):
    op = operation if operation is not None else Operation(run_id, revision)
    with ExitStack() as stack:
        run = Run(stack, out, night, run_id, revision, exclusive=True)
        source = Tree(run.source, run.kind, op.step)
        op.report.update(result("ERROR", run_id, revision, source))
        if not source.files:
            with run.eligible():
                source.assert_unchanged(run.source, run.kind, op.step)
            return result("EMPTY", run_id, revision, source)
        target = Mount(stack, run, mount, volume_uuid, read, read_disk, volumes)
        source.assert_unchanged(run.source, run.kind, op.step)
        op.step("before-attempt")
        run.recheck()
        target.recheck_path()
        attempt_id = uuid.uuid4().hex
        relative = archive_path(run, attempt_id)
        chain = archive_directory(stack, target, relative, operation=op)
        archive = chain[-1]
        os.mkdir("payload", mode=0o700, dir_fd=archive)
        payload = stack.enter_context(directory("payload", parent=archive, device=target.device))
        rows = copy_tree(run.source, source, payload, target.device, op.step)
        body = manifest(run, target, attempt_id, source, rows)
        write_document(archive, "manifest.json", body)
        os.fsync(archive)
        op.step("before-readback")
        target.recheck()
        proof = Readback(archive, payload, source, body, rows, op.step)
        final = receipt_name(run, attempt_id)
        pending = f"{final}.pending"
        op.step("before-pending")
        unambiguous(set(os.listdir(run.out_fd)), {pending, final})
        saved = write_document(run.out_fd, pending, encode(
            receipt(run, target, attempt_id, revision, body, source)))
        op.step("before-final-check")
        op.step("before-publish")
        target.recheck()
        source.assert_unchanged(run.source, run.kind, op.step)
        proof.tree.assert_unchanged(payload, None, op.step)
        with run.eligible():
            target.recheck_path()
            proof.recheck(target, relative, chain, payload)
            run.recheck()
            source.recheck_root(run.source)
            unambiguous(set(os.listdir(run.out_fd)), {pending, final})
            check_file_stamp(run.out_fd, pending, saved)
            op.publish(run.out_fd, pending, final)
        return op.report | dict(status="ARCHIVED", volume_uuid=target.uuid, receipt=str(run.out / final))


@contextmanager
def verified(out, night, run_id, revision, mount, volume_uuid, attempt_id, *,
             read=read_volume, read_disk=diskutil, volumes=Path("/Volumes"), step=idle):
    with ExitStack() as stack:
        run = Run(stack, out, night, run_id, revision, exclusive=True)
        name = receipt_name(run, attempt_id)
        unambiguous(set(os.listdir(run.out_fd)), {name})
        source = Tree(run.source, run.kind, step)
        require(source.files, "result has no raw payload")
        target = Mount(stack, run, mount, volume_uuid, read, read_disk, volumes)
        rows = tuple(hash_file(run.source, source, path, step)
                     for path in sorted(source.files, key="/".join))
        body = manifest(run, target, attempt_id, source, rows)
        expected = receipt(run, target, attempt_id, revision, body, source)
        raw, saved = read_document(run.out_fd, name, len(encode(expected)))
        received = json.loads(raw, object_pairs_hook=protection.unique_object)
        require(isinstance(received, dict) and protection.is_number(received.get("revision"), 1)
                and received["revision"] <= revision, "invalid archive-time revision")
        expected["revision"] = received["revision"]
        require(raw == encode(expected), "receipt does not match current result and payload")
        relative = archive_path(run, attempt_id)
        target.recheck()
        chain = archive_directory(stack, target, relative)
        archive = chain[-1]
        payload = stack.enter_context(directory("payload", parent=archive, device=target.device))
        proof = Readback(archive, payload, source, body, rows, step)
        step("before-final-check")
        target.recheck()
        source.assert_unchanged(run.source, run.kind, step)
        proof.tree.assert_unchanged(payload, None, step)
        with run.eligible() as row:
            target.recheck_path()
            proof.recheck(target, relative, chain, payload)
            run.recheck()
            source.recheck_root(run.source)
            unambiguous(set(os.listdir(run.out_fd)), {name})
            check_file_stamp(run.out_fd, name, saved)
            yield row, rows


def main(argv=None, *, read=read_volume, read_disk=diskutil, volumes=Path("/Volumes"), point=idle):
    cli = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    cli.add_argument("--out-root", required=True, type=protection.absolute)
    cli.add_argument("--night-root", required=True, type=protection.absolute)
    cli.add_argument("--id", required=True, type=check_id)
    cli.add_argument("--revision", required=True, type=int)
    cli.add_argument("--copy", action="store_true")
    cli.add_argument("--mount", type=protection.absolute)
    cli.add_argument("--volume-uuid", type=canonical_uuid)
    args = cli.parse_args(argv)
    if args.revision < 0:
        cli.error("--revision must be nonnegative")
    if args.copy and not (args.mount and args.volume_uuid):
        cli.error("--copy requires --mount and --volume-uuid")
    roots = args.out_root, args.night_root, args.id, args.revision
    op = Operation(args.id, args.revision, point)
    code = 0
    with op.signals():
        try:
            if args.copy:
                report = copy(*roots, args.mount, args.volume_uuid, operation=op,
                              read=read, read_disk=read_disk, volumes=volumes)
            else:
                report = plan(*roots, step=op.step)
        except Cancelled as exc:
            code, report = 128 + exc.signum, op.report | {"reason": str(exc)}
        except (OSError, ValueError, subprocess.SubprocessError, plistlib.InvalidFileException) as exc:
            code, report = 70, op.report | {"reason": str(exc)}
    print(json.dumps(report, sort_keys=True))
    return code


if __name__ == "__main__":
    sys.exit(main())
