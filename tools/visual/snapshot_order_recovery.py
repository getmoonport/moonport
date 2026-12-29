"""Durable permission and whole-group recovery for the private serial snapshot path.

Keep create's directory and header pins independently. Retain each original freeze
pin before permit, and each successful engine closure before accept. Recovery history
is ordered from the range's first group and includes every issued group. One trailing
untouched preparation may be retained without a permit. Its identity cannot be reused,
and the caller must arrange fresh preparation at the same engine path before asking
for permission. Recovery never changes the engine tree.
"""

from contextlib import ExitStack, contextmanager
import fcntl
import os
from pathlib import Path
import re
import stat
import threading
from types import MappingProxyType
import uuid


def _value(value):
    if type(value) in (dict, MappingProxyType):
        if any(type(key) is not str for key in value):
            raise TypeError("ordered recovery keys must be strings")
        return {key: _value(item) for key, item in value.items()}
    if type(value) in (list, tuple):
        return [_value(item) for item in value]
    if value is None or type(value) in (str, int, bool):
        return value
    raise TypeError("ordered recovery requires JSON values")


def _immutable(value):
    if type(value) is dict:
        return MappingProxyType({key: _immutable(item) for key, item in value.items()})
    if type(value) is list:
        return tuple(_immutable(item) for item in value)
    return value


class OrderedRecovery:
    """A locked session. Use create or recover, then close it with a with statement.

    Scope has version, session, outer, scheduleID, config, selection and versions
    (build, worker, readiness). Each independent history row has index, originalFreeze
    and closure (None until a verified successful closure is retained). All paths
    and pins use the private bench module's exact facts.
    """

    def __init__(self, engine, exclusive_rename, directory, scope):
        self._engine = engine
        self._bench = engine.B
        self._rename = exclusive_rename
        B = self._bench
        B.components(directory)
        self._path = Path(directory)
        self._scope = B.parse(B.frame(_value(scope)))
        B.fields(self._scope, "version session outer scheduleID config selection versions")
        B.fields(self._scope["versions"], "build worker readiness")
        session = self._scope["session"]
        B.need(type(self._scope["version"]) is int and self._scope["version"] == 1
               and type(session) is str and str(uuid.UUID(session)) == session
               and all(type(v) is str and v for v in
                       (self._scope["scheduleID"], *self._scope["versions"].values())),
               "invalid ordered recovery scope identity or version")
        B.need(type(self._scope["outer"]) is str and type(self._scope["config"]) is dict,
               "invalid ordered recovery outer or config")
        self._config = self._scope["config"]
        B.need("groupIndex" not in self._config and "parallelDrawing" not in self._config,
               "ordered recovery requires the full serial config without a group index")
        B.components(self._scope["outer"])
        self._outer = Path(self._scope["outer"])
        B.components(self._config["cwd"])
        for engine_path in (self._outer, Path(self._config["cwd"])):
            B.need(not self._path.is_relative_to(engine_path) and not engine_path.is_relative_to(self._path),
                   "ordered recovery session overlaps the engine tree")
        self._pin(self._scope["selection"], self._outer / "selection/proof.json")
        self._groups, self._catalog, _, _ = B.ordered_inputs_version(self._config)
        ordered = self._config["ordered"]
        self._next = ordered["first"]
        self._end = self._next + ordered["count"]
        self._owner = threading.current_thread()
        self._lock = ExitStack()
        self._busy = False
        self._entered = False
        self._closed = False
        self._header = None
        self._previous = None
        self._pending = None
        self._handle = None
        self._terminal = None
        self._uncertainty = None
        self._orphan = None
        self._entries = []
        self._records = []
        self._identities = set()
        self._d2_bound = None

    @classmethod
    def create(cls, engine, exclusive_rename, directory, scope):
        """Return the live owner, its directory pin and its header pin."""
        owner = cls(engine, exclusive_rename, directory, scope)
        B = owner._bench
        with ExitStack() as opening:
            with B.directory(owner._path.parent) as parent:
                B.private_dir(owner._path)
                owner._open(opening)
                os.fsync(parent)
            owner._inputs()
            owner._header = owner._write("header.json", owner._header_record())
            owner._lock = opening.pop_all()
        return owner, _immutable(owner._directory), _immutable(owner._header[1])

    @classmethod
    def recover(cls, engine, exclusive_rename, directory, scope, *, directory_pin, header_pin, history):
        """Reverify the retained authority before returning a locked owner."""
        owner = cls(engine, exclusive_rename, directory, scope)
        B = owner._bench
        with ExitStack() as opening:
            owner._open(opening)
            B.need(B.frame(_value(directory_pin)) == B.frame(owner._directory),
                   "ordered recovery directory differs from its independent pin")
            owner._header = owner._record("header.json")
            pin = _value(header_pin)
            owner._pin(pin, owner._path / "header.json")
            B.need(owner._header == (B.frame(owner._header_record()), pin),
                   "ordered recovery header differs from its independent authority")
            owner._recover(_value(history))
            owner._lock = opening.pop_all()
        return owner

    def __enter__(self):
        self._check_owner()
        self._bench.need(not self._entered, "ordered recovery context is already entered")
        self._entered = True
        return self

    def __exit__(self, exc_type, exc, traceback):
        self._check_owner()
        self._handle = None
        self._closed = True
        self._lock.close()

    @property
    def snapshot(self):
        self._check_owner()
        return self._snapshot()

    def completed_records(self):
        self._check_owner()
        B = self._bench
        B.need(self._next == self._end and self._pending is None and self._terminal is None
               and self._uncertainty is None and self._orphan is None and self._d2_bound is True,
               "durable range is incomplete or lacks live D2 binding")
        self._verify_boundary()
        for index, (permit, commit) in enumerate(self._records, self._config["ordered"]["first"]):
            self._verify_record(f"permit-{index}.json", permit)
            self._verify_record(f"commit-{index}.json", commit)
        return [[permit[1], commit[1]] for permit, commit in self._records]

    def _snapshot(self):
        pending = self._pending
        terminal = self._terminal
        uncertainty = self._uncertainty
        if pending is not None and self._handle is None and uncertainty is None:
            uncertainty = "issued group has no acknowledged commit"
        eligible = not (pending or terminal or uncertainty) and self._next < self._end
        return _immutable({"entries": self._entries, "possiblyStarted": [] if pending is None else pending["positions"],
                           "terminal": terminal, "uncertainty": uncertainty,
                           "nextIndex": self._next if eligible else None, "untouchedPreparation": self._orphan})

    def _check_owner(self):
        B = self._bench
        B.need(threading.current_thread() is self._owner and not self._closed,
               "ordered recovery owner is closed or belongs to another thread")
        if self._busy:
            self._poison("reentrant ordered recovery call")
            raise B.Invalid(self._uncertainty)

    def _poison(self, reason):
        self._handle = None
        if self._uncertainty is None:
            self._uncertainty = reason

    @contextmanager
    def _operation(self):
        self._check_owner()
        self._busy = True
        try:
            self._check_directory()
            yield
        except self._bench.Cancelled as exc:
            reason = str(exc) or type(exc).__name__
            self._poison(reason)
            if self._terminal is None:
                self._record_stop(reason, None)
            raise
        except BaseException as exc:
            self._poison(str(exc) or type(exc).__name__)
            raise
        finally:
            self._busy = False

    def _check_active(self):
        self._bench.need(self._terminal is None and self._uncertainty is None,
                         "ordered recovery owner is stopped or uncertain")

    def _open(self, opening):
        self._fd = opening.enter_context(self._bench.directory(self._path))
        fcntl.flock(self._fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self._directory = self._check_directory()

    def _check_directory(self):
        B = self._bench
        info = B.validate_fd(self._fd, self._path, True)
        B.need(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
               "ordered recovery session directory is not private")
        return {"path": str(self._path), "device": info.st_dev, "inode": info.st_ino}

    def _header_record(self):
        return {"version": 1, "directory": self._directory, "scope": self._scope}

    def _record(self, name):
        return self._bench.file_fact(self._path / name, private_mode=0o600)

    def _sync_record(self, name, record):
        B = self._bench
        path = self._path / name
        fd = os.open(name, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=self._fd)
        try:
            info = B.validate_fd(fd, path, False)
            _, pin = record
            B.need((info.st_dev, info.st_ino, info.st_size) == (pin["device"], pin["inode"], pin["length"])
                   and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600,
                   "ordered recovery record changed before sync: " + name)
            os.fsync(fd)
        finally:
            os.close(fd)

    def _sync_directory(self):
        os.fsync(self._fd)
        self._check_directory()

    def _verify_record(self, name, record):
        self._bench.need(self._record(name) == record, "changed ordered recovery record: " + name)

    def _write(self, name, value, *, stage=False):
        B = self._bench
        raw = B.frame(value)
        self._check_directory()
        B.write(self._path / name, raw)
        record = self._record(name)
        B.need(record[0] == raw, "ordered recovery record differs at creation: " + name)
        self._sync_record(name, record)
        if not stage:
            self._sync_directory()
        self._verify_record(name, record)
        return record

    def _pin(self, pin, path):
        B = self._bench
        B.fields(pin, "path device inode length sha256")
        B.need(type(pin["path"]) is str and pin["path"] == str(path)
               and all(type(pin[key]) is int and pin[key] >= 0 for key in ("device", "inode", "length"))
               and type(pin["sha256"]) is str and re.fullmatch(r"[0-9a-f]{64}", pin["sha256"]),
               "invalid ordered evidence pin: " + str(path))

    def _read_pin(self, pin, path):
        B = self._bench
        self._pin(pin, path)
        raw, actual = B.file_fact(path)
        B.need(actual == pin, "changed ordered evidence: " + str(path))
        return raw

    def _inputs(self):
        B = self._bench
        groups, catalog, _, _ = B.ordered_inputs_version(self._config)
        B.need(groups == self._groups and catalog == self._catalog, "ordered schedule or catalog changed")
        inventories = self._engine.checked_inputs(self._config, parallel_references=False)
        selection = self._scope["selection"]
        path = selection["path"]
        B.need(B.digest_fact(path) == selection, "ordered selection pin changed")
        proof = self._engine.selection_validate(path, self._config)
        B.need(B.digest_fact(path) == selection and proof["fullID"] == self._config["fullID"]
               and proof["selector"] == self._config["selector"], "ordered selection identity changed")
        return inventories

    def _prepared(self, index, pin, inventories, *, freeze=None, untouched=False):
        B = self._bench
        group = self._outer / f"group-{index}"
        root, observation = group / "root", group / "observation"
        for path in (group, root, observation, group / "report"):
            B.directory_fact(path, private=True)
        raw = self._read_pin(pin, observation / "freeze.json")
        original = B.parse(raw)
        B.fields(original, "version run intent context planSHA selection config reservations root observation outer originalInputs")
        config = dict(self._config, groupIndex=index)
        B.need(raw == B.frame(original) and (freeze is None or raw == B.frame(freeze))
               and type(original["version"]) is int and original["version"] == 1
               and original["intent"] == B.FAMILY_INTENT and original["outer"] == str(group)
               and original["root"] == str(root) and original["observation"] == str(observation)
               and B.frame(original["selection"]) == B.frame(self._scope["selection"])
               and B.frame(original["config"]) == B.frame(config)
               and type(original["reservations"]) is list and len(original["reservations"]) == 1,
               "ordered preparation differs from the original freeze or scope")
        reservation, = original["reservations"]
        plan_bytes, plan = B.family_plan(root, reservation, config)
        B.need(original["run"] == plan["run"] and original["context"] == plan["context"]
               and original["planSHA"] == reservation["planSHA"] == B.sha(plan_bytes)
               and plan_bytes == B.frame(plan), "ordered preparation run, context or plan differs")
        reservation_path = observation / (plan["launch"] + ".reservation.json")
        B.need(B.read(reservation_path) == B.frame(reservation), "ordered reservation record changed")
        input_files = self._engine.launch_context(config, plan["run"], inventories)
        input_files["plan.json"] = plan_bytes
        inputs = original["originalInputs"]
        B.need(type(inputs) is list and len(inputs) == len(input_files), "ordered frozen inputs are missing")
        for fact, (name, expected) in B.strict_zip(inputs, input_files.items()):
            B.need(self._read_pin(fact, root / name) == expected, "ordered original input differs: " + name)
        if untouched:
            with ExitStack() as held:
                B.check_reservation(reservation, held, expect_empty=True)
            B.need(not os.path.lexists(group / "guards") and not os.listdir(group / "report")
                   and not B.read(observation / (plan["launch"] + ".receipts.jsonl")),
                   "ordered preparation already contains dispatch evidence")
        positions = []
        prefix = []
        for item in plan["items"]:
            positions.append(dict(item, key=[self._scope["scheduleID"], index, item["ordinal"]], theme=plan["theme"],
                                  prefix=list(prefix), run=plan["run"], launch=plan["launch"],
                                  generation=plan["generation"], attempt=plan["attempt"]))
            prefix.append(item["occurrence"])
        identities = {plan["run"], plan["launch"], plan["generation"], *prefix}
        B.need(not self._identities.intersection(identities), "reused ordered run or occurrence identity")
        return {"freeze": original, "plan": plan, "positions": positions, "identities": identities}

    def _permit_record(self, index, original_pin, prepared):
        return {"version": 1, "headerSHA": self._header[1]["sha256"], "index": index,
                "previousCommitSHA": None if self._previous is None else self._previous[1]["sha256"],
                "originalFreeze": original_pin, "positions": prepared["positions"]}

    def permit(self, freeze, original_freeze_pin):
        """Persist the whole next group before returning its one-use dispatch handle."""
        B = self._bench
        with self._operation():
            self._check_active()
            B.need(self._pending is None and self._next < self._end and type(freeze) is dict,
                   "no untouched ordered group or original preparation is available")
            index, pin = self._next, _value(original_freeze_pin)
            self._verify_boundary()
            prepared = self._prepared(index, pin, self._inputs(), freeze=_value(freeze), untouched=True)
            B.check_interruption()
            self._check_active()
            self._pending = self._permit_record(index, pin, prepared)
            self._permit = self._write(f"permit-{index}.json", self._pending)
            B.check_interruption()
            self._check_active()
            self._orphan = None
            self._handle = object()
            return self._handle

    def _verify_boundary(self):
        self._verify_record("header.json", self._header)
        if self._previous is not None:
            self._verify_record(f"commit-{self._next - 1}.json", self._previous)

    def _closure_fields(self, index, closure):
        B = self._bench
        B.fields(closure, "index status observed report seal")
        B.need(type(closure["index"]) is int and closure["index"] == index
               and type(closure["status"]) is int and closure["status"] in (0, 1, 2)
               and type(closure["observed"]) is int and closure["observed"] >= 0,
               "ordered serial closure differs from the active group")

    def _seal(self, closure, group, freeze, freeze_pin):
        B = self._bench
        raw = self._read_pin(closure["seal"], group / "report/raw-seal.json")
        seal = B.parse(raw)
        B.fields(seal, "version run intent files directories errors collectionErrors readers")
        B.need(raw == B.frame(seal) and type(seal["version"]) is int and seal["version"] == 1
               and seal["run"] == freeze["run"] and seal["intent"] == B.FAMILY_INTENT
               and seal["errors"] == seal["collectionErrors"] == [] and seal["readers"] is None
               and type(seal["files"]) is list and type(seal["directories"]) is list,
               "unclean ordered serial raw seal")
        roots = tuple(group / name for name in ("root", "observation", "guards", "selection"))
        files = {}
        for pin in seal["files"]:
            B.components(pin["path"])
            path = Path(pin["path"])
            self._pin(pin, path)
            B.need(path not in files and any(parent in path.parents for parent in roots),
                   "duplicate or out-of-group ordered sealed file")
            files[path] = pin
        directories = {}
        for pin in seal["directories"]:
            B.fields(pin, "path device inode")
            B.components(pin["path"])
            path = Path(pin["path"])
            B.need(path not in directories and any(path.is_relative_to(parent) for parent in roots[:2])
                   and type(pin["device"]) is int and type(pin["inode"]) is int,
                   "duplicate or out-of-group ordered sealed directory")
            directories[path] = pin
        held_inputs = [freeze_pin, *freeze["originalInputs"]]
        B.need(all(files.get(Path(pin["path"])) == pin for pin in held_inputs) and
               all(root in directories for root in roots[:2]), "ordered seal omits freeze or prepared inputs")
        self._engine.check_ordered_seal(closure, protected="protectedComparison" in freeze["config"])
        return files, directories

    def _closure_entries(self, index, closure, prepared, freeze_pin, *, require_d2=False):
        B = self._bench
        freeze, plan, positions = (prepared[key] for key in ("freeze", "plan", "positions"))
        group = Path(freeze["outer"])
        root = Path(freeze["root"])
        reservation, = freeze["reservations"]
        self._closure_fields(index, closure)
        B.need(closure["status"] == 0 and closure["observed"] == len(positions),
               "ordered serial closure is incomplete")
        report_path = group / "report/report.json"
        raw = self._read_pin(closure["report"], report_path)
        report = B.parse(raw)
        B.fields(report, "version intent diagnosticOnly outer run status committed publication planned actual prefix started "
                 "unstarted missing errors cleanupLog terminal wrapper proofs")
        prefix = [position["occurrence"] for position in positions]
        expected = {"version": 1, "intent": B.FAMILY_INTENT, "diagnosticOnly": True, "outer": str(group),
                    "run": plan["run"], "status": 0, "committed": 0, "publication": {"state": "absent", "path": None},
                    "planned": plan["items"], "prefix": prefix, "started": None, "unstarted": [], "missing": [],
                    "errors": [], "cleanupLog": [], "terminal": {"result": "complete", "first": None, "secondary": []},
                    "proofs": {"selection": freeze["selection"], "freeze": freeze_pin["path"], "originalFreeze": freeze_pin,
                               "seal": str(group / "report/raw-seal.json")}}
        actual = report["actual"]
        B.need(raw == B.frame(report) and B.frame({key: report[key] for key in expected}) == B.frame(expected)
               and type(actual) is list and len(actual) == len(positions), "unclean or incomplete ordered family report")
        B.need(all(type(row) is dict for row in actual), "invalid ordered actual occurrence")
        versions = {"d2" in row for row in actual}
        B.need(len(versions) == 1, "mixed D2 source evidence")
        bound, = versions
        B.need((bound or not require_d2)
               and (self._d2_bound is None or self._d2_bound == bound),
               "missing or mixed D2 source evidence")

        files, directories = self._seal(closure, group, freeze, freeze_pin)
        wrapper = report["wrapper"]
        B.fields(wrapper, "argv wrapperPID wrapperExit error preflight wrapperLog collector")
        guard = group / "guards" / plan["launch"]
        collector = wrapper["collector"]
        B.fields(collector, "pid helperExit terminal errors diagnostic guardEnvironment")
        pid = collector["pid"]
        expected_diagnostic = {"prefix": prefix, "active": None, "actual": actual, "cleanupLog": []}
        B.need(type(wrapper["wrapperPID"]) is int and wrapper["wrapperPID"] > 0
               and type(wrapper["wrapperExit"]) is int and wrapper["wrapperExit"] == 0 and wrapper["error"] is None
               and wrapper["preflight"] == str(guard / "preflight.log") and wrapper["wrapperLog"] == str(guard / "wrapper.log")
               and guard / "preflight.log" in files and guard / "wrapper.log" in files
               and type(pid) is int and pid > 0 and type(collector["helperExit"]) is int and collector["helperExit"] == 0
               and collector["errors"] == [] and collector["terminal"] == expected["terminal"]
               and type(collector["guardEnvironment"]) is dict
               and B.frame(collector["diagnostic"]) == B.frame(expected_diagnostic)
               and self._read_pin(files[guard / "outcome.json"], guard / "outcome.json") == B.frame(collector),
               "unclean ordered serial wrapper or collector exit")
        self._engine.verify_family_guard_environment(freeze["config"], {"reservation": reservation}, collector["guardEnvironment"])

        receipt_path = Path(freeze["observation"]) / (plan["launch"] + ".receipts.jsonl")
        receipts = [B.parse((line + "\n").encode()) for line in B.lines(self._read_pin(files[receipt_path], receipt_path))]
        for sequence, receipt in enumerate(receipts, 1):
            B.check_receipt(receipt, reservation, pid, sequence)
        B.need(len(receipts) >= 2, "ordered path receipt setup is missing")
        B.validation(receipts[0], "validate-home", reservation, plan["out"])
        B.validation(receipts[1], "validate-temp", reservation, plan["out"])
        B.need(not os.listdir(reservation["temp"]["path"]), "ordered worker has temporary residue")
        offset, entries, capture_parents, raw_owners = 2, [], set(), []
        for item, position, observed in B.strict_zip(plan["items"], positions, actual):
            row = self._catalog[item["state"].encode()][1]
            end = offset + (10 if row["raw"] else 8)
            output = B.occurrence_output(plan, item)
            B.fields(observed, "ordinal occurrence state theme prefix ready captures output originals reference" +
                     (" archiveWitness" if row["imports"] else "") + (" d2" if bound else ""))
            identity = {key: position[key] for key in ("ordinal", "occurrence", "state", "theme", "prefix")}
            B.need(B.frame({key: observed[key] for key in identity}) == B.frame(identity)
                   and observed["output"] == str(output), "ordered occurrence or UUID prefix differs")
            owner = self._readiness(observed["ready"], item, output, row, pid, len(positions), directories)
            if owner is not None:
                B.record_ordered_raw_owner(owner, raw_owners)
            segment = receipts[offset:end]
            parents = B.worker_receipts(segment, reservation, output, item["state"], owner, row["raw"])
            B.need(len(set(parents)) == 2 and not capture_parents.intersection(parents), "reused ordered capture path")
            capture_parents.update(parents)
            d2_expected = B.ordered_d2_expectation(position, row, freeze["planSHA"], pid) if bound else None
            self._originals(freeze["config"], root, output, item["state"], observed, segment, files,
                            d2_expected=d2_expected, reservation=reservation)
            entries.append(dict(position, output=str(output), originals=observed["originals"],
                                captures=observed["captures"], reference=observed["reference"]))
            offset = end
        B.need(offset == len(receipts), "ordered closure has additional path receipts")
        self._d2_bound = bound
        return entries

    def _readiness(self, ready, item, output, row, pid, last, directories):
        B = self._bench
        B.fields(ready, "assignment fixture geometry bindings counts files sample retirementTurns ordered")
        B.need(ready["assignment"] == dict.fromkeys(("admitted", "entered", "prepared", "placed", "written", "restored"),
                                                   item["state"]), "ordered readiness assignment differs")
        geometry = ready["geometry"]
        B.fields(geometry, "scale pixels")
        pixels = geometry["pixels"]
        B.need(type(geometry["scale"]) is int and geometry["scale"] == 2 and type(pixels) is list and len(pixels) == 2
               and all(type(value) is int and value > 0 for value in pixels), "invalid ordered readiness geometry")
        counts, sample = ready["counts"], ready["sample"]
        B.fields(counts, "bodies retiredBodies survivors pools callbacks")
        B.fields(sample, "source pid ordinal status bytes errno")
        ordinal = item["ordinal"]
        B.need(type(counts["bodies"]) is int and counts["bodies"] > 0
               and B.frame(counts) == B.frame({"bodies": counts["bodies"], "retiredBodies": 0, "survivors": 0,
                                               "pools": 2, "callbacks": 1})
               and type(ready["retirementTurns"]) is int and ready["retirementTurns"] == (3 if ordinal == last else 0)
               and type(sample["bytes"]) is int and sample["bytes"] > 0
               and B.frame(sample) == B.frame({"source": "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint",
                                               "pid": pid, "ordinal": ordinal, "status": 0,
                                               "errno": None, "bytes": sample["bytes"]}),
               "ordered readiness cleanup, retirement or sample differs")
        B.ordered_family_fixture(ready["fixture"], ready["ordered"], row, pid)
        chain = [*reversed(tuple(output.parents)[:4]), output, output / "current"]
        bindings = [B.directory_fact(path, private=True) for path in chain]
        B.need(B.frame(ready["bindings"]) == B.frame(bindings) and all(directories[path] == fact
               for path, fact in B.strict_zip(chain, bindings)), "ordered ready output directory changed")
        return ready["ordered"]["raw"]

    def _originals(self, config, root, output, state, observed, receipts, sealed, *, d2_expected, reservation):
        B = self._bench
        originals = observed["originals"]
        roles = {"png": "current/" + state + ".png", "rendered.tsv": "rendered.tsv", "timing.txt": "timing.txt",
                 "results.tsv": "results.tsv", "compare.log": "compare.log"}
        B.need(type(originals) is list and len(originals) in (len(roles), len(roles) + 1),
               "ordered occurrence lacks complete original roles")
        if len(originals) > len(roles):
            roles["mask"] = "diff/" + state + ".png"
        data, ready_facts = {}, []
        for (role, local), original in B.strict_zip(roles.items(), originals):
            path = output / local
            B.fields(original, "path device inode length sha256 role")
            pin = {key: value for key, value in original.items() if key != "role"}
            self._pin(pin, path.relative_to(root))
            if role == "compare.log":
                fact = B.digest_fact(path, empty=True, relative=root)
            else:
                data[role], fact = B.file_fact(path, relative=root)
            B.need(original["role"] == role and fact == pin and sealed.get(path) == dict(pin, path=str(path)),
                   "changed ordered original: " + str(path))
            if role in ("png", "rendered.tsv", "timing.txt"):
                ready_facts.append(dict(pin, path=local))
        ready = observed["ready"]
        B.need(B.frame(ready["files"]) == B.frame(ready_facts)
               and list(B.png_structure(data["png"])) == ready["geometry"]["pixels"]
               and data["rendered.tsv"] == (state + "\tok\n" + B.footer(state)).encode(),
               "ordered original render differs from readiness")
        timing = B.lines(data["timing.txt"])
        B.need(len(timing) == 1 and re.fullmatch(r"render_seconds: [0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?", timing[0]),
               "invalid ordered original render timing")
        row, verdict = B.result_row(data["results.tsv"], state, "Tests/Snapshots/" + state + ".png" in config["references"])
        B.need(B.frame(observed["reference"]) == B.frame(B.comparison_reference(row, verdict))
               and ("mask" in roles) == (verdict == "CHANGED"), "ordered comparison reference differs")
        with B.directory(output / "diff") as diff:
            B.need(os.listdir(diff) == ([state + ".png"] if verdict == "CHANGED" else []),
                   "ordered comparison mask membership differs")
        if "mask" in roles:
            B.png_structure(data["mask"])

        captures = observed["captures"]
        reads = [receipt["actual"] for receipt in receipts if receipt["action"] == "capture-read"]
        B.need(type(captures) is list and len(captures) == len(reads) == 2, "ordered capture proofs are missing")
        for pin, receipt in B.strict_zip(captures, reads):
            self._pin(pin, Path(receipt["path"]))
            B.need(all(pin[key] == receipt[key] for key in ("device", "inode", "length"))
                   and all(pin[key] == ready_facts[0][key] for key in ("length", "sha256")),
                   "ordered capture binding differs from the original PNG")
        if d2_expected is not None:
            B.validate_ordered_d2_paths(reservation, receipts, captures)
            B.validate_ordered_d2(d2_expected, observed["d2"], captures, originals[0], ready)

    def _commit_record(self, permit, closure, entries):
        return {"version": 1, "headerSHA": self._header[1]["sha256"], "index": closure["index"],
                "permitSHA": permit[1]["sha256"], "closure": closure, "entries": entries}

    def accept(self, handle, closure):
        """Consume the active handle and acknowledge one durable group or its stop."""
        B = self._bench
        with self._operation():
            self._check_active()
            B.need(handle is not None and handle is self._handle, "missing or stale ordered dispatch handle")
            self._handle = None
            index = self._next
            closure_value = None
            try:
                closure_value = _value(closure)
                self._closure_fields(index, closure_value)
                if closure_value["status"] == 0:
                    prepared, entries = self._accept_evidence(closure_value)
            except (B.Invalid, B.Cancelled, OSError, ValueError, KeyError, IndexError, TypeError) as exc:
                self._record_stop(str(exc) or type(exc).__name__, closure_value)
                raise
            if closure_value["status"] != 0:
                self._record_stop(f"ordered group {index} stopped with status {closure_value['status']}", closure_value)
                return self._snapshot()

            stage = f"stage-{index}.json"
            target = f"commit-{index}.json"
            manifest = self._commit_record(self._permit, closure_value, entries)
            staged = self._write(stage, manifest, stage=True)
            try:
                prepared_again, entries_again = self._accept_evidence(closure_value)
                B.need(prepared_again == prepared and entries_again == entries,
                       "ordered originals changed before publication")
                self._verify_record(stage, staged)
                B.check_interruption()
                self._check_active()
            except (B.Invalid, B.Cancelled, OSError, ValueError, KeyError, IndexError, TypeError) as exc:
                self._record_stop(str(exc) or type(exc).__name__, closure_value)
                raise

            self._rename(self._fd, stage, target)
            self._sync_directory()
            final = (staged[0], dict(staged[1], path=str(self._path / target)))
            self._verify_record(target, final)
            B.check_interruption()
            self._check_active()
            self._committed(self._permit, final, prepared, entries)
            return self._snapshot()

    def _accept_evidence(self, closure):
        B = self._bench
        index = self._next
        pin = self._pending["originalFreeze"]
        self._verify_boundary()
        self._verify_record(f"permit-{index}.json", self._permit)
        prepared = self._prepared(index, pin, self._inputs())
        B.need(B.frame(self._permit_record(index, pin, prepared)) == self._permit[0],
               "ordered preparation changed after permission")
        return prepared, self._closure_entries(index, closure, prepared, pin,
                                               require_d2=not prepared["freeze"]["config"]["offline"])

    def _committed(self, permit, final, prepared, entries):
        self._records.append((permit, final))
        self._entries.extend(entries)
        self._identities.update(prepared["identities"])
        self._previous = final
        self._next += 1
        self._pending = None

    def stop(self, reason, evidence=None):
        """Revoke permission and retain the first terminal reason, including cancellation."""
        with self._operation():
            if self._terminal is None:
                self._record_stop(reason, evidence)
            return self._snapshot()

    def _record_stop(self, reason, evidence):
        self._handle = None
        B = self._bench
        B.need(type(reason) is str and bool(reason), "ordered stop requires a reason")
        self._terminal = {"reason": reason, "evidence": None}
        self._terminal["evidence"] = _value(evidence)
        self._verify_record("header.json", self._header)
        self._write("stop.json", self._stop_record())

    def _stop_record(self):
        return {"version": 1, "headerSHA": self._header[1]["sha256"], **self._terminal}

    def _recover(self, history):
        B = self._bench
        B.need(type(history) is list and len(history) <= self._end - self._next,
               "ordered recovery requires bounded independent history")
        inventories = self._inputs()
        names = set(os.listdir(self._fd))
        names.remove("header.json")
        records = {"header.json": self._header}
        if "stop.json" in names:
            stop = self._record("stop.json")
            value = B.parse(stop[0])
            B.fields(value, "version headerSHA reason evidence")
            B.need(type(value["reason"]) is str and value["reason"], "missing ordered stop reason")
            self._terminal = {key: value[key] for key in ("reason", "evidence")}
            B.need(stop[0] == B.frame(self._stop_record()), "ordered stop does not bind the session header")
            records["stop.json"] = stop
            names.remove("stop.json")

        for offset, row in enumerate(history, 1):
            B.fields(row, "index originalFreeze closure")
            index, pin, closure = row["index"], row["originalFreeze"], row["closure"]
            B.need(type(index) is int and index == self._next, "ordered recovery history has a gap or duplicate")
            permit_name = f"permit-{index}.json"
            commit_name = f"commit-{index}.json"
            stage_name = f"stage-{index}.json"
            if permit_name not in names:
                B.need(not names and offset == len(history) and closure is None,
                       "ordered recovery history extends beyond the untouched boundary")
                prepared = self._prepared(index, pin, inventories, untouched=True)
                self._identities.update(prepared["identities"])
                self._orphan = {"index": index, "originalFreeze": pin}
                break

            prepared = self._prepared(index, pin, inventories)
            permitted = self._permit_record(index, pin, prepared)
            permit = self._record(permit_name)
            B.need(permit[0] == B.frame(permitted), "ordered permit differs from independent preparation")
            records[permit_name] = permit
            names.remove(permit_name)

            if commit_name not in names:
                B.need(offset == len(history) and names <= {stage_name}, "unexpected records after an open ordered permit")
                if closure is not None:
                    self._closure_entries(index, closure, prepared, pin, require_d2=not self._config["offline"])
                if stage_name in names:
                    # A crash can leave a partial stage. It supplies no authority.
                    B.file_fact(self._path / stage_name, empty=True, private_mode=0o600)
                    names.remove(stage_name)
                self._pending = permitted
                break

            B.need(closure is not None, "missing independent successful closure for published group")
            entries = self._closure_entries(index, closure, prepared, pin, require_d2=not self._config["offline"])
            commit = self._record(commit_name)
            B.need(commit[0] == B.frame(self._commit_record(permit, closure, entries)),
                   "published ordered group differs from its independent evidence")
            records[commit_name] = commit
            names.remove(commit_name)
            self._committed(permit, commit, prepared, entries)

        B.need(not names, "unexpected or independently unpinned ordered recovery records")
        for name, record in records.items():
            self._sync_record(name, record)
        self._sync_directory()
        for name, record in records.items():
            self._verify_record(name, record)
