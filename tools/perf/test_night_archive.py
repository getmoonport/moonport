"""Exercise archive admission, verification and cancellation on fixture trees."""

from contextlib import redirect_stderr, redirect_stdout
import errno
import fcntl
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("night_archive",
                                               Path(__file__).with_name("night_archive.py"))
archive = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(archive)
protection = archive.protection
ERROR = (OSError, ValueError)
VOLUME_UUID = "12345678-1234-1234-1234-123456789abc"
OTHER_UUID = "87654321-4321-4321-4321-cba987654321"
GATE = "gate:scheduled:full:G2,G3"
TRACE = "G2-cand1.trace"
DATA = bytes(range(256)) * (2 * archive.CHUNK // 256) + b"last chunk\x00\xff"


class DeviceStat:
    def __init__(self, original, device):
        self.original = original
        self.st_dev = device

    def __getattr__(self, name):
        return getattr(self.original, name)


class FixtureDevices:
    """Present a synthetic mount and nested devices without touching any real mount."""

    def __init__(self, mount):
        self.devices = {mount: 8_000_000_000}

    @staticmethod
    def fd_path(fd):
        # F_GETPATH resolves the fixture descriptor without reopening the path.
        return Path(os.fsdecode(fcntl.fcntl(fd, 50, bytes(1024)).split(b"\0", 1)[0]))

    def __getattr__(self, name):
        return getattr(os, name)

    def adjust(self, info, path):
        for parent, device in reversed(tuple(self.devices.items())):
            if path == parent or parent in path.parents:
                return DeviceStat(info, device)
        return info

    def fstat(self, fd):
        return self.adjust(os.fstat(fd), self.fd_path(fd))

    def stat(self, path, *, dir_fd=None, follow_symlinks=True):
        info = os.stat(path, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
        physical = self.fd_path(dir_fd) / path if dir_fd is not None else Path(path)
        return self.adjust(info, physical)


class ArchiveFixture(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="archive fixture ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.out = self.root / "out directory"
        self.out.mkdir()
        self.night = self.root / "scheduler directory"
        for subdir in ("queue", "standing", "runs/day", "state", "builds"):
            (self.night / subdir).mkdir(parents=True)
        self.registry = self.out / protection.REGISTRY
        self.volumes = self.root / "Volumes"
        self.mount = self.volumes / "Archive SSD"
        self.mount.mkdir(parents=True)
        self.devices = FixtureDevices(self.mount)
        self.info = dict(MountPoint=str(self.mount), VolumeUUID=VOLUME_UUID, Internal=False,
                         VirtualOrPhysical="Physical", BusProtocol="USB", DeviceIdentifier="disk80s1",
                         ParentWholeDisk="disk80", WholeDisk=False)
        self.whole = dict(WholeDisk=True, DeviceIdentifier="disk80", ParentWholeDisk="disk80",
                          Internal=False, VirtualOrPhysical="Physical", BusProtocol="USB")
        self.read_calls = []
        self.disk_calls = []
        for module in (archive, protection):
            patcher = patch.object(module, "os", self.devices)
            patcher.start()
            self.addCleanup(patcher.stop)

    def read(self, mount):
        self.read_calls.append(mount)
        self.assertEqual(mount, self.mount)
        return self.info.copy()

    def read_disk(self, *args):
        self.disk_calls.append(args)
        self.assertEqual(args, ("info", "-plist", "disk80"))
        return self.whole.copy()

    def build(self, leaf, kind):
        relative = leaf if kind == GATE else f"{kind}.noindex/{leaf}"
        path = self.out / relative
        run_id = protection.begin(self.out, self.night, path, kind)
        for name in protection.comparison_names(kind):
            (path / name).write_text(f"comparison evidence {leaf}\n")
        protection.finish(self.out, self.night, run_id, 0, True)
        return run_id, path

    def fixture(self, kind=GATE):
        run_id, source = self.build("reviewed result " + kind.split(":")[0], kind)
        self.build("new comparison " + kind.split(":")[0], kind)
        revision = self.revision(run_id)
        row = protection.update_review(self.out, self.night, run_id, revision,
                                       {"conclusion": "Checked", "block": "NIGHT-STORAGE-MANAGEMENT"})
        return run_id, source, row["revision"]

    def revision(self, run_id):
        return next(row["revision"] for row in protection.inventory(self.out, self.night)
                    if row["id"] == run_id)

    def raw_gate(self):
        run_id, source, revision = self.fixture()
        for path in ("nested space", "empty"):
            (source / TRACE / path).mkdir(parents=True)
        (source / TRACE / "nested space/data.bin").write_bytes(DATA)
        (source / f"{TRACE[:-6]}-toc.xml").write_bytes(b"<toc/>")
        (source / "unknown-logs.txt").write_bytes(b"local log")
        return run_id, source, revision

    def cli(self, run_id, revision, *, copy=False, options=None, point=archive.idle, code=0,
            read=None, read_disk=None):
        args = ["--out-root", str(self.out), "--night-root", str(self.night),
                "--id", run_id, "--revision", str(revision)]
        if options is None:
            options = ["--copy", "--mount", str(self.mount), "--volume-uuid", VOLUME_UUID] if copy else []
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            if code == 2:
                with self.assertRaises(SystemExit) as failure:
                    archive.main(args + options, read=read or self.read, read_disk=read_disk or self.read_disk,
                                 volumes=self.volumes, point=point)
                self.assertEqual(failure.exception.code, 2)
                self.assertEqual(stdout.getvalue(), "")
                return stderr.getvalue()
            actual = archive.main(args + options, read=read or self.read, read_disk=read_disk or self.read_disk,
                                  volumes=self.volumes, point=point)
        self.assertEqual(actual, code, stdout.getvalue() + stderr.getvalue())
        self.assertEqual(stderr.getvalue(), "")
        self.assertEqual(len(stdout.getvalue().splitlines()), 1)
        return json.loads(stdout.getvalue())

    def verify(self, run_id, revision, attempt, *, step=archive.idle):
        return archive.verified(self.out, self.night, run_id, revision, self.mount, VOLUME_UUID, attempt,
                                read=self.read, read_disk=self.read_disk, volumes=self.volumes, step=step)

    def refused(self, run_id, revision, attempt, message=None):
        with self.assertRaisesRegex(ERROR, message or ".*"):
            with self.verify(run_id, revision, attempt):
                self.fail("unverified attempt authorized simulation")

    def attempt(self, run_id, attempt):
        return self.mount / "MoonportArchives/v1" / run_id / attempt

    def finals(self):
        return sorted(self.out.glob(".night-protection-archive-*.json"))

    @staticmethod
    def tree(path):
        return {str(item.relative_to(path)): item.read_bytes() if item.is_file() else None
                for item in path.rglob("*")}

    def assert_released(self, source):
        with protection.directory(source) as fd:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)


class Admission(ArchiveFixture):
    def test_av1_default_preview_exact_selection_and_no_writes(self):
        gate, gate_source, _ = self.raw_gate()
        mt, mt_source, _ = self.fixture("mtaudit")
        leaks, leaks_source, _ = self.fixture("leakcheck")
        disk, disk_source, revision = self.fixture("dwaudit")
        for folder in ("01-iphone-device-tp.trace/session 1", "02-cpu-swiftui.trace/empty"):
            (mt_source / "traces" / folder).mkdir(parents=True)
        (mt_source / "traces/01-iphone-device-tp.trace/session 1/instruments").write_bytes(b"sample")
        (mt_source / "traces/01-iphone-device-tp-toc.xml").write_bytes(b"<toc/>")
        (mt_source / "traces/02-cpu-swiftui-rec.txt").write_text("local")
        (mt_source / "traces/03-home-tp-toc.xml").write_text("orphan")
        (gate_source / "G3-base3-toc.xml").write_text("orphan")
        (gate_source / "notes.trace").mkdir()
        (gate_source / "G99-cand1.trace").mkdir()
        (leaks_source / "samples").mkdir()
        (leaks_source / "samples/leaks-label with spaces.txt").write_bytes(b"leaks")
        (leaks_source / "samples/ignored.txt").write_bytes(b"unknown")
        (leaks_source / "leaks-final.txt").write_bytes(b"local")
        (disk_source / "raw-metrics.csv").write_bytes(b"local")
        before = self.tree(self.root)
        cases = (
            (gate, "PLAN", ["G2-cand1-toc.xml", TRACE], 2, len(DATA) + 6),
            (mt, "PLAN", ["traces/01-iphone-device-tp-toc.xml", "traces/01-iphone-device-tp.trace",
                          "traces/02-cpu-swiftui.trace"], 2, 12),
            (leaks, "PLAN", ["samples/leaks-label with spaces.txt"], 1, 5),
            (disk, "EMPTY", [], 0, 0),
        )
        for run_id, status, paths, count, size in cases:
            with self.subTest(status=status, paths=paths):
                record = self.cli(run_id, revision, options=["--mount", str(self.mount),
                                                             "--volume-uuid", OTHER_UUID])
                self.assertEqual(record, dict(status=status, run_id=run_id, revision=revision,
                                              payload_roots=paths, file_count=count, total_bytes=size))
        self.assertEqual(self.cli(disk, revision, copy=True)["status"], "EMPTY")
        self.assertEqual(self.tree(self.root), before)
        self.assertEqual(self.read_calls, [])
        self.assertEqual(self.disk_calls, [])

    def test_av1_argument_eligibility_and_path_refusals(self):
        run_id, source, revision = self.raw_gate()
        self.assertIn("--copy requires", self.cli(run_id, revision, options=["--copy"], code=2))
        self.assertIn("--copy requires", self.cli(run_id, revision,
                      options=["--copy", "--mount", str(self.mount)], code=2))
        self.assertIn("--id", self.cli("../escape", revision, code=2))
        self.assertIn("--volume-uuid", self.cli(run_id, revision, options=["--volume-uuid", "broken"], code=2))
        self.assertIn("--mount", self.cli(run_id, revision, options=["--mount", "/Volumes/../escape"], code=2))
        self.assertIn("stale", self.cli(run_id, revision - 1, copy=True, code=70)["reason"])
        protection.update_review(self.out, self.night, run_id, revision)
        self.assertIn("protected", self.cli(run_id, revision + 1, copy=True, code=70)["reason"])
        self.assertEqual(self.read_calls, [])
        self.assertEqual(list(self.mount.iterdir()), [])
        self.assertTrue((source / TRACE).is_dir())

    def test_av1_volume_failures_create_no_destination(self):
        run_id, _, revision = self.raw_gate()
        baseline = self.info.copy()
        for changed, reason in (
            ({"MountPoint": str(self.volumes)}, "mount point"),
            ({"VolumeUUID": OTHER_UUID}, "UUID"),
            ({"VolumeUUID": None}, "UUID"),
            ({"Internal": True}, "internal"),
            ({"Internal": 0}, "internal"),
            ({"BusProtocol": "Disk Image"}, "disk image"),
            ({"VirtualOrPhysical": "Virtual"}, "physical backing"),
        ):
            with self.subTest(fields=changed):
                self.info = baseline | changed
                self.assertIn(reason, self.cli(run_id, revision, copy=True, code=70)["reason"])
        self.info = baseline
        self.whole["VirtualOrPhysical"] = "Virtual"
        self.assertIn("physical media", self.cli(run_id, revision, copy=True, code=70)["reason"])
        self.whole["VirtualOrPhysical"] = "Physical"
        self.devices.devices.clear()
        self.assertIn("shares", self.cli(run_id, revision, copy=True, code=70)["reason"])
        self.devices.devices[self.mount] = 8_000_000_000
        self.assertIn("direct mount", self.cli(run_id, revision,
                      options=["--copy", "--mount", str(self.mount / "child"),
                               "--volume-uuid", VOLUME_UUID], code=70)["reason"])
        absent = self.volumes / "absent"
        self.cli(run_id, revision, options=["--copy", "--mount", str(absent),
                                           "--volume-uuid", VOLUME_UUID], code=70)
        self.assertFalse(absent.exists())

        def timeout(*args, **kwargs):
            self.assertEqual(args, (["/usr/sbin/diskutil", "info", "-plist", str(self.mount)],))
            self.assertEqual(kwargs["timeout"], 10)
            self.assertNotIn("shell", kwargs)
            raise subprocess.TimeoutExpired(args[0], kwargs["timeout"])

        with patch.object(archive.subprocess, "run", timeout):
            self.assertIn("timed out", self.cli(run_id, revision, copy=True, code=70,
                                               read=archive.read_volume)["reason"])
        returned = baseline | {"VolumeUUID": OTHER_UUID}
        with patch.object(archive.subprocess, "run", return_value=SimpleNamespace(stdout=plistlib.dumps(returned))):
            self.assertIn("UUID", self.cli(run_id, revision, copy=True, code=70,
                                          read=archive.read_volume)["reason"])
        with patch.object(archive.subprocess, "run", return_value=SimpleNamespace(stdout=b"<?xml?><plist")):
            self.assertIn("invalid diskutil plist", self.cli(run_id, revision, copy=True, code=70,
                                                            read=archive.read_volume)["reason"])
        self.assertEqual(list(self.mount.iterdir()), [])
        self.assertEqual(self.finals(), [])

    def test_av1_apfs_requires_matching_physical_backing(self):
        run_id, _, revision = self.raw_gate()
        self.info.update(DeviceIdentifier="disk81s1", ParentWholeDisk="disk81", FilesystemType="apfs",
                         APFSContainerReference="disk81", VirtualOrPhysical="Virtual")
        container = dict(ContainerReference="disk81", PhysicalStores=[dict(DeviceIdentifier="disk80s1")],
                         Volumes=[dict(DeviceIdentifier="disk81s1", APFSVolumeUUID=VOLUME_UUID,
                                       MountPoint=str(self.mount))])

        def info(*args):
            if args == ("apfs", "list", "-plist", "disk81"):
                return dict(Containers=[container])
            if args == ("info", "-plist", "disk80s1"):
                return dict(DeviceIdentifier="disk80s1", ParentWholeDisk="disk80",
                            Internal=False, BusProtocol="USB")
            return self.read_disk(*args)

        container["Volumes"].append(container["Volumes"][0].copy())
        self.assertIn("APFS volume", self.cli(run_id, revision, copy=True, code=70, read_disk=info)["reason"])
        container["Volumes"].pop()
        self.whole["VirtualOrPhysical"] = "Virtual"
        self.assertIn("physical media", self.cli(run_id, revision, copy=True, code=70, read_disk=info)["reason"])
        self.assertEqual(list(self.mount.iterdir()), [])
        self.whole["VirtualOrPhysical"] = "Physical"
        self.assertEqual(self.cli(run_id, revision, copy=True, read_disk=info)["status"], "ARCHIVED")

    def test_av1_preflight_rejects_unsafe_source_tree(self):
        run_id, source, revision = self.raw_gate()
        trace = source / TRACE
        link = trace / "link"
        link.symlink_to(trace / "nested space/data.bin")
        self.assertIn("regular file", self.cli(run_id, revision, code=70)["reason"])
        self.cli(run_id, revision, copy=True, code=70)
        link.rename(source / "ignored-symlink")
        os.link(trace / "nested space/data.bin", source / "unselected-hardlink")
        self.assertIn("singly linked", self.cli(run_id, revision, copy=True, code=70)["reason"])
        (trace / "nested space/data.bin").rename(source / "unselected-original")
        (trace / "nested space/data.bin").write_bytes(DATA)
        wrong_type = source / "G3-cand2.trace"
        wrong_type.write_bytes(b"not a bundle")
        self.cli(run_id, revision, copy=True, code=70)
        wrong_type.rename(source / "unselected-wrong-type")
        fifo = trace / "named pipe"
        os.mkfifo(fifo)
        self.assertIn("regular file", self.cli(run_id, revision, copy=True, code=70)["reason"])
        fifo.rename(source / "unselected-fifo")
        self.devices.devices[trace / "nested space"] = 8_000_000_001
        self.assertIn("mount boundary", self.cli(run_id, revision, copy=True, code=70)["reason"])
        self.devices.devices.pop(trace / "nested space")
        real_listdir = os.listdir

        def aliases(fd):
            names = real_listdir(fd)
            if self.devices.fd_path(fd) == source:
                names += [TRACE.upper()]
            return names

        with patch.object(self.devices, "listdir", aliases):
            self.assertIn("ambiguous", self.cli(run_id, revision, copy=True, code=70)["reason"])
        self.assertEqual(self.read_calls, [])
        self.assertEqual(list(self.mount.iterdir()), [])

    def test_av1_substituted_mount_and_nested_destination_refused(self):
        run_id, _, revision = self.raw_gate()
        displaced = self.volumes / "Outside"
        attempts = []

        def substituted(path):
            self.mount.rename(displaced)
            self.mount.mkdir()
            attempts.append(self.mount.stat().st_ino)
            return self.read(path)

        self.assertIn("identity changed", self.cli(run_id, revision, copy=True, code=70,
                                                   read=substituted)["reason"])
        self.assertEqual(len(attempts), 1)
        self.assertEqual(list(self.mount.iterdir()), [])
        self.assertEqual(list(displaced.iterdir()), [])
        hidden = self.mount / "MoonportArchives/v1"
        hidden.mkdir(parents=True)
        self.devices.devices[hidden] = 8_000_000_001
        self.assertIn("mount boundary", self.cli(run_id, revision, copy=True, code=70)["reason"])
        self.assertEqual(list(hidden.iterdir()), [])


class Evidence(ArchiveFixture):
    def test_av2_copy_and_full_independent_verification(self):
        run_id, source, revision = self.raw_gate()
        expected = {
            f"{TRACE}/nested space/data.bin": DATA,
            "G2-cand1-toc.xml": b"<toc/>",
        }
        expected_dirs = [TRACE, f"{TRACE}/empty", f"{TRACE}/nested space"]
        before_local = self.tree(source)
        before_registry = self.registry.read_bytes()
        phases = []

        def observe(phase):
            phases.append(phase)
            if phase in {"readback-file", "readback-complete", "before-publish"}:
                self.assertEqual(self.finals(), [])

        copied = self.cli(run_id, revision, copy=True, point=observe)
        attempt = copied["attempt_id"]
        self.assertRegex(attempt, r"^[a-f0-9]{32}$")
        self.assertEqual(copied, dict(status="ARCHIVED", run_id=run_id, revision=revision,
                                      payload_roots=["G2-cand1-toc.xml", TRACE],
                                      file_count=2, total_bytes=len(DATA) + 6, attempt_id=attempt,
                                      volume_uuid=VOLUME_UUID, receipt=str(self.finals()[0])))
        self.assertEqual(phases.count("readback-file"), 2)
        self.assertEqual(phases.count("readback-complete"), 1)
        self.assertEqual(phases.count("copy-chunk"), 6)
        self.assertEqual(phases.count("hash-chunk"), 6)
        self.assertEqual(self.tree(source), before_local)
        self.assertEqual(self.registry.read_bytes(), before_registry)
        payload = self.attempt(run_id, attempt) / "payload"
        self.assertEqual(self.tree(payload), expected | dict.fromkeys(expected_dirs))
        tuples = tuple((path, len(data), hashlib.sha256(data).hexdigest())
                       for path, data in sorted(expected.items()))
        manifest_path = payload.parent / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        self.assertEqual(manifest, dict(version=1, run_id=run_id, attempt_id=attempt, volume_uuid=VOLUME_UUID,
                                       directories=expected_dirs,
                                       files=[dict(path=path, size=size, sha256=digest)
                                              for path, size, digest in tuples]))
        receipt_path = Path(copied["receipt"])
        receipt = json.loads(receipt_path.read_bytes())
        self.assertEqual(receipt, dict(version=1, run_id=run_id, attempt_id=attempt, volume_uuid=VOLUME_UUID,
                                      revision=revision, path=source.name, kind=GATE, device=source.stat().st_dev,
                                      inode=source.stat().st_ino, manifest=str(manifest_path.relative_to(self.mount)),
                                      manifest_sha256=hashlib.sha256(manifest_path.read_bytes()).hexdigest(),
                                      file_count=2, total_bytes=len(DATA) + 6))
        self.assertLess(receipt_path.stat().st_size, manifest["files"][1]["size"])
        with self.verify(run_id, revision, attempt) as (row, rows):
            self.assertEqual(row["state"], "REVIEWED")
            self.assertEqual(row["revision"], revision)
            self.assertEqual(rows, tuples)
            with self.assertRaisesRegex(ERROR, "registry is busy"):
                protection.update_review(self.out, self.night, run_id, revision)
        self.assert_released(source)

    def test_av2_bad_readback_cannot_publish(self):
        run_id, source, revision = self.raw_gate()

        for action in ("last chunk", "missing", "extra", "manifest", "source", "moved parent"):
            with self.subTest(action=action):
                base = self.mount / "MoonportArchives/v1" / run_id
                existing = set(base.glob("*"))
                if action == "moved parent":
                    (source / TRACE / "nested space/data.bin").write_bytes(DATA)

                def mutate(phase):
                    if phase == "before-final-check" and action == "moved parent":
                        new_attempt = (set(base.iterdir()) - existing).pop().name
                        displaced = base.parent / "old run directory"
                        base.rename(displaced)
                        base.mkdir()
                        (displaced / new_attempt).rename(base / new_attempt)
                        return
                    if phase != "before-readback":
                        return
                    new = set(base.iterdir()) - existing
                    self.assertEqual(len(new), 1)
                    attempt = new.pop()
                    binary = attempt / "payload" / TRACE / "nested space/data.bin"
                    if action == "last chunk":
                        binary.write_bytes(DATA[:-1] + b"?")
                    elif action == "missing":
                        binary.rename(self.root / "missing archive file")
                    elif action == "extra":
                        (binary.parent / "extra.bin").write_bytes(b"unexpected")
                    elif action == "manifest":
                        (attempt / "manifest.json").write_text('{"version":1,"version":1}')
                    elif action == "source":
                        (source / TRACE / "nested space/data.bin").write_bytes(DATA[:-1])

                failed = self.cli(run_id, revision, copy=True, point=mutate, code=70)
                if action == "moved parent":
                    self.assertIn("directory identity changed", failed["reason"])
                self.assertEqual(self.finals(), [])
                self.refused(run_id, revision, failed["attempt_id"])
        self.assert_released(source)

    def test_av2_later_verification_rejects_altered_evidence(self):
        run_id, source, revision = self.raw_gate()
        copied = self.cli(run_id, revision, copy=True)
        attempt_id = copied["attempt_id"]
        attempt = self.attempt(run_id, attempt_id)
        binary = attempt / "payload" / TRACE / "nested space/data.bin"
        binary.write_bytes(DATA[:-1] + b"?")
        self.refused(run_id, revision, attempt_id, "readback")
        binary.write_bytes(DATA)
        moved = self.root / "missing file"
        binary.rename(moved)
        self.refused(run_id, revision, attempt_id, "tree differs")
        moved.rename(binary)
        extra = binary.parent / "extra file"
        extra.write_bytes(b"extra")
        self.refused(run_id, revision, attempt_id, "tree differs")
        extra.rename(self.root / "foreign extra")
        receipt_path = Path(copied["receipt"])
        saved_receipt = receipt_path.read_bytes()
        forged = json.loads(saved_receipt)
        forged["manifest"] = "../../other-manifest.json"
        receipt_path.write_bytes(archive.encode(forged))
        self.refused(run_id, revision, attempt_id, "receipt does not match")
        receipt_path.write_bytes(saved_receipt)
        manifest_path = attempt / "manifest.json"
        saved_manifest = manifest_path.read_bytes()
        forged_manifest = json.loads(saved_manifest)
        forged_manifest["files"][0]["path"] = "../foreign.xml"
        altered_manifest = archive.encode(forged_manifest)
        forged = json.loads(saved_receipt)
        forged["manifest_sha256"] = hashlib.sha256(altered_manifest).hexdigest()
        receipt_path.write_bytes(archive.encode(forged))
        manifest_path.write_bytes(altered_manifest)
        self.refused(run_id, revision, attempt_id, "receipt does not match")
        receipt_path.write_bytes(saved_receipt)
        manifest_path.write_bytes(saved_manifest)
        local_binary = source / TRACE / "nested space/data.bin"
        local_binary.write_bytes(DATA[:-1] + b"?")
        self.refused(run_id, revision, attempt_id, "receipt does not match")
        local_binary.write_bytes(DATA)
        self.build("unrelated completed result", "dwaudit")
        new_revision = self.revision(run_id)
        self.assertGreater(new_revision, revision)
        self.refused(run_id, revision, attempt_id, "stale")
        with self.verify(run_id, new_revision, attempt_id) as (row, _):
            self.assertEqual(row["revision"], new_revision)
        self.assert_released(source)

    def test_av2_mount_swap_and_unrevisioned_job_pin_block_commit_or_yield(self):
        run_id, source, revision = self.raw_gate()
        attempt = self.cli(run_id, revision, copy=True)["attempt_id"]
        receipt_before = self.finals()[0].read_bytes()
        job = self.night / "queue/repin.job"
        displaced = self.volumes / "Displaced"

        def swap(phase):
            if phase == "before-final-check":
                self.mount.rename(displaced)
                self.mount.mkdir()

        failed = self.cli(run_id, revision, copy=True, point=swap, code=70)
        self.assertIn("identity changed", failed["reason"])
        self.mount.rename(self.volumes / "Substitution")
        displaced.rename(self.mount)
        self.refused(run_id, revision, failed["attempt_id"])
        with self.assertRaisesRegex(ERROR, "identity changed"):
            with self.verify(run_id, revision, attempt, step=swap):
                self.fail("substituted mount authorized simulation")
        self.mount.rename(self.volumes / "Second Substitution")
        displaced.rename(self.mount)

        def repin(phase):
            if phase == "before-final-check":
                job.write_text(f"cmd: echo '{source}/payload'\n")

        failed = self.cli(run_id, revision, copy=True, point=repin, code=70)
        self.assertIn("referenced by queue/repin.job", failed["reason"])
        self.assertEqual(self.revision(run_id), revision)
        self.refused(run_id, revision, attempt, "referenced by queue/repin.job")
        job.rename(self.root / "preserved fixture job")
        self.refused(run_id, revision, failed["attempt_id"])
        with self.assertRaisesRegex(ERROR, "referenced by queue/repin.job"):
            with self.verify(run_id, revision, attempt, step=repin):
                self.fail("new job pin authorized simulation")
        job.rename(self.root / "preserved second fixture job")
        self.assertEqual([path.read_bytes() for path in self.finals()], [receipt_before])

    def test_av2_keep_during_copy_or_later_verification_denies_eligibility(self):
        run_id, source, revision = self.raw_gate()
        previous = self.cli(run_id, revision, copy=True)["attempt_id"]

        def keep(phase):
            if phase == "before-final-check":
                protection.update_review(self.out, self.night, run_id, revision)

        failed = self.cli(run_id, revision, copy=True, point=keep, code=70)
        self.assertIn("stale", failed["reason"])
        self.refused(run_id, revision + 1, previous, "permanent keep")
        self.refused(run_id, revision + 1, failed["attempt_id"], "permanent keep")
        self.assert_released(source)


class Interruption(ArchiveFixture):
    def test_av3_contention_preserves_existing_proof(self):
        run_id, source, revision = self.raw_gate()
        previous = self.cli(run_id, revision, copy=True)["attempt_id"]
        before = self.tree(self.root)
        with protection.directory(source) as fd:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertIn("busy", self.cli(run_id, revision, copy=True, code=70)["reason"])
            self.refused(run_id, revision, previous, "busy")
            self.assertEqual(self.cli(run_id, revision)["status"], "PLAN")
        self.assertEqual(self.tree(self.root), before)
        with self.verify(run_id, revision, previous):
            pass

    def test_av3_short_write_full_disk_and_both_signals_at_both_points(self):
        run_id, source, revision = self.raw_gate()
        original = self.tree(source)
        previous = self.cli(run_id, revision, copy=True)
        earlier = Path(previous["receipt"]).read_bytes()
        attempts = set()

        def assert_partial(failed):
            attempt_id = failed["attempt_id"]
            self.assertNotIn(attempt_id, attempts)
            attempts.add(attempt_id)
            self.assertTrue(self.attempt(run_id, attempt_id).exists())
            self.refused(run_id, revision, attempt_id)
            self.assert_released(source)
            self.assertEqual(self.tree(source), original)
            self.assertEqual([path.read_bytes() for path in self.finals()], [earlier])

        for failure, reason in (("short", "short archive write"), ("full", "No space left")):
            with self.subTest(failure=failure):
                def fail_write(fd, body):
                    if failure == "short":
                        return os.write(fd, body[:-1])
                    raise OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))

                with patch.object(self.devices, "write", fail_write):
                    failed = self.cli(run_id, revision, copy=True, code=70)
                self.assertIn(reason, failed["reason"])
                assert_partial(failed)

        for signum in (signal.SIGINT, signal.SIGTERM):
            for when in ("copy-chunk", "before-publish"):
                with self.subTest(signal=signum, phase=when):
                    chunks = 0

                    def stop(phase):
                        nonlocal chunks
                        if phase == "copy-chunk":
                            chunks += 1
                        if phase == when and (when == "before-publish" or chunks == 5):
                            os.kill(os.getpid(), signum)

                    failed = self.cli(run_id, revision, copy=True, code=128 + signum, point=stop)
                    self.assertIn(signum.name, failed["reason"])
                    assert_partial(failed)
                    if when == "before-publish":
                        self.assertTrue((self.out / (
                            f".night-protection-archive-{run_id}-{failed['attempt_id']}.json.pending")).exists())
                    else:
                        partial = self.attempt(run_id, failed["attempt_id"]) / "payload" / TRACE
                        self.assertEqual((partial / "nested space/data.bin").stat().st_size, 2 * archive.CHUNK)

        retried = self.cli(run_id, revision, copy=True)
        self.assertNotIn(retried["attempt_id"], attempts)
        self.assertNotEqual(retried["attempt_id"], previous["attempt_id"])
        self.assertEqual(Path(previous["receipt"]).read_bytes(), earlier)
        self.assertEqual(self.tree(source), original)
        with self.verify(run_id, revision, retried["attempt_id"]):
            pass

    def test_av3_exclusive_failed_publish_and_lost_acknowledgement(self):
        run_id, source, revision = self.raw_gate()
        original = self.tree(source)
        publish = archive.publish_exclusive
        occupied = b"preexisting evidence"

        def collide(parent, pending, final):
            (self.out / final).write_bytes(occupied)
            publish(parent, pending, final)

        with patch.object(archive, "publish_exclusive", collide):
            failed = self.cli(run_id, revision, copy=True, code=70)
        self.assertIn("File exists", failed["reason"])
        self.assertEqual([path.read_bytes() for path in self.finals()], [occupied])
        self.refused(run_id, revision, failed["attempt_id"])
        self.assert_released(source)

        def lose_ack(phase):
            if phase == "after-publish":
                os.kill(os.getpid(), signal.SIGTERM)
                raise OSError(errno.EIO, "lost acknowledgement")

        failed_ack = self.cli(run_id, revision, copy=True, code=70, point=lose_ack)
        self.assertIn("lost acknowledgement", failed_ack["reason"])
        self.assertNotEqual(failed_ack["attempt_id"], failed["attempt_id"])
        existing = self.tree(self.root)
        with self.verify(run_id, revision, failed_ack["attempt_id"]) as (row, rows):
            self.assertEqual(row["state"], "REVIEWED")
            self.assertEqual(len(rows), 2)
        self.assertEqual(self.tree(self.root), existing)
        self.assertEqual(self.tree(source), original)
        self.assertEqual(len(self.finals()), 2)
        self.assert_released(source)

    def test_av3_signal_serialized_with_publication(self):
        run_id, source, revision = self.raw_gate()
        publish = archive.publish_exclusive

        def interrupt_commit(parent, pending, final):
            os.kill(os.getpid(), signal.SIGINT)
            publish(parent, pending, final)

        with patch.object(archive, "publish_exclusive", interrupt_commit):
            copied = self.cli(run_id, revision, copy=True)
        self.assertEqual(copied["status"], "ARCHIVED")
        self.assert_released(source)
        with self.verify(run_id, revision, copied["attempt_id"]):
            pass


def inspect():
    mount = Path("/")
    info = archive.read_volume(mount)
    volume_uuid = archive.canonical_uuid(info.get("VolumeUUID"))
    filesystem = os.stat(mount)
    result = subprocess.run(["/usr/bin/stat", "-f", "%d %i", str(mount)], check=True,
                            timeout=10, capture_output=True, text=True)
    actual = (filesystem.st_dev, filesystem.st_ino)
    if (info.get("MountPoint") != str(mount) or info.get("Internal") is not True
            or tuple(map(int, result.stdout.split())) != actual):
        raise ValueError("internal mount identity did not match")
    try:
        archive.volume_identity(mount, volume_uuid, info, archive.diskutil)
    except ValueError as exc:
        if "internal" not in str(exc):
            raise
    else:
        raise ValueError("internal mount passed archive destination admission")
    print(json.dumps(dict(mount=str(mount), volume_uuid=volume_uuid, internal=True,
                          device=actual[0], inode=actual[1], rejected=True)))


if __name__ == "__main__":
    if sys.argv[1:] == ["--inspect"]:
        inspect()
    else:
        unittest.main()
