"""Prepare, audit and detach the isolated read-only snapshot candidate."""

import argparse
import contextlib
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import signal
import stat
import subprocess
import sys
from xml.parsers.expat import ExpatError


def load_bench():
    path = Path(__file__).resolve().with_name("snapshot_engine_bench.py")
    spec = importlib.util.spec_from_file_location("snapshot_protection_bench", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


DEVICE = re.compile(r"/dev/disk[0-9]+(?:s[0-9]+)*")
TIMEOUT = {"create": 120, "attach": 60, "info": 15, "detach": 30}


def hdiutil(operation, *arguments):
    try:
        proc = subprocess.run(["/usr/bin/hdiutil", operation, *map(str, arguments)], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=TIMEOUT[operation])
    except subprocess.TimeoutExpired:
        raise B.Invalid("hdiutil " + operation + " timed out") from None
    B.need(proc.returncode == 0, f"hdiutil {operation} exited {proc.returncode}")
    return proc.stdout


def plist(output, operation):
    try:
        obj = plistlib.loads(output)
    except (ValueError, plistlib.InvalidFileException, TypeError, OverflowError, ExpatError):
        raise B.Invalid("invalid hdiutil " + operation + " plist") from None
    B.need(type(obj) is dict, "invalid hdiutil " + operation + " record")
    return obj


class Lifecycle:
    def __init__(self, root):
        B.components(root)
        self.root = Path(root)
        self.root_fact = B.private_protected_root(self.root)
        self.candidate = self.root / "candidate"
        self.image = self.root / "candidate.dmg"
        self.proof = self.root / "protected.json"
        self.receipt = self.root / "protected-lifecycle.jsonl"
        self.issued = self.root / "protected-proof-issued.json"
        self.receipt_pin = None

    def marker(self, step, **data):
        with B.owned_transition(), B.directory(self.root) as parent:
            B.need(B.private_protected_root(self.root) == self.root_fact, "replaced lifecycle scratch")
            prefix, pin = B.file_fact(self.receipt, private_mode=0o600)
            B.need(pin == self.receipt_pin, "replaced protection lifecycle receipt")
            content = prefix + B.frame({"step": step, **data})
            # A failed extension must leave the last complete receipt available for recovery.
            sibling = self.receipt.with_name("." + self.receipt.name + "." + B.ident())
            fd = os.open(sibling.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | B.NOFOLLOW, 0o600, dir_fd=parent)
            identity = None
            replaced = False
            try:
                with os.fdopen(fd, "wb", buffering=0) as handle:
                    info = os.fstat(fd)
                    identity = (info.st_dev, info.st_ino)
                    B.need(handle.write(content) == len(content), "short protection lifecycle write")
                    os.fsync(fd)
                observed, replacement = B.file_fact(sibling, private_mode=0o600)
                B.need(observed == content and (replacement["device"], replacement["inode"]) == identity,
                       "changed protection lifecycle replacement")
                B.need(B.private_protected_root(self.root) == self.root_fact
                       and B.file_fact(self.receipt, private_mode=0o600)[1] == pin,
                       "replaced protection lifecycle authority before publication")
                os.replace(sibling.name, self.receipt.name, src_dir_fd=parent, dst_dir_fd=parent)
                replaced = True
                self.receipt_pin = dict(replacement, path=str(self.receipt))
                B.need(B.file_fact(self.receipt, private_mode=0o600)[1] == self.receipt_pin,
                       "changed protection lifecycle publication")
            except ERRORS as primary:
                if not replaced:
                    try:
                        info = os.stat(sibling.name, dir_fd=parent, follow_symlinks=False)
                        B.need((info.st_dev, info.st_ino) == identity, "replaced protection lifecycle sibling")
                        os.unlink(sibling.name, dir_fd=parent)
                    except ERRORS as exc:
                        raise B.Invalid(str(primary) + "; lifecycle sibling cleanup: " + str(exc)) from primary
                raise

    def absent_mountpoint(self, expected):
        with B.directory(self.candidate) as fd:
            info = os.fstat(fd)
            B.need(B.directory_fact(self.candidate, private=True) == expected and not os.listdir(fd)
                   and B.mount_binding(fd)["target"] != str(self.candidate)
                   and (info.st_dev, info.st_ino) == (expected["device"], expected["inode"]),
                   "original empty mountpoint has not returned")

    def attachment(self, record):
        entries = record.get("system-entities")
        B.need(type(entries) is list and bool(entries), "missing image attachment entities")
        entities, mounts = [], []
        for entry in entries:
            B.need(type(entry) is dict, "malformed image attachment entity")
            device = entry.get("dev-entry")
            B.need(type(device) is str and DEVICE.fullmatch(device) and device not in entities,
                   "malformed or duplicate image attachment device")
            entities.append(device)
            if "mount-point" in entry:
                B.need(entry["mount-point"] == str(self.candidate), "image mounted outside intended target")
                mounts.append(device)
        B.need(len(mounts) == 1, "image has no uniquely mounted device")
        disk = re.match(r"/dev/disk[0-9]+", mounts[0]).group()
        B.need(all(re.match(r"/dev/disk[0-9]+", device).group() == disk for device in entities),
               "image has ambiguous device roots")
        return {"image": str(self.image), "entities": sorted(entities), "mounted": mounts[0]}

    def info(self):
        images = plist(hdiutil("info", "-plist"), "info").get("images")
        B.need(type(images) is list and all(type(image) is dict for image in images), "malformed hdiutil image list")
        matching = []
        for item in images:
            if item.get("image-path") == str(self.image):
                matching.append(item)
                continue
            path = item.get("image-path")
            B.need(not (type(path) is str and os.path.normpath(path) in (str(self.image), str(self.image)[8:])),
                   "ambiguous canonical image path")
            entries = item.get("system-entities")
            if type(entries) is list:
                B.need(not any(type(entry) is dict and entry.get("mount-point") == str(self.candidate)
                               for entry in entries), "intended mountpoint belongs to another image")
        B.need(len(matching) <= 1, "image attachment is ambiguous")
        if not matching:
            return None
        record = matching[0]
        try:
            B.need(not record.get("shadow-path"), "image unexpectedly attached with a shadow")
            result = self.attachment(record)
        except B.Invalid as primary:
            entities = record.get("system-entities")
            devices = [] if type(entities) is not list else [
                entry["dev-entry"] for entry in entities if type(entry) is dict
                and type(entry.get("dev-entry")) is str and DEVICE.fullmatch(entry["dev-entry"])]
            try:
                self.marker("mapping-error", image=str(self.image), devices=sorted(devices), reason=str(primary))
            except ERRORS as exc:
                raise B.Invalid(str(primary) + "; mapping receipt: " + str(exc)) from primary
            raise
        for other in images:
            if other is record or type(other.get("system-entities")) is not list:
                continue
            B.need(not any(type(entry) is dict and entry.get("dev-entry") in result["entities"]
                           for entry in other["system-entities"]), "image device also belongs to another mapping")
        return result

    def records(self):
        B.need(B.private_protected_root(self.root) == self.root_fact, "replaced lifecycle scratch")
        data, pin = B.file_fact(self.receipt, private_mode=0o600)
        B.need(self.receipt_pin is None or pin == self.receipt_pin, "replaced protection lifecycle receipt")
        rows = [B.parse((line + "\n").encode()) for line in B.lines(data)]
        B.need(data == b"".join(B.frame(row) for row in rows) and rows
               and rows[0] == {"step": "start", "version": 1, "root": self.root_fact,
                               "image": str(self.image), "source": str(self.root / "source")},
               "invalid protection lifecycle start")
        phases = ("mountpoint", "before", "create-started", "backing", "attach-started", "attached", "after", "proof-started")
        setup = {}
        later = False
        detached = False
        for row in rows[1:]:
            step = row["step"]
            if step in phases:
                B.need(not later and len(setup) < len(phases) and phases[len(setup)] == step,
                       "out-of-order protection lifecycle phase")
                setup[step] = row
            else:
                later = True
                B.need(step in ("prepare-error", "audit", "audit-error", "cleanup",
                                "before-detach", "detached", "cleanup-error", "mapping-error"),
                       "unknown protection lifecycle phase")
                if step == "detached":
                    B.need(row["mapping"] is None, "invalid confirmed removal receipt")
                    detached = True
        self.receipt_pin = pin
        return setup, detached


def compare_copy(source, copied):
    def content(entries):
        return {name: (fact["type"], fact.get("sha256"), fact["length"] if "sha256" in fact else None)
                for name, fact in entries.items()}

    B.need(content(source) == content(copied), "read-only copy differs from staged source")


def fragment(lifecycle, pin):
    return {"proofSHA": pin["sha256"],
            "protectedComparison": {"version": 1, "proof": str(lifecycle.proof), "batch": B.PROTECTED_BATCH},
            "pins": {str(lifecycle.proof): pin}}


def prepare(lifecycle, source):
    B.need(source == str(lifecycle.root / "source"), "source outside its canonical staging slot")
    B.need(not any(os.path.lexists(path) for path in
                   (lifecycle.candidate, lifecycle.image, lifecycle.proof, lifecycle.receipt, lifecycle.issued)),
           "protection destinations already exist")
    B.write(lifecycle.receipt, B.frame({"step": "start", "version": 1, "root": lifecycle.root_fact,
                                       "image": str(lifecycle.image), "source": source}))
    lifecycle.records()
    proof_sha = None
    try:
        source = Path(source)
        with B.directory(source) as fd:
            staged, _ = B.protected_tree(fd, source)
        B.private_dir(lifecycle.candidate)
        mountpoint = B.directory_fact(lifecycle.candidate, private=True)
        lifecycle.marker("mountpoint", fact=mountpoint)
        lifecycle.absent_mountpoint(mountpoint)
        B.need(lifecycle.info() is None, "protected image is already attached")
        lifecycle.marker("before", mapping=None)
        lifecycle.marker("create-started")
        B.check_interruption()
        hdiutil("create", "-format", "UDRO", "-fs", "HFS+", "-srcfolder", source, lifecycle.image)
        with B.directory(lifecycle.root) as parent:
            fd = os.open(lifecycle.image.name, os.O_RDONLY | B.NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            try:
                info = B.validate_fd(fd, lifecycle.image, False)
                B.need(info.st_uid == os.geteuid(), "image backing has unexpected owner")
                os.fchmod(fd, 0o400)
                # Python exposes chflags by path; require the same descriptor binding around it.
                B.validate_fd(fd, lifecycle.image, False)
                os.chflags(lifecycle.image, info.st_flags | stat.UF_IMMUTABLE, follow_symlinks=False)
                backing = B.backing_fact(fd, lifecycle.image, full=True)
            finally:
                os.close(fd)
        lifecycle.marker("backing", fact=backing)
        lifecycle.absent_mountpoint(mountpoint)
        B.need(lifecycle.info() is None, "protected image attached before authorized staging attach")
        lifecycle.marker("attach-started", mapping=None)
        B.check_interruption()
        answer = plist(hdiutil("attach", "-readonly", "-owners", "on", "-nobrowse", "-noautoopen",
                              "-mountpoint", lifecycle.candidate, "-plist", lifecycle.image), "attach")
        B.need(not answer.get("shadow-path"), "attach returned an unexpected shadow")
        attachment = lifecycle.attachment(answer)
        lifecycle.marker("attached", mapping=attachment)
        B.need(lifecycle.info() == attachment, "attach result differs from current image mapping")
        lifecycle.marker("after", mapping=attachment)
        with B.directory(lifecycle.candidate) as fd:
            mount = B.mount_binding(fd)
            B.need(mount["source"] == attachment["mounted"] and mount["target"] == str(lifecycle.candidate)
                   and mount["type"] == "hfs" and mount["readOnly"] is True
                   and os.fstat(fd).st_dev != mountpoint["device"],
                   "mounted candidate is not the fresh read-only image")
            entries, metadata = B.protected_tree(fd, lifecycle.candidate, mount=mount)
        with B.directory(source) as fd:
            B.need(B.protected_tree(fd, source)[0] == staged, "source changed while preparing image")
        compare_copy(staged, entries)
        manifest = {"version": 1, "root": lifecycle.root_fact, "mountpoint": mountpoint,
                    "backing": backing, "attachment": attachment, "mount": mount,
                    "entries": [[name, entries[name]] for name in B.ordered_names(entries)], "volumeMetadata": metadata}
        with contextlib.ExitStack() as stack:
            view = B.ProtectedView(manifest, *B.protected_hold(stack, lifecycle.proof, manifest))
            view.check_paths()
        B.need(lifecycle.info() == attachment, "image mapping changed while preparing proof")
        content = B.frame(manifest)
        proof_sha = B.sha(content)
        lifecycle.marker("proof-started", sha256=proof_sha)
        B.check_interruption()
        B.write(lifecycle.proof, content)
        pin = B.digest_fact(lifecycle.proof)
        B.need(pin["sha256"] == proof_sha, "protected proof changed during write")
        # A torn publication receipt must not destroy the prior detach authority.
        B.write(lifecycle.issued, B.frame({"version": 1, "proof": pin}))
        publication = B.frame(fragment(lifecycle, pin))
        B.check_interruption()
        B.need(sys.stdout.buffer.write(publication) == len(publication), "short protected proof publication")
        sys.stdout.buffer.flush()
        B.check_interruption()
    except BaseException as primary:
        with B.owned_transition():
            errors = []
            try:
                lifecycle.marker("prepare-error", reason=str(primary))
            except ERRORS as exc:
                errors.append(str(exc))
            try:
                complete = (proof_sha is not None and os.path.lexists(lifecycle.proof)
                            and B.digest_fact(lifecycle.proof, empty=True)["sha256"] == proof_sha)
                cleanup(lifecycle, proof_sha if complete else "--partial")
            except ERRORS as exc:
                errors.append(str(exc))
        if errors:
            raise B.Invalid(str(primary) + "; protection recovery: " + "; ".join(errors)) from primary
        raise


def reviewed(lifecycle, digest, setup):
    B.need(re.fullmatch(r"[0-9a-f]{64}", digest), "malformed reviewed proof digest")
    B.need(setup.get("proof-started", {}).get("sha256") == digest, "missing reviewed proof receipt")
    manifest, pin = B.protection_manifest(lifecycle.proof, digest=digest)
    B.need(manifest["mountpoint"] == setup["mountpoint"]["fact"] and manifest["backing"] == setup["backing"]["fact"]
           and manifest["attachment"] == setup["attached"]["mapping"] == setup["after"]["mapping"],
           "reviewed proof differs from lifecycle receipt")
    return manifest, pin


def verify(lifecycle, digest):
    try:
        setup, detached = lifecycle.records()
        B.need(not detached, "protected image lifecycle has already ended")
        manifest, pin = reviewed(lifecycle, digest, setup)
        issued, _ = B.file_fact(lifecycle.issued, private_mode=0o600)
        B.need(issued == B.frame({"version": 1, "proof": pin}), "protected proof publication receipt differs")
        attachment = manifest["attachment"]
        B.need(lifecycle.info() == attachment, "reviewed image mapping changed")
        with contextlib.ExitStack() as stack:
            view = B.ProtectedView(manifest, *B.protected_hold(stack, lifecycle.proof, manifest))
            view.check_paths(full=True)
            view.check_tree(full=True)
            view.check_paths()
        B.need(B.digest_fact(lifecycle.proof) == pin and lifecycle.info() == attachment,
               "reviewed image mapping or proof changed during audit")
        lifecycle.marker("audit", sha256=digest, mapping=attachment)
        return fragment(lifecycle, pin)
    except ERRORS as primary:
        try:
            lifecycle.marker("audit-error", reason=str(primary))
        except ERRORS as exc:
            raise B.Invalid(str(primary) + "; audit receipt: " + str(exc)) from primary
        raise


def cleanup(lifecycle, digest):
    receipt_errors = []

    def record(step, **data):
        try:
            lifecycle.marker(step, **data)
        except ERRORS as exc:
            receipt_errors.append(str(exc))

    try:
        setup, detached = lifecycle.records()
        partial = digest == "--partial"
        manifest = None
        if partial:
            B.need(not os.path.lexists(lifecycle.issued), "partial recovery refused after proof publication")
            if os.path.lexists(lifecycle.proof):
                pending = setup.get("proof-started")
                B.need(pending is not None and B.digest_fact(lifecycle.proof, empty=True)["sha256"] != pending["sha256"],
                       "partial recovery refused for complete or unrelated proof")
        else:
            manifest, _ = reviewed(lifecycle, digest, setup)
        mountpoint = setup.get("mountpoint", {}).get("fact")
        mapping = lifecycle.info()
        record("cleanup", mapping=mapping)
        if mapping is None:
            if mountpoint is not None:
                lifecycle.absent_mountpoint(mountpoint)
            else:
                B.need(partial and not os.path.lexists(lifecycle.candidate), "unproved original mountpoint")
            record("detached", mapping=None, mountpoint=mountpoint)
        else:
            B.need(not detached, "protected image unexpectedly reattached after completed cleanup")
            recorded = setup.get("after", setup.get("attached", {})).get("mapping")
            B.need("attach-started" in setup and setup["before"]["mapping"] is None and mountpoint is not None
                   and (recorded == mapping or partial and recorded is None),
                   "fresh image mapping does not match detach authority")
            backing = setup["backing"]["fact"]
            with B.directory(lifecycle.root) as parent, B.directory(lifecycle.candidate) as mounted:
                with B.opened_member(parent, lifecycle.image) as (fd, _):
                    mount = B.mount_binding(mounted)
                    B.need(B.backing_fact(fd, lifecycle.image) == {k: v for k, v in backing.items() if k != "sha256"}
                           and mount["type"] == "hfs" and mount["readOnly"] is True and mount["target"] == str(lifecycle.candidate)
                           and mount["source"] == mapping["mounted"] and os.fstat(mounted).st_dev != mountpoint["device"],
                           "detach image backing or mounted device changed")
                    if manifest is not None:
                        root = {k: v for k, v in manifest["entries"][0][1].items() if k != "children"}
                        B.need(B.protected_identity(mounted, lifecycle.candidate, True) == root and mount == manifest["mount"],
                               "detach mounted root differs from approval")
            record("before-detach", mapping=mapping, mount=mount)
            # Incidental recording errors cannot replace the verified setup authority.
            B.need(lifecycle.records() == (setup, detached), "protection detach receipt authority changed")
            B.need(lifecycle.info() == mapping, "image mapping changed immediately before detach")
            detach_error = None
            try:
                hdiutil("detach", mapping["mounted"])
            except ERRORS as exc:
                detach_error = exc
            try:
                B.need(lifecycle.info() is None, "protected image remains attached")
                lifecycle.absent_mountpoint(mountpoint)
            except ERRORS as exc:
                if detach_error is not None:
                    raise B.Invalid(str(detach_error) + "; detach verification: " + str(exc)) from detach_error
                raise
            record("detached", mapping=None, mountpoint=mountpoint)
            if detach_error is not None:
                raise detach_error
    except ERRORS as primary:
        record("cleanup-error", reason=str(primary))
        if receipt_errors:
            raise B.Invalid(str(primary) + "; cleanup receipt: " + "; ".join(receipt_errors)) from primary
        raise
    if receipt_errors:
        record("cleanup-error", reason="; ".join(receipt_errors))
        raise B.Invalid("cleanup receipt: " + "; ".join(receipt_errors))


def main(argv):
    global B, ERRORS
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("command", choices=("prepare", "verify", "cleanup"))
    parser.add_argument("root")
    parser.add_argument("binding", nargs="?")
    parser.add_argument("--partial", action="store_true")
    args = parser.parse_args(argv)
    candidate = Path(args.root) / "candidate"
    if (not sys.flags.isolated or not sys.dont_write_bytecode
            or Path(__file__).resolve().is_relative_to(candidate) or Path.cwd().is_relative_to(candidate)):
        print("protection CLI requires -IB and invocation outside the candidate", file=sys.stderr)
        return 2
    B = load_bench()
    ERRORS = (B.Invalid, B.Cancelled, OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError)
    try:
        for signum in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            signal.signal(signum, B.receive_signal)
        B.need(args.binding is None if args.partial else args.binding is not None, "missing or conflicting binding")
        B.need(not args.partial or args.command == "cleanup", "partial form only applies to cleanup")
        lifecycle = Lifecycle(args.root)
        if args.command == "cleanup":
            with B.owned_transition():
                cleanup(lifecycle, "--partial" if args.partial else args.binding)
            B.check_interruption()
        elif args.command == "prepare":
            prepare(lifecycle, args.binding)
        else:
            result = verify(lifecycle, args.binding)
            sys.stdout.buffer.write(B.frame(result))
            sys.stdout.buffer.flush()
        return 0
    except ERRORS as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
