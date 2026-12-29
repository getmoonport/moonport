"""Independently reconcile the tester's observations against closed draw evidence."""

import base64
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import zlib


NORMAL = "content-battery-normal-dark"
RAW = "content-battery-raw-dark"
COLUMNS = "state alpha hole_px bbox_pt regions diff_pct threshold verdict text".split()
WITNESS = {"reserve", "guard", "spawn", "channel", "exit", "artifact", "compare", "close"}
MORE = {"reservation-frozen", "passed-descriptors", "socket-frame", "socket-eof", "socket-recv", "socket-send-failed",
        "socket-send-intent", "socket-send-result", "path-request", "path-check", "path-reply", "path-eof",
        "setup-chain", "path-receipts", "wrapper", "control-gate", "dispatch-stop", "collection-error", "timeout",
        "available-original", "process-fault", "process-teardown"}
READER_KEYS = set("run context controls controlComparisons stages comparisons events prefix statuses terminal errors committed liveCanary status".split())


class Rejected(Exception):
    pass


def require(check, message):
    if not check:
        raise Rejected(message)


def encode(obj):
    return (json.dumps(obj, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")) + "\n").encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def records(data, allow_empty=False):
    if data == b"" and allow_empty:
        return []
    require(data[-1:] == b"\n" and b"\r" not in data and b"\0" not in data, "invalid UTF-8 LF evidence")
    return data[:-1].decode("utf-8", "strict").split("\n")


def decode(line, floats=False):
    def to_map(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "duplicate field " + key)
            result[key] = value
        return result

    def reject_number(value):
        raise Rejected("unexpected JSON number " + value)

    result = json.loads(line, object_pairs_hook=to_map, parse_constant=reject_number,
                        parse_float=float if floats else reject_number)
    require(type(result) is dict, "JSON record is not an object")
    return result


def one(data, floats=False):
    lines = records(data)
    require(len(lines) == 1, "expected a single JSON record")
    return decode(lines[0], floats)


def same(actual, expected, message):
    require(encode(actual) == encode(expected), message)


def absolute_parts(path):
    parts = str(path).split("/")
    require(parts[0] == "" and len(parts) > 1 and all(part and part not in (".", "..") for part in parts[1:]),
            "invalid canonical evidence path " + str(path))
    return parts[1:]


@contextlib.contextmanager
def open_dir(path):
    parent = os.open("/", os.O_DIRECTORY | os.O_RDONLY)
    try:
        for part in absolute_parts(path):
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            os.close(parent)
            parent = child
        yield parent
        checked_fd(parent, path, directory=True)
    finally:
        os.close(parent)


def checked_fd(fd, path, directory=False):
    info = os.fstat(fd)
    at_path = os.lstat(path)
    descriptor_path = os.fsdecode(fcntl.fcntl(fd, 50, b"\0" * 1024).split(b"\0")[0])
    require(descriptor_path == str(path) and (info.st_dev, info.st_ino) == (at_path.st_dev, at_path.st_ino),
            "path identity changed: " + str(path))
    require(stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
            "unexpected entry type or link: " + str(path))
    return info


def check_file(path):
    path = Path(path)
    with open_dir(path.parent) as parent:
        entry = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        require(stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1, "unexpected entry type or link: " + str(path))
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        with os.fdopen(fd, "rb") as handle:
            before = checked_fd(fd, path)
            data = handle.read()
            after = checked_fd(fd, path)
            require(before.st_size == len(data) == after.st_size and
                    (before.st_mtime_ns, before.st_ctime_ns) == (after.st_mtime_ns, after.st_ctime_ns), "changed file " + str(path))
    return data, {"path": str(path), "device": before.st_dev, "inode": before.st_ino, "length": len(data), "sha256": digest(data)}


def checked_dir(path):
    with open_dir(path) as fd:
        info = checked_fd(fd, path, directory=True)
        return {"path": str(path), "device": info.st_dev, "inode": info.st_ino}, os.listdir(fd)


def relative_file(root, path):
    require(type(path) is str and not path.startswith("/") and
            all(p and p not in (".", "..") for p in path.split("/")), "noncanonical witness artifact path")
    return root / path


def read_log(path):
    return [decode(line) for line in records(check_file(path)[0], allow_empty=True)]


def save(path, data):
    path = Path(path)
    with open_dir(path.parent) as parent:
        fd = os.open(path.name, os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY, 0o600, dir_fd=parent)
        with os.fdopen(fd, "wb") as output:
            require(output.write(data) == len(data), "short proof write")
    require(check_file(path)[0] == data, "proof readback differs")


def dimensions(data):
    require(data[:8] == b"\x89PNG\r\n\x1a\n", "PNG signature differs")
    require(len(data) > 33 and data[8:16] == b"\x00\x00\x00\x0dIHDR", "PNG header missing")
    width, height = struct.unpack(">II", data[16:24])
    require(width > 0 and height > 0, "nonpositive PNG dimensions")
    offset = 8
    image = b""
    complete = False
    while offset + 12 <= len(data):
        length, tag = struct.unpack_from(">I4s", data, offset)
        end = offset + 12 + length
        require(end <= len(data) and zlib.crc32(data[offset + 4:end - 4]) == struct.unpack_from(">I", data, end - 4)[0],
                "invalid PNG chunk")
        if tag == b"IDAT":
            image += data[offset + 8:end - 4]
        if tag == b"IEND":
            complete = length == 0 and end == len(data)
            break
        offset = end
    require(complete and image and zlib.decompress(image), "incomplete PNG image stream")
    return [width, height]


def validate_row(data, state, reference):
    log = records(data)
    require(log[0].split("\t") == COLUMNS, "bad results header")
    require(len(log) == 4 and log[2:] == ["# only: " + state, "# complete 1 states (filtered)"],
            "bad results singleton or footer")
    parts = log[1].split("\t")
    require(len(parts) == 9 and parts[:5] == [state, "n/a", "0", "-", "-"] and parts[6] == "0 px" and parts[8] == "-",
            "bad results fields")
    verdict, percentage = parts[7], parts[5]
    if verdict == "CHANGED":
        valid = re.fullmatch(r"[0-9]+\.[0-9]{4}", percentage) is not None and 0 <= float(percentage) <= 100
    else:
        valid = {"same": "0.0000", "SIZE-CHANGED": "100.0000", "NO-REF": "-"}.get(verdict) == percentage
    require(valid and (verdict != "NO-REF") == reference, "bad results verdict or reference")
    return log[1] + "\n", verdict


def pinned_inventory(cwd, listing, kind):
    found = set()
    previous = b""
    for row in records(listing):
        value, path = row.split("\t")
        relative_file(cwd, path)
        require(path.encode() > previous, "unordered inventory")
        require(kind != "reference" or path.startswith("Tests/Snapshots/"), "reference outside its tree")
        previous = path.encode()
        found.add(path)
        require(check_file(cwd / path)[1]["sha256"] == value, "input inventory changed: " + path)
    return found


def actual_files(directory):
    for parent, dirs, files in os.walk(directory, followlinks=False):
        checked_dir(parent)
        for name in dirs:
            checked_dir(Path(parent) / name)
        for name in files:
            yield str(Path(parent) / name)


class Review:
    def __init__(self, freeze, seal, readers, output):
        self.freeze = freeze
        self.seal = seal
        self.readers = readers
        self.output = output
        self.root = Path(freeze["root"])
        self.obs = Path(freeze["observation"])
        self.config = freeze["config"]
        self.errors = []
        self.journal = []
        self.witness = []
        self.reader = None
        self.valid_reader_codes = []
        self.planned = freeze["reservations"]
        self.worker = self.planned[-1]
        self.controls = {}
        self.stages = {}
        self.stage_originals = {}
        self.processes = []
        self.authorized = {}
        self.terminated = {}
        self.artifacts = {}
        self.publications = {}
        self.closed_scopes = set()
        self.channel = []
        self.channel_occurrences = []
        self.channel_witness = []
        self.matched_witness = 0
        self.channel_proved = False
        self.channel_tail = None
        self.socket_eof = None
        self.accepted_events = []
        self.prefix = []
        self.starts = []
        self.begins = []
        self.ready = []
        self.receipts = {}
        self.terminal = None
        self.stopped_occurrence = None
        self.permissions_proved = False
        self.stage_members = None
        self.pending = None
        self.references = set()
        self.comparisons = []
        self.reader_disagreements = []
        self.sealed = {}
        self.plan = None
        self.raw_plan = None
        self.phases = {}

    def verify(self, at, operation, *args):
        try:
            return operation(*args)
        except (Rejected, OSError, ValueError, KeyError, IndexError, TypeError, zlib.error, subprocess.SubprocessError) as exc:
            self.errors.append({"at": at, "reason": str(exc)})
            return None

    def closed_evidence(self):
        s = self.seal
        for fact in s["files"]:
            path = fact["path"]
            require(path not in self.sealed, "repeated sealed file " + path)
            self.sealed[path] = fact
            self.verify(path, lambda: same(check_file(path)[1], fact, "sealed original changed " + path))
        for fact in s["directories"]:
            self.verify(fact["path"], lambda: same(checked_dir(fact["path"])[0], fact, "sealed directory changed"))
        working = set(actual_files(self.root)) | set(actual_files(self.obs))
        require(working == {path for path in self.sealed if self.root in Path(path).parents or
                            self.obs in Path(path).parents}, "changed closed evidence membership")
        require(not s["errors"], "raw seal has incomplete evidence")

    def original(self):
        f, s, cfg = self.freeze, self.seal, self.config
        require(self.root.parent == self.obs.parent == self.output.parent.parent and self.root != self.obs and
                f["version"] == s["version"] == 1 and f["intent"] in ("wv3", "coordinator") and
                s["intent"] == f["intent"] and s["run"] == f["run"], "wrong frozen execution scope or intent")
        for fact in f["originalInputs"] + [f["selection"]]:
            same(check_file(fact["path"])[1], fact, "frozen input substitution: " + fact["path"])
        for fact in cfg["pins"].values():
            same(check_file(fact["path"])[1], fact, "independent pin changed: " + fact["path"])
        rig = Path(cfg["cwd"])
        source, reference, environment = [check_file(self.root / name)[0] for name in
                                          ("source.tsv", "references.tsv", "environment.tsv")]
        for kind, original in zip(("source", "references", "environment"), (source, reference, environment)):
            same(digest(original), cfg["pins"][cfg["inventories"][kind]]["sha256"], "rewritten " + kind + " inventory")
        sources = pinned_inventory(rig, source, "source")
        expected_sources = {str(Path(p).relative_to(rig)) for tree in ("Sources", "Tests") for p in actual_files(rig / tree)
                            if rig / "Tests/Snapshots" not in Path(p).parents}
        expected_sources.update(("Package.swift", "tools/visual/vbtool.swift"))
        if os.path.lexists(rig / "Package.resolved"):
            expected_sources.add("Package.resolved")
        require(sources == expected_sources, "source inventory membership changed")
        self.references = pinned_inventory(rig, reference, "reference")
        require(self.references == {str(Path(p).relative_to(rig)) for p in actual_files(rig / "Tests/Snapshots")},
                "reference inventory membership changed")
        context = (f["run"], digest(source), cfg["bundleSHA"], cfg["pins"][cfg["comparator"]]["sha256"],
                   digest(reference), digest(environment))
        raw_context = check_file(self.root / "context.tsv")[0]
        require(raw_context == ("\t".join(context) + "\n").encode() and digest(raw_context) == f["context"],
                "context bytes differ")
        if not cfg["offline"]:
            require(check_file(cfg["inputPath"])[1]["sha256"] == cfg["inputSHA"], "live approval inputs changed")
            require(check_file(cfg["approval"]["path"])[1]["sha256"] == cfg["approval"]["sha256"], "approval changed")
        selection = one(check_file(f["selection"]["path"])[0])
        require((selection["fullID"], selection["selector"]) == (cfg["fullID"], cfg["selector"]) and
                [r["case"] for r in selection["cases"]] == ["listing", "select", "no-opt-in", "wrong-candidate", "nonmatch", "throw"],
                "selection proof does not establish frozen pair")
        listing = check_file(Path(selection["cases"][0]["root"]) / "swift-test.log")[0]
        target = [line for line in records(listing) if "liveCanaryIsolatedWorker" in line]
        require(target == [cfg["fullID"]] and selection["listingSHA"] == digest(listing), "stale or ambiguous selection listing")
        for fact in selection["files"]:
            same(check_file(fact["path"])[1], fact, "changed raw selection proof file")
        return True

    def frozen_plan(self):
        raw = check_file(self.root / "plan.json")[0]
        plan = one(raw)
        controls = [dict({k: r[k] for k in ("launch", "state", "side")}, home=r["home"]["path"], out=r["out"]["path"])
                    for r in self.planned[:-1]]
        same(plan, {"version": 1, "run": self.freeze["run"], "context": self.freeze["context"],
                    "launch": self.worker["launch"], "home": self.worker["home"]["path"], "out": self.worker["out"]["path"],
                    "selector": self.config["selector"], "generation": plan["generation"], "theme": "dark", "request": "draw-v1",
                    "slot": 1, "attempt": 1, "batch": 1, "controls": controls,
                    "items": [{"ordinal": i, "state": state, "occurrence": item["occurrence"]}
                              for i, (state, item) in enumerate(zip((RAW, NORMAL, RAW), plan["items"]), 1)]},
             "plan contradicts frozen execution")
        identities = [plan[key] for key in ("run", "launch", "generation")] + [r["launch"] for r in controls]
        identities += [item["occurrence"] for item in plan["items"]]
        require(digest(raw) == self.freeze["planSHA"] and len(plan["items"]) == 3 and len(set(identities)) == len(identities) and
                all(re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", id_) for id_ in identities),
                "plan digest or occurrence identity contradicts frozen execution")
        self.plan, self.raw_plan = plan, raw

    def observer_records(self):
        known = {r["launch"] for r in self.planned}

        def read_prefix(path, output, is_witness):
            data, fact = check_file(path)
            pinned = encode(fact) == encode(self.sealed.get(str(path)))
            if not pinned:
                self.errors.append({"at": str(path), "reason": "sealed original changed " + str(path)})
            for line in data.splitlines(keepends=True):
                row = self.verify(str(path), one, line)
                if row is None:
                    return False, pinned
                index = len(output) + 1
                if is_witness:
                    well_formed = (row.keys() == {"seq", "launch", "kind", "occurrence", "data"} and
                                   type(row["seq"]) is int and row["seq"] == index and row["launch"] in known and
                                   row["kind"] in WITNESS and type(row["data"]) is dict and
                                   (row["occurrence"] is None or type(row["occurrence"]) is str))
                    if not well_formed:
                        self.errors.append({"at": str(path), "reason": "witness differs from original observer projection"})
                        return False, pinned
                elif not self.verify(str(path), self.observation, row, index, known):
                    return False, pinned
                output.append(row)
            return True, pinned

        journal = self.verify("observation journal", read_prefix, self.obs / "journal.jsonl", self.journal, False)
        witness = self.verify("witness", read_prefix, self.root / "witness.jsonl", self.witness, True)
        return all(result and result[0] for result in (journal, witness)), all(
            result and result[1] for result in (journal, witness))

    def observation(self, row, index, known):
        require(row.keys() == {"index", "run", "launch", "kind", "occurrence", "data"} and
                type(row["index"]) is int and row["index"] == index and row["run"] == self.freeze["run"] and
                row["launch"] in known and row["kind"] in WITNESS | MORE and type(row["data"]) is dict and
                (row["occurrence"] is None or type(row["occurrence"]) is str),
                "missing, reordered or extra observation")
        return True

    def reservations(self):
        f = self.freeze
        known = {r["launch"] for r in self.planned}
        require(len(known) == len(self.planned) == 5 and len(self.journal) >= 10 and len(self.witness) >= 5,
                "missing or duplicate reservations")
        seen_bindings = set()
        order = ((NORMAL, "A"), (NORMAL, "B"), (RAW, "A"), (RAW, "B"), (None, None))
        for index, (r, (state, side)) in enumerate(zip(self.planned, order), 1):
            launched, reserve = self.journal[2 * index - 2:2 * index]
            scoped = {"launch": r["launch"], "occurrence": None}
            same(launched, dict(scoped, run=f["run"], index=2 * index - 1, kind="reservation-frozen", data=launched["data"]),
                 "wrong chronological reservation order")
            same(launched["data"], r, "changed launch reservation")
            same(r, dict(version=1, run=f["run"], launch=r["launch"], role="worker" if state is None else "control",
                         state=state, side=side, planSHA=f["planSHA"], **{k: r[k] for k in ("home", "temp", "out")}),
                 "reservation differs from frozen scope")
            expected = dict(scoped, kind="reserve", data={"state": state, "side": side, "planSHA": f["planSHA"],
                                                           "home": r["home"]["path"], "out": r["out"]["path"]})
            same(reserve, dict(expected, index=2 * index, run=f["run"]), "wrong observer reservation scope")
            same(self.witness[index - 1], dict(expected, seq=index), "wrong witness reservation scope")
            same(one(self.sealed_file(self.obs / (r["launch"] + ".reservation.json"))), r, "engine receipt reservation changed")
            for role in ("home", "temp", "out"):
                binding = r[role]
                actual, _ = checked_dir(binding["path"])
                same(actual, binding, "replaced launch directory")
                key = (actual["device"], actual["inode"])
                require(key not in seen_bindings and Path(binding["path"]).parent == self.root, "reused launch directory")
                seen_bindings.add(key)
        return True

    def sealed_file(self, path):
        data, fact = check_file(path)
        same(fact, self.sealed[str(path)], "sealed original changed " + str(path))
        return data

    def project_channel(self, logs_complete):
        complete, separator, self.channel_tail = self.sealed_file(self.root / "channel.jsonl").rpartition(b"\n")
        closed = complete.split(b"\n") if separator else []
        if self.channel_tail:
            self.errors.append({"at": "channel transcript", "reason": "truncated channel wrapper"})
        launch = self.worker["launch"]
        inbound = b""
        pending = None
        sent = None
        witnessed = 0
        spawned = exited = False
        for index, row in enumerate(self.journal, 1):
            kind = row["kind"]
            if kind in WITNESS:
                witnessed += 1
                expected = {k: row[k] for k in ("kind", "launch", "occurrence", "data")}
                require(witnessed <= len(self.witness), "witness differs from original observer projection")
                same(self.witness[witnessed - 1], dict(expected, seq=witnessed),
                     "witness differs from original observer projection")
                self.matched_witness = witnessed
                if row["launch"] == launch and kind in ("spawn", "exit") and row["data"].get("role") == "helper":
                    if kind == "spawn":
                        require(not spawned and row["occurrence"] is None, "duplicate or unscoped helper spawn")
                        spawned = True
                    else:
                        require(spawned and not exited and row["occurrence"] is None, "duplicate or unscoped helper exit")
                        exited = True
            if not kind.startswith("socket-"):
                continue
            require(row["launch"] == launch and spawned and not exited and self.socket_eof is None,
                    "socket activity outside child lifetime or after EOF")
            if kind == "socket-send-intent":
                require(pending is None and sent is None, "unresolved outbound permission history")
                raw = base64.b64decode(row["data"]["bytes"], validate=True)
                require(raw and row["data"] == {"bytes": base64.b64encode(raw).decode()}, "invalid outbound permission intent")
                pending = row
            elif kind == "socket-send-result":
                require(pending is not None and row["data"] == pending["data"] and
                        row["occurrence"] == pending["occurrence"], "outbound permission result differs from intent")
                sent, pending = row, None
            elif kind == "socket-send-failed":
                if pending is not None:
                    partial = base64.b64decode(row["data"]["bytes"], validate=True)
                    intended = base64.b64decode(pending["data"]["bytes"], validate=True)
                    require(row["occurrence"] == pending["occurrence"] and len(partial) < len(intended) and
                            intended.startswith(partial) and row["data"] == {"bytes": base64.b64encode(partial).decode()},
                            "failed outbound send differs from intent")
                raise Rejected("partial outbound permission")
            elif kind == "socket-recv":
                data = base64.b64decode(row["data"]["bytes"], validate=True)
                require(data and row["occurrence"] is None and
                        row["data"] == {"bytes": base64.b64encode(data).decode()}, "invalid direct worker read")
                inbound += data
            elif kind == "socket-eof":
                tail = base64.b64decode(row["data"]["partial"], validate=True)
                require(row["occurrence"] is None and row["data"].keys() == {"direction", "partial", "active"} and
                        row["data"]["direction"] == "from-worker" and tail == inbound and b"\n" not in tail and
                        row["data"]["partial"] == base64.b64encode(tail).decode(),
                        "inbound EOF bytes differ from direct reads")
                self.socket_eof = row["data"]
            if kind != "socket-frame":
                continue
            entry = row["data"]
            number = len(self.channel) + 1
            require(number <= len(closed) and witnessed < len(self.witness), "unaccounted original channel observation")
            same(one(closed[number - 1] + b"\n"), entry, "channel differs from original socket frames")
            raw = base64.b64decode(entry["bytes"], validate=True)
            direction = entry["direction"]
            require(entry == {"direction": direction, "bytes": base64.b64encode(raw).decode()} and
                    direction in ("to-worker", "from-worker"), "noncanonical original socket bytes")
            data = {"record": number, "direction": direction, "sha256": digest(raw)}
            expected = {"kind": "channel", "launch": launch, "occurrence": row["occurrence"], "data": data}
            require(index < len(self.journal), "missing witness socket observation")
            same(self.witness[witnessed], dict(expected, seq=witnessed + 1), "wrong witness socket identity or scope")
            same(self.journal[index], dict(expected, index=index + 1, run=self.freeze["run"]),
                 "wrong witness socket identity or scope")
            if direction == "to-worker":
                require(sent is not None and sent["data"] == {"bytes": entry["bytes"]} and
                        sent["occurrence"] == row["occurrence"], "frame lacks completed outbound permission")
                sent = None
            else:
                end = inbound.find(b"\n")
                require(pending is None and sent is None and end >= 0 and inbound[:end + 1] == raw,
                        "inbound frame bytes differ from direct reads")
                inbound = inbound[len(raw):]
            self.channel.append(entry)
            self.channel_occurrences.append(row["occurrence"])
            self.channel_witness.append(witnessed + 1)
        require(witnessed == len(self.witness) and
                len([r for r in self.witness if r["kind"] == "channel"]) == len(closed) == len(self.channel),
                "unaccounted channel observation")
        require(pending is None and sent is None, "unresolved outbound permission at EOF")
        self.channel_proved = logs_complete and exited and self.socket_eof is not None

    def rows_for(self, launch, kind, occurrence=None):
        return [entry for entry in self.journal if entry["launch"] == launch and entry["kind"] == kind and
                entry["occurrence"] == occurrence]

    def process_facts(self):
        pids = set()
        attempted = []
        for r in self.planned:
            self.verify(r["launch"] + " process", self.launch_facts, r, pids, attempted)
        ordered = [r["launch"] for r in self.journal if r["kind"] == "wrapper"]
        require(ordered == [r["launch"] for r in self.planned][:len(ordered)], "wrapper launch order changed")
        require(attempted == ordered[:len(attempted)], "out-of-order witnessed helper")

    def launch_facts(self, r, pids, attempted):
        launch = r["launch"]
        wrappers = self.rows_for(launch, "wrapper")
        seen = self.rows_for(launch, "spawn")
        helper = [row for row in seen if row["data"].get("role") == "helper"]
        exits = [row for row in self.rows_for(launch, "exit") if row["data"].get("role") == "helper"]
        wrapper = wrappers[0]["data"] if wrappers else None
        if not helper:
            require(len(wrappers) <= 1 and not exits, "duplicate wrapper outcome or exit without helper")
            if wrapper is None:
                return
            for key in ("wrapperLog", "preflight"):
                if os.path.lexists(wrapper[key]):
                    require(wrapper[key] in self.sealed, "unsealed wrapper layer " + key)
            require(wrapper["wrapperExit"] != 0 or wrapper["error"] is not None or wrapper["collector"]["errors"],
                    "wrapper claims success without helper")
            self.processes.append({"launch": launch, "wrapper": wrapper, "helper": None})
            return
        require(len(helper) == 1, "duplicate raw helper spawn")
        spawn = helper[0]
        attempted.append(launch)
        actual = spawn["data"]
        ended = exits[0]["data"] if len(exits) == 1 else None
        self.processes.append({"launch": launch, "wrapper": wrapper, "helper": ended, "exec": actual})
        cfg = self.config
        require(type(actual["pid"]) is int and actual["pid"] > 0 and actual["pid"] not in pids,
                "wrong helper PID or reused PID")
        pids.add(actual["pid"])
        guards = self.rows_for(launch, "guard")
        require(len(guards) == 1 and guards[0]["index"] < spawn["index"] and
                guards[0]["data"]["phase"] == "preflight" and guards[0]["data"]["status"] == "0",
                "unobserved immediate guard")
        wrapper_scope = self.root.parent / "guards" / launch
        preflight, wrapper_log = wrapper_scope / "preflight.log", wrapper_scope / "wrapper.log"
        guard_bytes = self.sealed_file(preflight)
        require(guard_bytes == self.sealed_file(self.root / "guards" / (launch + ".log")), "changed raw guard log")
        if cfg["offline"]:
            require(guard_bytes == b"offline immediate preflight passed\n", "wrong rehearsal guard log")
        else:
            guard = guard_bytes.decode("utf-8")
            require(re.search(r"^(?:display=[1-9][0-9]* )?scale=2\.0 awake=true console=true logged_in=true locked=false permission=true$",
                              guard, re.M) and cfg["guard"]["day"] + "\n" in guard
                    and any(source in guard for source in ("Now drawing from 'AC Power'", "Now drawing from 'Battery Power'"))
                    and "guard_exit=0 kind=child\n" in guard,
                    "independent live guard observation invalid")
            wrapper_bytes = self.sealed_file(wrapper_log)
            require(any(marker in wrapper_bytes for marker in (
                        b"power_source=Now drawing from 'AC Power' lowpowermode=['0']",
                        b"power_source=Now drawing from 'Battery Power' lowpowermode=['0']",
                        b"power_source=Now drawing from 'AC Power' lowpowermode=['1']",
                        b"power_source=Now drawing from 'Battery Power' lowpowermode=['1']")),
                    "independent live guard observation invalid")
        worker = r["state"] is None
        expected_env = dict(cfg["environment"], CFFIXED_USER_HOME=r["home"]["path"], TMPDIR=r["temp"]["path"],
                            MACDASH_SNAPSHOT_READINESS="candidate", MACDASH_LIVE="1" if worker else "0",
                            MACDASH_ENGINE_PATHS="v2:30:31:32")
        fds = self.rows_for(launch, "passed-descriptors")
        require(len(fds) == 1 and guards[0]["index"] < fds[0]["index"] < spawn["index"] and fds[0]["data"].keys() == {"fds"},
                "no private descriptor observation")
        owned = fds[0]["data"]["fds"]
        if worker:
            require(len(owned) == 4 and owned[:3] == [30, 31, 32] and type(owned[3]) is int and
                    owned[3] > 2 and owned[3] not in (30, 31, 32),
                    "worker socket identity overlaps path descriptors")
            expected_env.update(MACDASH_BATTERY_WORKER="draw-v1", MACDASH_WORKER_FD=str(owned[3]))
        else:
            require(owned == [30, 31, 32], "extra control descriptors")
            expected_env.update(MACDASH_SNAPSHOTS=r["out"]["path"], MACDASH_SNAPSHOTS_ONLY=r["state"])
        expected_argv = ["swiftpm-testing-helper", "--test-bundle-path", cfg["bundle"], "--skip-build", "--filter",
                         cfg["selector"] if worker else "SnapshotTests"]
        expected_argv += (["--no-parallel"] if worker else []) + [cfg["bundle"], "--testing-library", "swift-testing"]
        pins = dict(row.split("\t", 1) for row in records(check_file(self.root / "environment.tsv")[0]))["pins"]
        expected_argv += [bytes.fromhex(token).decode("utf-8") for token in pins.split(",")]
        same(actual, {"argv": expected_argv, "executable": cfg["helper"], "environment": expected_env, "cwd": cfg["cwd"],
                      "bundleSHA": cfg["bundleSHA"], "executableSHA": cfg["pins"][cfg["helper"]]["sha256"],
                      "role": "helper", "pid": actual["pid"]}, "helper vector or pin differs from independent freeze")
        # Guard and spawn establish the start. Exit and wrapper evidence establish closure separately.
        self.authorized[launch] = actual["pid"]

        require(ended is not None and len(wrappers) == 1 and
                spawn["index"] < exits[0]["index"] < wrappers[0]["index"], "unobserved process closure")
        end = exits[0]
        require(wrapper["preflight"] == str(preflight) and wrapper["wrapperLog"] == str(wrapper_log) and
                str(wrapper_log) in self.sealed, "unsealed wrapper layer or changed guard scope")
        require(ended["pid"] == actual["pid"] and wrapper["collector"] is not None and
                wrapper["collector"]["pid"] == actual["pid"] and
                ended["status"] == format_status(wrapper["collector"]["helperExit"]), "raw helper status differs from wrapper evidence")
        all_socket = [row for row in self.journal if row["launch"] == launch and
                      (row["kind"].startswith("socket-") or row["kind"] in ("path-request", "path-check", "path-reply", "path-eof"))]
        require(all(spawn["index"] < row["index"] < end["index"] for row in all_socket), "socket activity outside child lifetime")
        self.terminated[launch] = ended["status"]
        path_rows = self.rows_for(launch, "path-receipts")
        if path_rows:
            require(len(path_rows) == 1 and end["index"] < path_rows[0]["index"], "bad path producer chronology")
            raw_path = self.obs / (launch + ".receipts.jsonl")
            same(path_rows[0]["data"]["file"], check_file(raw_path)[1], "path receipt file changed after collection")
            raw = read_log(raw_path)
            same(path_rows[0]["data"]["records"], raw, "path receipt observations differ from raw stream")
            self.receipts[launch] = raw
            for i, receipt in enumerate(raw, 1):
                require(receipt.keys() == set(r) | {"pid", "index", "action", "actual", "result"}, "unknown path receipt schema")
                same({key: receipt[key] for key in r}, r, "path receipt changed launch")
                require(receipt["pid"] == actual["pid"] and receipt["index"] == i, "path receipt order or PID changed")

    def scopes(self):
        for row in self.witness:
            if row["kind"] not in ("artifact", "close"):
                continue
            key = (row["launch"], row["occurrence"])
            artifacts = self.artifacts.setdefault(key, [])
            if row["kind"] == "artifact":
                self.verify("artifact " + str(key), self.publication, key, row, artifacts)
            else:
                if self.verify(str(key), self.close_scope, row["data"], artifacts):
                    self.closed_scopes.add(key)
                for fact in artifacts:
                    self.verify(fact["path"], self.check_artifact, fact)
        for key in self.artifacts:
            if sum((row["launch"], row["occurrence"]) == key and row["kind"] == "close" for row in self.witness) != 1:
                self.closed_scopes.discard(key)
                self.errors.append({"at": str(key), "reason": "unclosed or duplicated artifact scope"})
        for r in self.planned[:-1]:
            key = (r["launch"], None)
            out = Path(r["out"]["path"])
            if any(p["role"] == "png" for p in self.artifacts.get(key, [])):
                self.controls[(r["state"], r["side"])] = self.verify(r["launch"] + " outputs", self.outputs, r, None, out)
        if self.plan is None:
            return
        plan = self.plan
        for item in plan["items"]:
            occurrence = item["occurrence"]
            if any(p["role"] == "png" for p in self.artifacts.get((self.worker["launch"], occurrence), [])):
                out = Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / occurrence
                self.stages[occurrence] = self.verify(occurrence + " outputs", self.outputs, self.worker, item, out)

    def publication(self, key, row, artifacts):
        fact = row["data"]
        require(type(fact.get("path")) is str and type(fact.get("role")) is str, "missing or invalid publication path or role")
        require(all(p["role"] != fact["role"] for p in artifacts), "duplicate publication role")
        artifacts.append(fact)
        self.publications[key + (fact["role"],)] = row["seq"]
        self.check_artifact(fact)

    def close_scope(self, closure, artifacts):
        same(closure, {"artifacts": artifacts}, "close differs from chronological original publications")
        return True

    def check_artifact(self, fact):
        path = relative_file(self.root, fact["path"])
        data, actual = check_file(path)
        same(fact, dict(actual, path=fact["path"], role=fact["role"]), "published artifact changed")
        same(actual, self.sealed[path.as_posix()], "published artifact differs from closed seal")
        require(actual["length"] > 0 or fact["role"] == "compare.log", "empty non-comparator artifact")
        return data

    def available_original(self, roles, original):
        if original["proof"] is None:
            return
        role = original["role"]
        require(role in ("results.tsv", "compare.log", "mask"), "unexpected late artifact role")
        if role in roles:
            same(roles[role], original["proof"], "first available comparator binding differs")
        else:
            self.check_artifact(original["proof"])
            roles[role] = original["proof"]

    def outputs(self, r, item, out):
        state = r["state"] if item is None else item["state"]
        occurrence = None if item is None else item["occurrence"]
        roles = {p["role"]: p for p in self.artifacts[(r["launch"], occurrence)]}
        scope = (r["launch"], occurrence)
        for row in self.rows_for(scope[0], "available-original", scope[1]):
            self.verify(str(out), self.available_original, roles, row["data"])
        result = {"out": str(out), "state": state, "ordinal": None if item is None else item["ordinal"],
                  "occurrence": occurrence, "paths": roles, "row": None, "verdict": None, "png": None, "dimensions": None}
        originals = {}
        for role, suffix in (("png", "current/" + state + ".png"), ("rendered.tsv", "rendered.tsv"), ("timing.txt", "timing.txt"),
                             ("results.tsv", "results.tsv"), ("compare.log", "compare.log"), ("mask", "diff/" + state + ".png")):
            if role not in roles:
                continue
            try:
                path = out / suffix
                require(relative_file(self.root, roles[role]["path"]) == path, "file outside its planned artifact scope")
                data = self.check_artifact(roles[role])
                if role == "png":
                    native_dimensions = dimensions(data)
                    if not self.config["offline"]:
                        same(native_dimensions, [2268, 1872 if state == RAW else 1838], "unexpected live PNG dimensions")
                    result.update(png=str(path), dimensions=native_dimensions)
                elif role == "rendered.tsv":
                    require(data == (state + "\tok\n# only: " + state + "\n# complete 1 states (filtered)\n").encode(),
                            "wrong singleton rendered evidence")
                elif role == "timing.txt":
                    timing = records(data)
                    require(len(timing) == 1 and re.fullmatch(r"render_seconds: [0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?", timing[0]),
                            "invalid render timing record")
                elif role == "results.tsv":
                    row, verdict = validate_row(data, state, "Tests/Snapshots/" + state + ".png" in self.references)
                    extracted = subprocess.run(["/usr/bin/sed", "-n", "2p", str(path)], env={"LC_ALL": "C"},
                                               check=True, capture_output=True).stdout
                    require(extracted == row.encode(), "sed altered complete result row")
                    same(check_file(path)[1], self.sealed[str(path)], "result original changed during extraction")
                    row_path = self.output.parent / ("row-" + (occurrence or r["launch"]) + ".tsv")
                    save(row_path, extracted)
                    result.update(row=str(row_path), verdict=verdict, fields=row[:-1].split("\t"),
                                  rawRow=row, rowFact=check_file(row_path)[1])
                if item is not None and role in ("png", "rendered.tsv", "timing.txt"):
                    publication = self.publications[scope + (role,)]
                    if publication <= self.matched_witness:
                        originals[role] = (roles[role], publication)
            except (Rejected, OSError, ValueError, KeyError, IndexError, TypeError, zlib.error, subprocess.SubprocessError) as exc:
                self.errors.append({"at": role + " " + str(out), "reason": str(exc)})
        if item is not None:
            self.stage_originals[occurrence] = originals
        self.verify(str(out), self.output_membership, r, item, out, result)
        return result

    def output_membership(self, r, item, out, result):
        state, occurrence, roles = (result[key] for key in ("state", "occurrence", "paths"))
        out_entries = set(checked_dir(out)[1])
        expected = {"current", "rendered.tsv", "timing.txt"} | ({"swift-test.log"} if not item else set())
        compared = "compare.log" in roles
        if compared:
            expected |= {"results.tsv", "compare.log", "diff"}
        require(out_entries == expected and checked_dir(out / "current")[1] == [state + ".png"], "extra or missing stage path")
        if compared:
            require(checked_dir(out / "diff")[1] == ([state + ".png"] if result["verdict"] == "CHANGED" else []),
                    "wrong comparison mask")
            scope = (r["launch"], occurrence)
            actions = [row for row in self.witness if (row["launch"], row["occurrence"]) == scope and
                       (row["kind"] == "compare" or (row["kind"] in ("spawn", "exit") and row["data"]["role"] == "comparator"))]
            require([a["kind"] for a in actions] == ["spawn", "exit", "compare"], "missing/extra comparator spawn, exit or receipt")
            launch, exit_row, receipt = [a["data"] for a in actions]
            binary = self.config["comparator"]
            same(launch, {"role": "comparator", "pid": launch["pid"], "cwd": self.config["cwd"], "executable": binary,
                          "executableSHA": self.config["pins"][binary]["sha256"], "bundleSHA": None,
                          "environment": self.config["comparisonEnvironment"],
                          "argv": [binary, "snap-compare", "--out", str(out), "--ref", self.config["cwd"] + "/Tests/Snapshots"]},
                 "wrong original comparator launch")
            same(exit_row, {"role": "comparator", "pid": launch["pid"], "status": "0"}, "nonzero original comparator exit")
            same(receipt, {"pid": launch["pid"], "status": "0"}, "invalid comparator receipt")

    def replay(self):
        require(self.plan is not None, "unproved plan for replay")
        plan = self.plan
        launch = self.worker["launch"]
        require(len(self.channel) >= 3 and launch in self.authorized,
                "worker did not establish its socket authority")
        pid = self.authorized[launch]
        raw = [(entry["direction"], base64.b64decode(entry["bytes"], validate=True)) for entry in self.channel]
        require(self.channel_occurrences[:2] == [None, None] and
                raw[0] == ("to-worker", self.raw_plan) and raw[1] == ("to-worker", encode({"planSHA": self.freeze["planSHA"]})),
                "original worker authority frames differ")
        pending = None
        active = None
        event_number = 0
        for frame_index, ((direction, message), scoped) in enumerate(zip(raw[2:], self.channel_occurrences[2:]), 2):
            event = one(message)
            require(self.terminal is None, "late socket message after terminal")
            if direction == "to-worker":
                require(pending is not None and active is not None and scoped == active, "permission without an observed event")
                same(event, {"reply": pending, "occurrence": active, "seq": event_number, "planSHA": self.freeze["planSHA"],
                             "pid": pid, "generation": plan["generation"]}, "wrong original permission")
                if pending == "begin":
                    self.begins.append(active)
                else:
                    self.prefix.append(active)
                    active = None
                pending = None
                self.pending = None
                continue
            require(direction == "from-worker" and pending is None, "unexpected channel direction or event before barrier")
            event_number += 1
            identity = {key: plan[key] for key in ("run", "launch", "context", "attempt", "batch", "generation", "slot", "request")}
            identity.update(pid=pid, seq=event_number, planSHA=self.freeze["planSHA"])
            require(event.keys() == identity.keys() | {"event", "item", "data"}, "unexpected original worker event fields")
            same({k: event[k] for k in identity}, identity, "invalid original event identity")
            name, item, detail = event["event"], event["item"], event["data"]
            require(type(detail) is dict, "invalid original worker event data")
            if event_number == 1:
                require(name == "body" and item is None and scoped is None and detail == {}, "missing authentic worker body")
            elif name == "terminal":
                require(item is None and scoped is None and detail.keys() == {"first", "result", "secondary"},
                        "invalid original terminal fields")
                if detail["result"] == "complete":
                    require(len(self.prefix) == 3 and detail["first"] is None and detail["secondary"] == [],
                            "terminal before last observation")
                else:
                    require(detail["result"] == "stopped" and type(detail["secondary"]) is list, "wrong terminal result")
                    for cause in [detail["first"], *detail["secondary"]]:
                        require(type(cause) is dict and cause.keys() == {"phase", "reason"} and
                                all(type(v) is str and v for v in cause.values()), "invalid stopped cause")
                    self.stopped_occurrence = active
                self.terminal = detail
            else:
                require(len(self.prefix) < 3, "extra worker occurrence")
                planned = plan["items"][len(self.prefix)]
                expected = dict(planned, theme="dark", prefix=list(self.prefix))
                same(item, expected, "wrong original occurrence or prefix")
                occurrence = item["occurrence"]
                require(scoped == occurrence, "wrong original event occurrence binding")
                normal = item["state"] == NORMAL
                phase_order = ("setup didEnter willPrepare willMakeBlock willSeed" + (" didSeed" if normal else "") +
                               " didPrepare didBuild didPlace detached willWrite write fixtureCleanup willRestore didLeave dispatch runFinish cleanup").split()
                if name == "start":
                    require(active is None and detail == {} and occurrence not in self.starts, "duplicate or malformed start")
                    self.starts.append(occurrence)
                    active = occurrence
                    self.phases[occurrence] = {}
                    pending = "begin"
                    self.pending = {"reply": pending, "occurrence": occurrence}
                elif name == "phase":
                    require(active == occurrence and occurrence in self.begins, "phase without actual begin")
                    observed = self.phases[occurrence]
                    require(detail.keys() == {"hook", "observations"} and len(observed) < len(phase_order) and
                            detail["hook"] == phase_order[len(observed)], "unordered original worker phase")
                    observed[detail["hook"]] = detail["observations"]
                else:
                    require(name == "ready" and active == occurrence and list(self.phases[occurrence]) == phase_order and
                            detail["hooks"] == phase_order and occurrence not in self.ready, "observed ready before ordered cleanup")
                    originals = self.stage_originals.get(occurrence, {})
                    roles = ("png", "rendered.tsv", "timing.txt")
                    require(originals.keys() == set(roles) and type(detail["files"]) is list and len(detail["files"]) == 3,
                            "ready has no witnessed stage originals")
                    setup = self.rows_for(launch, "setup-chain", occurrence)
                    require(len(setup) == 1 and setup[0]["data"]["present"] is True, "missing directly observed setup chain")
                    bindings = setup[0]["data"]["bindings"]
                    same(bindings, self.phases[occurrence]["setup"]["directories"], "setup chain differs from worker frame")
                    same(bindings, [checked_dir(binding["path"])[0] for binding in bindings], "setup chain changed after ready")
                    first = self.channel_witness[frame_index]
                    last = (self.channel_witness[frame_index + 1] if frame_index + 1 < len(self.channel_witness)
                            else self.matched_witness + 1)
                    for ready_file, role in zip(detail["files"], roles):
                        original, publication = originals[role]
                        require(first < publication < last, "ready original was not published at its barrier")
                        expected = {k: original[k] for k in ("device", "inode", "length", "sha256")}
                        expected["path"] = str(relative_file(self.root, original["path"]).relative_to(self.stages[occurrence]["out"]))
                        same(ready_file, expected, "ready artifact proof differs from original")
                    phase = self.phases[occurrence]["cleanup"]
                    sample = detail["sample"]
                    require(sample["pid"] == pid and sample["ordinal"] == planned["ordinal"] and sample["status"] == 0 and
                            sample["source"] == "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint" and sample["errno"] is None and
                            type(sample["bytes"]) is int and sample["bytes"] > 0 and phase["survivors"] == phase["retiredBodies"] == 0,
                            "wrong ready self-reading or cleanup")
                    self.ready.append(occurrence)
                    pending = "observed"
                    self.pending = {"reply": pending, "occurrence": occurrence}
            self.accepted_events.append(event)
        raw_exit = self.terminated.get(launch)
        tail = base64.b64decode(self.socket_eof["partial"], validate=True) if self.socket_eof else None
        proved_tail = self.socket_eof is not None and self.socket_eof["active"] == active and (
            (tail == b"" and self.channel_tail == b"") or
            (raw_exit is not None and raw_exit.startswith("signal:") and self.incoming_fragment(tail) and
             self.channel_tail == b'{"direction":"from-worker"'))
        worker_records = [row for row in self.witness if row["launch"] == launch]
        self.permissions_proved = self.channel_proved and raw_exit is not None and proved_tail and (
            worker_records[-1]["kind"] == "close" and worker_records[-1]["occurrence"] is None and
            (launch, None) in self.closed_scopes)
        require(self.permissions_proved and self.terminal is not None and not tail and pending is None,
                "worker did not close socket, permissions or terminal")
        complete = self.terminal["result"] == "complete"
        require((complete and raw_exit == "0") or (not complete and re.fullmatch(r"[1-9][0-9]*", raw_exit) and raw_exit != "69"),
                "raw worker exit contradicts terminal")
        if not complete:
            require(not any(row["launch"] == launch and row["kind"] == "compare" for row in self.witness),
                    "comparator ran after a stopped worker")

    def incoming_fragment(self, tail):
        key = b'{"event":'
        if tail.startswith(key):
            return any(encode(name)[:-1].startswith(tail[len(key):])
                       for name in ("body", "start", "phase", "ready", "terminal"))
        identity = encode({key: self.plan[key] for key in ("attempt", "batch", "context")})
        data_key = identity[:-2] + b',"data":'
        return tail in (data_key, data_key + b'{')

    def worker_stage_members(self):
        if self.plan is None:
            return
        path = Path(self.plan["out"])
        for name in (self.plan["run"], self.plan["generation"], "1"):
            _, members = checked_dir(path)
            if not members:
                self.stage_members = set()
                return
            require(members == [name], "unexpected worker run, generation or attempt membership")
            path /= name
        self.stage_members = set(checked_dir(path)[1])
        require(self.stage_members <= set(self.begins), "worker attempt has a stage without independent permission")

    def path_facts(self):
        capture_dirs = set()
        raw_objects = set()
        for r in self.planned:
            if r["launch"] not in self.receipts:
                continue
            self.verify(r["launch"] + " path lifecycle", self.launch_paths, r, capture_dirs, raw_objects)

    def launch_paths(self, r, capture_dirs, raw_objects):
        source = self.receipts[r["launch"]]
        worker = r["state"] is None
        expected = []
        successful = not worker or (self.terminal is not None and self.terminal["result"] == "complete")
        if worker:
            expected = ["validate-home", "validate-temp"]
            for event in self.accepted_events:
                if event["event"] == "ready":
                    expected += ["validate-home"]
                    if event["item"]["state"] == RAW:
                        expected += ["raw-create"]
                    expected += ["capture-destination", "capture-read", "capture-remove"] * 2
                    if event["item"]["state"] == RAW:
                        expected += ["raw-remove"]
                    expected += ["validate-home"]
            if successful:
                require([row["action"] for row in source] == expected, "wrong worker path receipt action sequence")
        else:
            actions = [row["action"] for row in source]
            require(actions.count("validate-control") == 1 and actions.count("capture-body") == 1 and
                    actions.count("capture-read") == 2 and actions.count("capture-remove") == actions.count("capture-destination") == 3 and
                    actions.count("raw-create") == actions.count("raw-remove") == (1 if r["state"] == RAW else 0),
                    "wrong control path receipt actions")
        temp = Path(r["temp"]["path"])
        pending = {}
        active = {}
        path_uses = []
        for row in source:
            action, facts, result = row["action"], row["actual"], row["result"]
            if action.startswith("validate-"):
                require(result == {"status": "ok", "error": None} or not successful, "failed process path validation")
                fixed = r["home"]
                require(facts["output"] == r["out"]["path"], "wrong path validation output")
                require(facts["fixedHome"] == fixed["path"] and facts["environmentTemp"] == str(temp), "wrong fixed home or TMPDIR")
                for key in ("nsHome", "fileManagerHome"):
                    observed = facts[key]
                    valid_path = observed["path"] == fixed["path"] or (observed["path"] == fixed["path"][len("/private"):] and
                                 os.path.realpath("/tmp") == "/private/tmp")
                    require(valid_path and dict(observed, path=fixed["path"]) == fixed, "wrong actual home object")
            elif action.startswith("raw-"):
                path = Path(facts["path"])
                key = (facts["device"], facts["inode"])
                require(path.parent == temp and re.fullmatch("md-snap-batraw-" + str(row["pid"]) + r"\.[A-Fa-f0-9-]{36}", path.name),
                        "Raw acquisition outside reserved temporary directory")
                if action == "raw-create" and result["status"] == "ok":
                    require(key not in raw_objects and not active and all(type(n) is int and n > 0 for n in key),
                            "reused or out-of-order Raw identity")
                    active[path] = facts
                    raw_objects.add(key)
                    path_uses.append(facts)
                elif result["status"] == "ok":
                    require(path in active and active.pop(path) == facts and not os.path.lexists(path), "unproved Raw removal")
                else:
                    require(not successful, "failed Raw path operation")
            elif action.startswith("capture-"):
                path = Path(facts["path"])
                private = facts["directory"]
                require(private is not None and path.parent.parent == temp and str(path.parent) == private["path"] and
                        re.fullmatch(r"md-wincap-[A-Fa-f0-9-]{36}\.png", path.name), "capture receipt outside reserved temporary directory")
                identity = (private["path"], private["device"], private["inode"])
                if action == "capture-destination":
                    require(identity not in capture_dirs and path not in pending and
                            all(facts[k] is None for k in ("device", "inode", "length")), "reused or preexisting capture destination")
                    capture_dirs.add(identity)
                    pending[path] = [row]
                else:
                    require(path in pending and pending[path][0]["actual"]["directory"] == private, "capture path identity changed")
                    pending[path].append(row)
                    if action == "capture-remove" and result["status"] == "ok":
                        group = pending.pop(path)
                        require(not os.path.lexists(path.parent), "capture removal has residue")
                        if successful:
                            require(len(group) == 3 and group[0]["result"]["status"] == "ok", "incomplete capture lifecycle")
                            middle = group[1]
                            if middle["action"] == "capture-read":
                                require(middle["result"]["status"] == "ok" and middle["actual"] == facts and
                                        all(type(facts[k]) is int and facts[k] > 0 for k in ("device", "inode", "length")),
                                        "capture length, read binding or cleanup differs")
                            else:
                                require(not worker and middle["action"] == "capture-body" and
                                        middle["result"]["status"] == "error" and
                                        re.fullmatch(r"screencapture -l 2147483647 exited [1-9][0-9]*.*", middle["result"]["error"], re.S) and
                                        all(facts[k] is None and middle["actual"][k] is None for k in ("device", "inode", "length")),
                                        "invalid missing-window negative")
            else:
                raise Rejected("unknown real path operation")
        if successful:
            require(not pending and not active and checked_dir(temp)[1] == [], "unclosed temporary reservation")
        if worker:
            owners = [phases["didPrepare"]["raw"] for phases in self.phases.values() if "didPrepare" in phases and
                      phases["didPrepare"]["raw"] is not None]
            actual = [{"path": owner["directory"], "device": owner["device"], "inode": owner["inode"]} for owner in owners]
            require(actual == path_uses[:len(owners)] and (not successful or len(path_uses) == len(owners) == 2),
                    "Raw lifecycle differs from actual worker owner phases")
        self.path_observations(r, source, successful)

    def path_observations(self, r, source, successful):
        launch = r["launch"]
        exchanges = [row for row in self.journal if row["launch"] == launch and row["kind"] in
                     ("path-request", "path-check", "path-reply", "path-eof")]
        require(exchanges and exchanges[-1]["kind"] == "path-eof" and exchanges[-1]["data"] == {"partial": ""},
                "unclosed independent path observer")
        history = exchanges[:-1]
        require(len(history) % 3 == 0, "incomplete independent path request, check or reply")
        pid = next(p["helper"]["pid"] for p in self.processes if p["launch"] == launch and p["helper"])
        expected = {key: r[key] for key in ("version", "run", "launch", "planSHA")}
        expected["pid"] = pid
        barrier_index = {}
        body_index = None
        for row in self.journal:
            if row["launch"] != launch or row["kind"] != "socket-frame":
                continue
            value = one(base64.b64decode(row["data"]["bytes"], validate=True))
            if value.get("event") == "body":
                body_index = row["index"]
            elif value.get("reply") == "begin":
                barrier_index[row["occurrence"]] = [row["index"], self.journal[-1]["index"]]
            elif value.get("event") == "ready" and row["occurrence"] in barrier_index:
                barrier_index[row["occurrence"]][1] = row["index"]
        live = {}
        removing = None
        offset = 0
        for seq, i in enumerate(range(0, len(history), 3), 1):
            a, b, c = history[i:i + 3]
            occurrence = a["occurrence"]
            require((a["kind"], b["kind"], c["kind"]) == ("path-request", "path-check", "path-reply") and
                    a["occurrence"] == b["occurrence"] == c["occurrence"], "reordered independent path observer sequence")
            raw = base64.b64decode(a["data"]["bytes"], validate=True)
            require(a["data"] == {"bytes": base64.b64encode(raw).decode()}, "noncanonical path request bytes")
            request = one(raw)
            identity = dict(expected, seq=seq, index=offset + 1)
            require(request.keys() == identity.keys() | {"step", "action", "actual"}, "invalid independent path request schema")
            same({key: request[key] for key in identity}, identity, "independent path sequence or PID changed")
            step, action, actual = (request[key] for key in ("step", "action", "actual"))
            if r["state"] is None:
                if offset < 2:
                    require(occurrence is None and body_index is not None and body_index < a["index"] and
                            (not barrier_index or c["index"] < min(bound[0] for bound in barrier_index.values())),
                            "initial path request outside body and begin")
                else:
                    require(occurrence in barrier_index and barrier_index[occurrence][0] < a["index"] <
                            c["index"] < barrier_index[occurrence][1], "path request outside active worker occurrence")
            else:
                require(occurrence is None, "control path request belongs to an occurrence")
            is_removal = action in ("raw-remove", "capture-remove")
            failed = False
            if step == "appended":
                require(offset < len(source) and (action, actual) == (source[offset]["action"], source[offset]["actual"]),
                        "independent request differs from raw receipt bytes")
                failed = source[offset]["result"]["status"] == "error"
                offset += 1
                if removing is not None:
                    require(removing == (action, actual), "removal observer sequence differs from receipt")
                    removing = None
                else:
                    require(not is_removal or failed, "unobserved deletion success")
            else:
                require(step == "removing" and is_removal and removing is None, "invalid independent removal sequence")
                removing = (action, actual)
            check = b["data"]
            same({k: check[k] for k in ("seq", "index", "step", "action")},
                 {"seq": seq, "index": identity["index"], "step": step, "action": action},
                 "independent measurement does not identify the request")
            require(check.keys() == {"seq", "index", "step", "action", "objects", "error"} and check["error"] is None,
                    "independent measurement rejected: " + str(check["error"]))
            reply = base64.b64decode(c["data"]["bytes"], validate=True)
            require(c["data"] == {"bytes": base64.b64encode(reply).decode(), "sent": len(reply), "error": None},
                    "independent path reply was partial or unproved")
            same(one(reply), dict(identity, step=step, action=action, decision="ack"), "independent path acknowledgement differs")
            objects = []
            if action.startswith("validate-"):
                objects = [(r[role], "directory") for role in ("home", "temp", "out")]
            elif not failed or action == "capture-body":
                raw_action = action.startswith("raw-")
                directory = actual if raw_action else actual["directory"]
                path = directory["path"]
                if is_removal and step == "appended":
                    require(path in live, "independent absence without owned creation")
                    del live[path]
                    objects = ([] if raw_action else [(actual, "absent")]) + [(directory, "absent")]
                else:
                    if action in ("raw-create", "capture-destination"):
                        require(path not in live, "independent path child reused")
                        live[path] = directory
                    same(live.get(path), directory, "independent child identity differs during use or removal")
                    objects = [(directory, "directory")]
                    if not raw_action:
                        kind = "absent" if actual["length"] is None else "file"
                        if action != "capture-body" or len(check["objects"]) == 2:
                            objects.append((actual, kind))
            require(len(objects) == len(check["objects"]), "independent measurement missing object or absence")
            for observed, (fact, kind) in zip(check["objects"], objects):
                self.path_measurement(observed, fact, kind)
        require(offset == len(source) and removing is None and (not successful or not live),
                "receipt or deletion lacks independent path observation")

    def path_measurement(self, obj, fact, kind):
        require(obj.keys() == {"path", "kind", "lookup", "descriptor", "stat", "statOutput", "statExit"} and
                obj["path"] == fact["path"] and obj["kind"] == kind, "independent measured object differs")
        if kind == "absent":
            require(all(obj[k] is None for k in ("lookup", "descriptor", "stat", "statOutput", "statExit")),
                    "invalid independent absence observation")
            return
        current = obj["descriptor"]
        same(current, obj["lookup"], "observed descriptor and lookup differ")
        require(current.keys() == {"device", "inode", "length", "uid", "mode", "links"} and
                all(type(v) is int for v in current.values()) and current["uid"] == os.geteuid() and
                (current["device"], current["inode"]) == (fact["device"], fact["inode"]),
                "independent observed object identity changed")
        if kind == "directory":
            require(stat.S_ISDIR(current["mode"]) and stat.S_IMODE(current["mode"]) == 0o700,
                    "independent observed directory is unsafe")
        else:
            require(stat.S_ISREG(current["mode"]) and current["links"] == 1 and current["length"] == fact["length"] > 0,
                    "independent observed file length or type differs")
        triple = [current[key] for key in ("length", "device", "inode")]
        same(obj["stat"], triple, "independent stat differs from observed lookup")
        raw = (" ".join(map(str, triple)) + "\n").encode()
        require(type(obj["statExit"]) is int and obj["statExit"] == 0 and obj["statOutput"] == base64.b64encode(raw).decode(),
                "independent stat byte or exit evidence differs")

    def comparisons_all(self):
        for state in (NORMAL, RAW):
            self.compute_pair(state, None, "A/B", self.controls.get((state, "A")), self.controls.get((state, "B")))
        if self.plan is not None:
            for item in self.plan["items"]:
                for side in ("A", "B"):
                    self.compute_pair(item["state"], item["ordinal"], side, self.stages.get(item["occurrence"]),
                                      self.controls.get((item["state"], side)))

    def compute_pair(self, state, ordinal, side, left, right):
        def compare(path_a, path_b, fact_a, fact_b):
            same(check_file(path_a)[1], fact_a, "left comparison original replaced")
            same(check_file(path_b)[1], fact_b, "right comparison original replaced")
            run = subprocess.run(["/usr/bin/cmp", "-s", path_a, path_b], env={"LC_ALL": "C"}, check=False)
            require(run.returncode in (0, 1), "cmp returned a non-decision")
            same(check_file(path_a)[1], fact_a, "left comparison original changed")
            same(check_file(path_b)[1], fact_b, "right comparison original changed")
            return run.returncode

        file_code = None
        row_code = None
        if left and right and left["png"] and right["png"]:
            file_code = self.verify("original PNG cmp", compare, left["png"], right["png"],
                                    self.sealed[left["png"]], self.sealed[right["png"]])
        if left and right and left["row"] and right["row"]:
            row_code = self.verify("full LF row cmp", compare, left["row"], right["row"], left["rowFact"], right["rowFact"])
        changed = ([column for column, a, b in zip(COLUMNS, left["fields"], right["fields"]) if a != b]
                   if row_code == 1 else [])
        self.comparisons.append({"state": state, "ordinal": ordinal, "side": side,
                                 "fileEqual": None if file_code is None else file_code == 0,
                                 "rowEqual": None if row_code is None else row_code == 0, "fileExit": file_code, "rowExit": row_code,
                                 "left": left, "right": right, "differingColumns": changed,
                                 "fileUnavailable": None if file_code is not None else
                                    ("original PNG missing or invalid" if not (left and right and left["png"] and right["png"]) else "cmp failed"),
                                 "rowUnavailable": None if row_code is not None else
                                    ("complete result row missing or invalid" if not (left and right and left["row"] and right["row"]) else "cmp failed")})

    def dispositions(self):
        if self.plan is None:
            return []
        attempted = set()
        paths = set()
        paths_known = True
        if self.permissions_proved:
            for row in self.journal:
                if row["kind"] not in ("channel", "socket-frame"):
                    attempted.add(row["occurrence"])
                if row["kind"] in ("artifact", "available-original"):
                    publications = [row["data"]]
                elif row["kind"] == "close":
                    publications = row["data"].get("artifacts")
                else:
                    continue
                if type(publications) is not list:
                    paths_known = False
                    continue
                for publication in publications:
                    path = publication.get("path") if type(publication) is dict else None
                    if type(path) is str:
                        paths.add(path)
                    else:
                        paths_known = False
        result = []
        for item in self.plan["items"]:
            occurrence = item["occurrence"]
            value = "unresolved"
            if occurrence in self.ready:
                value = "provisional"
            elif occurrence in self.starts:
                if occurrence == self.stopped_occurrence:
                    value = "stopped"
            elif (self.permissions_proved and paths_known and self.stage_members is not None and
                  occurrence not in self.stage_members and occurrence not in attempted and occurrence not in self.begins):
                out = Path(self.plan["out"]) / self.plan["run"] / self.plan["generation"] / "1" / occurrence
                bases = (str(out), str(out.relative_to(self.root)))
                if not any(path == base or path.startswith(base + "/") for path in paths for base in bases):
                    value = "unstarted"
            result.append(dict(item, disposition=value))
        return result

    def reader_reports(self, independent_status, dispositions):
        modes = ["verify"] if self.config["offline"] else ["verify", "liveCanary"]
        require([reader["mode"] for reader in self.readers] == modes, "incomplete independent reader execution")
        for record in self.readers:
            self.verify(record["mode"] + " reader", self.reader_report, record, independent_status, dispositions)

    def reader_report(self, record, independent_status, dispositions):
        mode = record["mode"]
        require(record["argv"] == [self.config["check"], "--" + mode, str(self.root), self.config["fullID"], self.config["bundleSHA"]] and
                record["intent"] == self.freeze["intent"] and type(record["pid"]) is int and record["pid"] > 0,
                "reader did not receive original external freeze pair")
        for key in ("stdout", "stderr"):
            same(check_file(record[key]["path"])[1], record[key], "reader original output changed")
        report = one(check_file(record["stdout"]["path"])[0], floats=True)
        require(type(record["exit"]) is int and record["exit"] in (0, 1, 2) and
                type(report["status"]) is int and report["status"] == record["exit"] and report["committed"] == 0,
                "reader exit or commit disagreement")
        self.valid_reader_codes.append(record["exit"])

        def compare(fact, expected, observed, reason):
            if encode(expected) != encode(observed):
                self.reader_disagreements.append({"mode": mode, "fact": fact, "expected": expected, "reader": observed})
                self.errors.append({"at": mode + " reader", "reason": reason})

        compare("status", independent_status, record["exit"], "reader and independent run status disagree")
        if mode == "verify":
            self.reader = report
        elif self.reader:
            same({k: v for k, v in report.items() if k != "liveCanary"},
                 {k: v for k, v in self.reader.items() if k != "liveCanary"}, "two reader modes disagree")
        if report.keys() == {"errors", "status", "committed"} and record["exit"] == 2 and report["errors"]:
            raise Rejected("reader rejected evidence before replay: " + str(report["errors"]))
        require(report.keys() == READER_KEYS and report["run"] == self.freeze["run"] and
                report["context"] == self.freeze["context"] and report["liveCanary"] is (mode == "liveCanary"),
                "invalid reader scope or report schema")
        reader_pairs = report["controlComparisons"] + report["comparisons"]
        keys = ("state", "ordinal", "side", "fileEqual", "rowEqual", "differingColumns")
        expected = [{k: pair[k] for k in keys} for pair in self.comparisons]
        observed = [{k: pair[k] for k in keys} for pair in reader_pairs]
        compare("comparisons", expected, observed, "reader comparison differs from independent cmp")
        compare("events", self.accepted_events, report["events"], "reader accepted events differ from observed worker")
        compare("prefix", self.prefix, report["prefix"], "reader prefix differs from original replies")
        compare("terminal", self.terminal, report["terminal"], "reader terminal or ordered causes differ from original observation")
        compare("dispositions", [item["disposition"] for item in dispositions],
                [stage["disposition"] for stage in report["stages"]], "reader disposition differs from independent replay")
        compare("statuses", [
            {"kind": row["kind"], "launch": row["launch"], "occurrence": row["occurrence"],
             "data": {k: v for k, v in row["data"].items() if k != "environment"}}
            for row in self.journal if row["kind"] in ("guard", "spawn", "exit", "compare")
        ], report["statuses"], "reader raw statuses differ from original process observations")
        if record["exit"] == 2:
            self.errors.append({"at": mode + " reader", "reason": "reader rejected closed evidence", "readerErrors": report["errors"]})

    def complete(self, freeze_pinned, seal_pinned):
        self.errors.extend(dict(error, at="collection") for error in self.seal["collectionErrors"])
        self.verify("raw seal", self.closed_evidence)
        originals_proved = self.verify("seal and pins", self.original)
        if freeze_pinned:
            self.verify("frozen plan", self.frozen_plan)
        logs_complete, logs_pinned = self.observer_records()
        reservations_proved = self.verify("observer projection", self.reservations)
        # Projection may stop at a gap after collecting frames that replay can still authenticate.
        if originals_proved and freeze_pinned and seal_pinned and logs_pinned and reservations_proved and self.plan is not None:
            self.verify("channel projection", self.project_channel, logs_complete)
        self.verify("processes", self.process_facts)
        self.verify("artifact closures", self.scopes)
        self.verify("protocol", self.replay)
        for key, method in (("worker stage membership", self.worker_stage_members), ("receipt lifetimes", self.path_facts),
                            ("independent comparisons", self.comparisons_all)):
            self.verify(key, method)
        dispositions = self.dispositions()
        stopped = self.terminal is not None and self.terminal["result"] == "stopped"
        difference = any(False in (pair["fileEqual"], pair["rowEqual"]) for pair in self.comparisons)
        all_compared = len(self.comparisons) == 8 and all(
            None not in (pair["fileEqual"], pair["rowEqual"]) for pair in self.comparisons)
        raw_status = 1 if stopped or difference else 0
        accepted = (stopped and self.permissions_proved and all(item["disposition"] != "unresolved" for item in dispositions)) or (
            all_compared and self.terminal is not None and self.terminal["result"] == "complete" and len(self.prefix) == 3)
        independent_status = 2 if self.errors or self.seal["collectionErrors"] or not accepted else raw_status
        self.verify("reader", self.reader_reports, independent_status, dispositions)
        if len(self.valid_reader_codes) != (1 if self.config["offline"] else 2):
            self.errors.append({"at": "status", "reason": "reader status evidence is incomplete"})
        code = 2 if self.errors else independent_status
        return {"version": 1, "run": self.freeze["run"], "intent": self.freeze["intent"], "context": self.freeze["context"],
                "status": code, "underlying": raw_status if stopped or difference or accepted else None,
                "committed": 0, "starts": self.starts, "begins": self.begins, "prefix": self.prefix, "events": self.accepted_events,
                "ready": self.ready, "pendingBarrier": self.pending, "permissionsProved": self.permissions_proved,
                "terminal": self.terminal, "dispositions": dispositions, "processes": self.processes,
                "workerPaths": self.receipts.get(self.worker["launch"], []), "comparisons": self.comparisons,
                "readerDisagreements": self.reader_disagreements, "readers": self.readers,
                "errors": self.errors, "controlPaths": {r["launch"]: self.receipts.get(r["launch"], []) for r in self.planned[:-1]},
                "observations": self.journal}


def format_status(value):
    return str(value) if type(value) is int and value >= 0 else "signal:" + str(-value)


def main(args):
    try:
        require(len(args) == 7, "expected freeze, original seal, reader outcomes and decision paths with original pins")
        freeze_path, seal_path, readers_path, decision_path = map(Path, args[:4])
        raw_inputs = [check_file(path)[0] for path in (freeze_path, seal_path, readers_path)]
        freeze, seal, index = map(one, raw_inputs)
        review = Review(freeze, seal, index["readers"], decision_path)
        pinned = [digest(data) == original for data, original in zip(raw_inputs, args[4:])]
        for path, proved in zip((freeze_path, seal_path, readers_path), pinned):
            if not proved:
                review.errors.append({"at": str(path), "reason": "external proof differs from original pin"})
        report = review.complete(*pinned[:2])
        save(decision_path, encode(report))
        return report["status"]
    except (Rejected, OSError, ValueError, KeyError, IndexError, TypeError) as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
