"""Run and verify the local serial ordered family owner."""

from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import signal
import stat
import sys
import uuid


class FamilyStop(Exception):
    pass




def private_fact(B, path, fd):
    info = B.validate_fd(fd, path, True)
    B.need(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
           "nonprivate ordered directory: " + str(path))
    return {"path": str(path), "device": info.st_dev, "inode": info.st_ino}


def make_directory(B, path, parent):
    private_fact(B, path.parent, parent)
    os.mkdir(path.name, mode=0o700, dir_fd=parent)
    os.fsync(parent)
    private_fact(B, path.parent, parent)


def session_descriptor(B, config, script, recovery):
    pins = config["pins"]
    cwd = Path(config["cwd"])
    descriptors = [Path(path) for path in pins if Path(path).name == "snapshot-order-session.json"]
    B.need(len(descriptors) == 1 and not descriptors[0].is_relative_to(cwd)
           and all(str(path) in pins for path in (script, recovery)), "missing exclusive ordered runner pins")
    descriptor, = descriptors
    for path in (config["inputPath"], config["approval"]["path"], *pins):
        B.components(path)
    for path in (script, recovery):
        B.need(B.digest_fact(path) == pins[str(path)], "changed ordered runner code pin")
    raw, pin = B.file_fact(descriptor)
    B.need(pin == pins[str(descriptor)], "changed ordered session descriptor pin")
    value = B.parse(raw)
    B.fields(value, "version session scheduleID versions base")
    B.fields(value["versions"], "build worker readiness")
    B.fields(value["base"], "path device inode")
    B.need(type(value["version"]) is int and value["version"] == 1
           and type(value["session"]) is str and str(uuid.UUID(value["session"])) == value["session"]
           and all(type(text) is str and text for text in (value["scheduleID"], *value["versions"].values())),
           "invalid ordered session descriptor identity")
    base = value["base"]
    B.need(type(base["path"]) is str and base["path"].startswith("/private/tmp/")
           and all(type(base[name]) is int and base[name] >= 0 for name in ("device", "inode")),
           "invalid ordered session base fact")
    B.components(base["path"])
    for reserved in (config["cwd"], config["inputPath"], config["approval"]["path"], config["sharedHome"]["path"], *pins):
        path = Path(base["path"])
        B.need(not path.is_relative_to(reserved) and not Path(reserved).is_relative_to(path),
               "ordered session base overlaps reserved path: " + reserved)
    return value, pin




class Authority:
    """An exclusive immutable chain, with a separate first-stop record."""

    def __init__(self, B, path, fd, session):
        self.B, self.path, self.fd, self.session = B, path, fd, session
        self.directory = private_fact(B, path, fd)
        self.records = []
        self.owned = False

    def check_directory(self):
        self.B.need(private_fact(self.B, self.path, self.fd) == self.directory,
                    "ordered authority directory changed")

    def frame(self, kind, value):
        previous = self.records[-1][1]["sha256"] if self.records else None
        return self.B.frame({"version": 1, "session": self.session, "previousSHA": previous,
                             "kind": kind, "value": value})

    def record(self, name):
        return self.B.file_fact(self.path / name, private_mode=0o600)

    def verify(self):
        B = self.B
        self.check_directory()
        B.need(set(os.listdir(self.fd)) == {f"{index}.json" for index in range(len(self.records))},
               "unexpected, missing or terminal ordered authority record")
        for index, record in enumerate(self.records):
            B.need(self.record(f"{index}.json") == record, "ordered authority record changed")
        self.check_directory()

    def write(self, name, raw):
        B = self.B
        B.need(self.owned, "ordered authority is unclaimed")
        self.check_directory()
        path = self.path / name
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
        fd = os.open(name, flags, 0o600, dir_fd=self.fd)
        with os.fdopen(fd, "wb") as stream:
            B.need(stream.write(raw) == len(raw), "short ordered authority write")
            stream.flush()
            info = B.validate_fd(fd, path, False)
            B.need(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600,
                   "nonprivate ordered authority record")
            os.fsync(fd)
        os.fsync(self.fd)
        self.check_directory()
        data, pin = self.record(name)
        B.need(raw == data and (pin["device"], pin["inode"]) == (info.st_dev, info.st_ino),
               "ordered authority write differs at readback")
        return data, pin

    def append(self, kind, value):
        with self.B.owned_transition():
            self.verify()
            self.records.append(self.write(f"{len(self.records)}.json", self.frame(kind, value)))

    def stop(self, reason, evidence):
        # An interrupted append may leave another file. Bind the last verified record.
        self.write("stop.json", self.frame("stop", {"reason": reason, "evidence": evidence}))

    def recover(self, claim, first, end):
        B = self.B
        self.check_directory()
        names = set(os.listdir(self.fd))
        B.need("stop.json" not in names, "ordered authority already records a terminal stop")
        B.need(2 <= len(names) <= 2 + 2 * (end - first)
               and names == {f"{index}.json" for index in range(len(names))}, "ordered authority is incomplete or has a gap")
        admission, history = None, []
        for index in range(len(names)):
            name = f"{index}.json"
            raw, pin = self.record(name)
            row = B.parse(raw)
            B.fields(row, "version session previousSHA kind value")
            kind, value = row["kind"], row["value"]
            B.need(raw == self.frame(kind, value), "ordered authority chain or record frame differs")
            if index == 0:
                B.need(kind == "claim" and B.frame(value) == B.frame(claim), "ordered session claim differs")
                self.owned = True
            elif index == 1:
                B.need(kind == "admission", "missing ordered session admission")
                admission = value
            elif kind == "freeze":
                B.fields(value, "index originalFreeze")
                B.need((not history or history[-1]["closure"] is not None)
                       and type(value["index"]) is int and value["index"] == first + len(history) < end,
                       "ordered authority has a misplaced freeze")
                history.append(dict(value, closure=None))
            else:
                B.fields(value, "index status observed report seal")
                B.need(kind == "closure" and history and history[-1]["closure"] is None
                       and type(value["index"]) is int and value["index"] == history[-1]["index"]
                       and type(value["status"]) is int and value["status"] == 0,
                       "ordered authority has a misplaced closure")
                history[-1]["closure"] = value
            fd = os.open(name, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=self.fd)
            try:
                info = B.validate_fd(fd, self.path / name, False)
                B.need((info.st_dev, info.st_ino, info.st_size) == (pin["device"], pin["inode"], pin["length"])
                       and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600,
                       "ordered authority record changed before sync")
                os.fsync(fd)
            finally:
                os.close(fd)
            self.records.append((raw, pin))
        os.fsync(self.fd)
        self.verify()
        return admission, history


class SerialRun:
    def __init__(self, E, config, descriptor, descriptor_pin, script, recovery):
        self.E, self.B, self.config = E, E.B, config
        self.descriptor, self.descriptor_pin = descriptor, descriptor_pin
        self.base = Path(descriptor["base"]["path"])
        self.outer = self.base / "engine"
        self.recovery_path = self.base / "recovery"
        self.selection_path = str(self.outer / "selection/proof.json")
        self.first = config["ordered"]["first"]
        self.end = self.first + config["ordered"]["count"]
        self.code_paths = (script, recovery, E.HERE / "snapshot_engine.py", E.HERE / "snapshot_engine_bench.py",
                           E.HERE / "snapshot_engine_coordinator.py")
        self.code_pins = [config["pins"][str(path)] for path in self.code_paths]
        self.completion = None
        self.authority = self.recovery = None
        self.directories = {}
        self.evidence = {}
        self.stopped = False

    def home_fact(self):
        expected = self.config["sharedHome"]
        info = self.B.validate_fd(self.home, expected["path"], True)
        mode = stat.S_IMODE(info.st_mode)
        self.B.need((info.st_dev, info.st_ino) == (expected["device"], expected["inode"])
                    and info.st_uid == os.geteuid() and mode == 0o700, "ordered HOME binding or ownership changed")
        return dict(expected, uid=info.st_uid, gid=info.st_gid, mode=mode)

    def limits(self):
        self.B.check_interruption()
        self.E.deadline(self.config, self.config["deadlineNS"])
        self.B.approved_deadline(self.config)

    def check(self):
        B = self.B
        self.limits()
        B.need(not self.stopped, "ordered serial owner is stopped")
        B.need(private_fact(B, self.base, self.base_fd) == self.descriptor["base"], "ordered base changed")
        B.need(self.home_fact() == self.original_home, "ordered HOME changed")
        B.need(B.digest_fact(self.config["inputPath"]) == self.input_pin
               and B.digest_fact(self.config["approval"]["path"]) == self.approval_pin,
               "ordered input or approval fact changed")
        for pin in (*self.code_pins, self.descriptor_pin):
            B.need(B.digest_fact(pin["path"]) == pin, "changed ordered authority pin: " + pin["path"])
        for path, pin in self.directories.items():
            B.need(B.frame(B.directory_fact(path, private=True)) == B.frame(pin), "changed ordered tree: " + str(path))
        if self.authority is not None:
            self.authority.verify()
        self.limits()
        B.check_interruption()

    def publish(self, parent, source, target):
        B = self.B
        # The exclusive rename is the commit point. A later signal cannot roll it back.
        blocked = set(B.PROTECTED_SIGNALS)
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
        try:
            self.check()
            B.need(private_fact(B, self.recovery_path, parent) == self.directories[self.recovery_path],
                   "ordered publication directory changed")
            self.limits()
            if signal.sigpending().intersection(blocked):
                raise B.Cancelled("cancelled before ordered publication")
            self.coordinator.exclusive_rename(parent, source, target)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)

    def scope(self, pin, proof):
        return {"version": 1, "session": self.descriptor["session"], "outer": str(self.outer),
                "scheduleID": self.descriptor["scheduleID"], "versions": self.descriptor["versions"], "selection": pin,
                "config": dict(self.config, fullID=proof["fullID"], selector=proof["selector"])}

    def open(self, R, fresh, held):
        B, E = self.B, self.E
        self.check()
        authority = self.base / "authority"
        with B.owned_transition():
            if fresh:
                B.need(not os.listdir(self.base_fd), "fresh ordered session base is occupied")
                make_directory(B, authority, self.base_fd)
            fd = held.enter_context(B.directory(authority))
            self.authority = Authority(B, authority, fd, self.descriptor["session"])
            claim = {"base": self.descriptor["base"], "authority": self.authority.directory, "home": self.original_home,
                     "descriptor": self.descriptor_pin, "input": self.input_pin, "approval": self.approval_pin,
                     "config": self.config}
            if fresh:
                self.authority.owned = True
                self.authority.append("claim", claim)

        fixed = (self.outer, self.outer / "report", self.outer / "selection")
        if fresh:
            self.check()
            make_directory(B, self.outer, self.base_fd)
            outer_fd = held.enter_context(B.directory(self.outer))
            make_directory(B, fixed[1], outer_fd)
            self.directories.update((path, B.directory_fact(path, private=True)) for path in fixed[:2])
            E.checked_inputs(self.config)
            self.check()
            selection_path, proof = E.selection(self.config, self.outer)
            B.need(selection_path == self.selection_path, "ordered selection path changed")
            raw, pin = B.file_fact(self.selection_path)
            B.need(raw == B.frame(proof), "ordered selection proof differs from the fresh result")
            self.directories[fixed[2]] = B.directory_fact(fixed[2], private=True)
            self.check()
            scope = self.scope(pin, proof)
            with B.owned_transition():
                owner, directory, header = R.create(E, self.publish, self.recovery_path, scope)
                self.recovery = held.enter_context(owner)
                self.directories[self.recovery_path] = dict(directory)
            self.check()
            self.authority.append("admission", {"scope": scope, "directories": [self.directories[path] for path in fixed],
                                                "recoveryDirectory": dict(directory), "recoveryHeader": dict(header)})
        else:
            admission, history = self.authority.recover(claim, self.first, self.end)
            B.fields(admission, "scope directories recoveryDirectory recoveryHeader")
            B.need(type(admission["directories"]) is list and len(admission["directories"]) == len(fixed),
                   "missing independent engine directory pins")
            self.directories.update(B.strict_zip(fixed, admission["directories"]))
            self.directories[self.recovery_path] = admission["recoveryDirectory"]
            self.check()
            outer_fd = held.enter_context(B.directory(self.outer))
            pin = admission["scope"]["selection"]
            B.need(B.digest_fact(self.selection_path) == pin, "original ordered selection pin changed")
            proof = E.selection_validate(self.selection_path, self.config)
            B.need(B.digest_fact(self.selection_path) == pin
                   and B.frame(self.scope(pin, proof)) == B.frame(admission["scope"]), "original ordered scope changed")
            self.check()
            with B.owned_transition():
                owner = R.recover(E, self.publish, self.recovery_path, admission["scope"], history=history,
                                  directory_pin=admission["recoveryDirectory"], header_pin=admission["recoveryHeader"])
                self.recovery = held.enter_context(owner)
        self.check()
        return outer_fd, pin, proof

    def boundary(self, outer_fd, snapshot):
        B = self.B
        self.check()
        B.need(not snapshot["terminal"] and not snapshot["uncertainty"] and not snapshot["possiblyStarted"]
               and snapshot["untouchedPreparation"] is None, "ordered recovery has a stopped or occupied boundary")
        index = snapshot["nextIndex"]
        boundary = self.end if index is None else index
        B.need(self.first <= boundary <= self.end and (index is None or index < self.end)
               and {entry["key"][1] for entry in snapshot["entries"]} == set(range(self.first, boundary)),
               "ordered recovery prefix or successor differs")
        groups = {f"group-{number}" for number in range(self.first, boundary)}
        B.need(private_fact(B, self.outer, outer_fd) == self.directories[self.outer]
               and set(os.listdir(outer_fd)) == groups | {"report", "selection"}
               and set(os.listdir(self.base_fd)) == {"engine", "recovery", "authority"},
               "ordered engine contains an occupied successor or changed group set")
        for name in groups:
            B.directory_fact(self.outer / name, private=True)
        return index

    def dispatch(self, outer_fd, index, pin, proof):
        B, E = self.B, self.E
        group = self.outer / f"group-{index}"
        self.evidence = {"index": index}
        inventories = E.checked_inputs(self.config)
        B.need(B.digest_fact(self.selection_path) == pin and E.selection_validate(self.selection_path, self.config) == proof
               and B.digest_fact(self.selection_path) == pin, "ordered selection proof changed")
        self.check()
        make_directory(B, group, outer_fd)
        with B.directory(group) as parent:
            make_directory(B, group / "report", parent)
            self.directories[group] = private_fact(B, group, parent)
        self.directories[group / "report"] = B.directory_fact(group / "report", private=True)
        work, freeze, original = E.prepare(dict(self.config, groupIndex=index), group, B.FAMILY_INTENT,
                                            self.selection_path, proof, verified_inventories=inventories)
        expected_config = dict(self.scope(pin, proof)["config"], groupIndex=index)
        B.need(freeze["selection"] == pin and B.frame(freeze["config"]) == B.frame(expected_config),
               "ordered preparation selection or scope differs")
        original_pin = dict(original[1])
        self.evidence["originalFreeze"] = original_pin
        self.check()
        self.authority.append("freeze", {"index": index, "originalFreeze": original_pin})
        self.check()
        handle = self.recovery.permit(freeze, original_pin)
        B.need(handle is not None, "ordered recovery did not grant a live permit")
        self.check()
        status, report = E.family_report(freeze["config"], group, work, freeze, original, self.selection_path,
                                         self.home, None, None)
        self.evidence["status"] = status
        self.check()
        B.need(type(status) is int and status in (0, 1, 2) and report["status"] == status, "invalid ordered family status")
        if status == 2:
            raise B.Invalid(next(iter(report["errors"]), "ordered family failed"))
        report_raw, report_pin = B.file_fact(group / "report/report.json")
        seal_path = group / "report/raw-seal.json"
        B.need(report_raw == B.frame(report) and report["proofs"]["seal"] == str(seal_path),
               "changed ordered group result or seal path")
        closure = {"index": index, "status": status, "observed": len(report["prefix"]),
                   "report": report_pin, "seal": B.digest_fact(seal_path)}
        self.evidence["closure"] = closure
        E.check_ordered_seal(closure, protected="protectedComparison" in self.config)
        self.check()
        if status == 1:
            reason = f"ordered group {index} stopped: {report['terminal']['first']['reason']}"
            if report["cleanupLog"] == [] and report["terminal"]["secondary"] == []:
                raise FamilyStop(reason)
            raise B.Invalid(reason)
        self.authority.append("closure", closure)
        self.check()
        snapshot = self.recovery.accept(handle, closure)
        self.check()
        B.need(snapshot["nextIndex"] == (index + 1 if index + 1 < self.end else None),
               "ordered acceptance did not acknowledge the next boundary")
        return snapshot

    def stop(self, exc):
        B = self.B
        self.stopped = True
        reason = str(exc) or type(exc).__name__
        failures = []
        with B.owned_transition():
            if self.recovery is not None:
                try:
                    terminal = self.recovery.snapshot["terminal"]
                    if terminal is not None:
                        reason = terminal["reason"]
                except Exception as failure:
                    failures.append("recovery terminal: " + str(failure))
            if self.authority is not None and self.authority.owned:
                try:
                    B.need(private_fact(B, self.base, self.base_fd) == self.descriptor["base"], "ordered base changed at stop")
                    self.authority.stop(reason, self.evidence)
                except Exception as failure:
                    failures.append("authority stop: " + str(failure))
            if self.recovery is not None:
                try:
                    self.recovery.stop(reason, self.evidence)
                except Exception as failure:
                    failures.append("recovery stop: " + str(failure))
            try:
                B.check_interruption()
            except B.Cancelled:
                return_code = 2
            else:
                return_code = 1 if isinstance(exc, FamilyStop) and not failures else 2
        print(reason, *failures, sep="\n", file=sys.stderr)
        return return_code


    def run(self, R, coordinator, fresh):
        B = self.B
        self.coordinator = coordinator
        with B.directory(self.base) as self.base_fd:
            fcntl.flock(self.base_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            B.need(private_fact(B, self.base, self.base_fd) == self.descriptor["base"], "wrong ordered session base")
            with self.E.shared_home(self.config, (str(self.base),), initially_empty=fresh) as self.home, ExitStack() as held:
                self.original_home = self.home_fact()
                self.input_pin = B.digest_fact(self.config["inputPath"])
                self.approval_pin = B.digest_fact(self.config["approval"]["path"])
                B.need(self.input_pin["sha256"] == self.config["inputSHA"]
                       and self.approval_pin["sha256"] == self.config["approval"]["sha256"], "ordered inputs or approval changed")
                try:
                    outer_fd, selection_pin, proof = self.open(R, fresh, held)
                    snapshot = self.recovery.snapshot
                    while (index := self.boundary(outer_fd, snapshot)) is not None:
                        snapshot = self.dispatch(outer_fd, index, selection_pin, proof)
                    self.completion = self.receipt(snapshot)
                    self.check()
                    return 0
                except Exception as exc:
                    self.completion = None
                    return self.stop(exc)

    def receipt(self, snapshot):
        B = self.B
        groups, _, _ = B.ordered_inputs(self.config)
        keys = [(self.descriptor["scheduleID"], index, ordinal)
                for index in range(self.first, self.end)
                for ordinal in range(1, len(groups[index - 1]["states"]) + 1)]
        B.need(all(snapshot[key] is None for key in ("terminal", "uncertainty", "untouchedPreparation", "nextIndex"))
               and not snapshot["possiblyStarted"] and [tuple(entry["key"]) for entry in snapshot["entries"]] == keys,
               "ordered range lacks its exact acknowledged entries")
        self.check()
        pins = [pin for _, pin in self.authority.records]
        B.need(len(pins) == 2 + 2 * (self.end - self.first), "incomplete ordered authority chain")
        return B.frame({"descriptor": self.descriptor, "first": self.first, "end": self.end,
                        "authority": pins, "tip": pins[-1], "records": self.recovery.completed_records()})


def verify_receipt(E, receipt):
    """Revalidate independently pinned authority, commits and seals without opening dispatch."""
    B = E.B
    B.fields(receipt, "descriptor first end authority tip records")
    descriptor = receipt["descriptor"]
    authority = Path(descriptor["base"]["path"]) / "authority"
    first, end = receipt["first"], receipt["end"]
    pins, records = receipt["authority"], receipt["records"]
    B.need(first < end and len(pins) == 2 + 2 * (end - first) and pins[-1] == receipt["tip"],
           "incomplete range authority receipt")
    values, previous = [], None
    with B.directory(authority) as fd:
        B.need(set(os.listdir(fd)) == {f"{index}.json" for index in range(len(pins))}, "stopped or changed authority")
        for index, pin in enumerate(pins):
            raw, actual = B.file_fact(authority / f"{index}.json", private_mode=0o600)
            row = B.parse(raw)
            kind = ("claim", "admission")[index] if index < 2 else ("freeze", "closure")[index % 2]
            B.need(actual == pin and raw == B.frame({"version": 1, "session": descriptor["session"],
                   "previousSHA": previous, "kind": kind, "value": row["value"]}), "changed range authority record")
            previous = pin["sha256"]
            values.append(row["value"])
    claim, admission = values[:2]
    B.need(claim["base"] == descriptor["base"] == B.directory_fact(authority.parent, private=True)
           and claim["authority"] == B.directory_fact(authority, private=True)
           and B.file_fact(claim["descriptor"]["path"]) == (B.frame(descriptor), claim["descriptor"]),
           "changed range, authority or descriptor binding")
    config = claim["config"]
    B.need((first, end) == (config["ordered"]["first"], config["ordered"]["first"] + config["ordered"]["count"]),
           "changed ordered range limits")
    recovery = authority.with_name("recovery")
    header = admission["recoveryHeader"]
    expected = {"header.json"} | {f"{kind}-{index}.json" for index in range(first, end) for kind in ("permit", "commit")}
    with B.directory(recovery) as fd:
        B.need(B.directory_fact(recovery, private=True) == admission["recoveryDirectory"] and set(os.listdir(fd)) == expected
               and B.digest_fact(recovery / "header.json") == header, "stopped or incomplete durable range")
        groups, _, _ = B.ordered_inputs(config)
        verified = []
        previous_commit = None
        for index, row in B.strict_zip(range(first, end), records):
            freeze, closure = values[2 + 2 * (index - first):4 + 2 * (index - first)]
            B.need(freeze["index"] == closure["index"] == index and closure["status"] == 0,
                   "unacknowledged ordered closure")
            permit, commit = row
            permit_raw, permit_pin = B.file_fact(recovery / f"permit-{index}.json", private_mode=0o600)
            commit_raw, commit_pin = B.file_fact(recovery / f"commit-{index}.json", private_mode=0o600)
            permitted = B.parse(permit_raw)
            frame = B.parse(commit_raw)
            entries = frame["entries"]
            B.need((permit, commit) == (permit_pin, commit_pin)
                   and permitted["originalFreeze"] == freeze["originalFreeze"]
                   and permitted["index"] == index and permitted["headerSHA"] == header["sha256"]
                   and permitted["previousCommitSHA"] == previous_commit
                   and frame["index"] == index and frame["headerSHA"] == header["sha256"]
                   and frame["permitSHA"] == permit["sha256"] and frame["closure"] == closure,
                   "changed ordered commit or permit")
            previous_commit = commit["sha256"]
            E.check_ordered_seal(closure)
            raw, report_pin = B.file_fact(closure["report"]["path"])
            report = B.parse(raw)
            names = groups[index - 1]["states"]
            B.need(report_pin == closure["report"] and len(entries) == len(names) == closure["observed"]
                   and report["status"] == 0 and report["terminal"] == {"result": "complete", "first": None, "secondary": []}
                   and report["wrapper"]["wrapperExit"] == 0 and report["wrapper"]["error"] is None
                   and report["wrapper"]["collector"]["helperExit"] == 0
                   and not any(report[key] for key in ("missing", "unstarted", "errors", "cleanupLog"))
                   and report["prefix"] == [entry["occurrence"] for entry in entries] and report["started"] is None
                   and len(set(report["prefix"])) == len(entries),
                   "incomplete acknowledged group")
            for ordinal, (entry, observed, name, position) in enumerate(
                    B.strict_zip(entries, report["actual"], names, permitted["positions"]), 1):
                B.need(entry["key"] == [descriptor["scheduleID"], index, ordinal] and entry["state"] == name
                       and "d2" in observed and len(entry["captures"]) == 2
                       and entry["prefix"] == report["prefix"][:ordinal - 1]
                       and all(entry[key] == value for key, value in position.items())
                       and all(entry[key] == observed[key] for key in
                               ("state", "occurrence", "theme", "prefix", "output", "originals", "captures", "reference")),
                       "changed ordered frame binding")
            verified.append((entries, closure))
        return verified
