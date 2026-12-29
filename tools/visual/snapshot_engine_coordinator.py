"""Publish a separately authorized complete run at one no-replace boundary."""

import ctypes
import errno
import os
from pathlib import Path
import signal
import sys


B = sys.modules["snapshot_engine_bench"]
RENAME_EXCL = 0x00000004


class PublicationUnknown(Exception):
    pass


class Invocation:
    def __init__(self, intent):
        self.intent = intent
        self.run = None
        self.planned = ()
        self.stopped = False

    def reserve(self, run, items):
        B.need(self.run is None, "publication invocation already reserved")
        self.run = run
        self.planned = tuple(item["occurrence"] for item in items)

    def stop(self):
        self.stopped = True

    def authorize(self, freeze):
        B.need(self.intent == freeze["intent"] == "coordinator" and self.run == freeze["run"],
               "publication invocation differs from reserved coordinator")
        B.need(not self.stopped, "publication refused after irrevocable invocation stop")
        B.check_interruption()


def exclusive_rename(parent, source, target):
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    result = rename(parent, os.fsencode(source), parent, os.fsencode(target), RENAME_EXCL)
    if result != 0:
        reason = ctypes.get_errno()
        raise OSError(reason, os.strerror(reason), target)


def original(path, expected):
    data, actual = B.file_fact(path, empty=True)
    B.need(actual == expected, "publication original binding changed: " + str(path))
    return data


def validated(freeze, bindings, invocation):
    B.need(freeze["intent"] == "coordinator", "diagnostic conversion to publication refused")
    root = Path(freeze["root"])
    outer = Path(freeze["outer"])
    report = outer / "report"
    observation = Path(freeze["observation"])
    required = {
        "freeze": observation / "freeze.json", "seal": report / "raw-seal.json",
        "readers": report / "readers.json", "decision": report / "decision.json",
    }
    B.need(set(required) == set(bindings), "missing publication proof binding")
    raw = {key: original(path, bindings[key]) for key, path in required.items()}
    B.need(raw["freeze"] == B.frame(freeze), "publication scope differs from in-memory frozen execution")
    B.need(invocation is not None, "missing active publication invocation")
    invocation.authorize(freeze)
    seal = B.parse(raw["seal"])
    index = B.parse(raw["readers"])
    decision = B.parse(raw["decision"])
    B.need(seal["intent"] == decision["intent"] == "coordinator" and seal["run"] == decision["run"] == freeze["run"] and
           decision["context"] == freeze["context"] and decision["status"] == 0 and decision["committed"] == 0 and
           not seal["errors"] and not seal["collectionErrors"] and not decision["errors"] and
           decision["terminal"] == {"result": "complete", "first": None, "secondary": []}, "publication authorization incomplete")
    for expected in seal["files"] + freeze["originalInputs"] + [freeze["selection"], *freeze["config"]["pins"].values()]:
        original(expected["path"], expected)
    for expected in seal["directories"]:
        B.need(B.directory_fact(expected["path"]) == expected, "publication original directory changed: " + expected["path"])
    B.need(index["readers"] == decision["readers"] and all(report["intent"] == "coordinator" and report["exit"] == 0
                                                         for report in index["readers"]), "publication reader decision changed")
    expected_modes = ["verify"] if freeze["config"]["offline"] else ["verify", "liveCanary"]
    B.need([report["mode"] for report in index["readers"]] == expected_modes, "missing publication reader mode")
    for reader in index["readers"]:
        report_raw = original(reader["stdout"]["path"], reader["stdout"])
        original(reader["stderr"]["path"], reader["stderr"])
        report_value = B.parse(report_raw)
        B.need(report_value["status"] == 0 and report_value["committed"] == 0 and report_value["run"] == freeze["run"] and
               report_value["context"] == freeze["context"] and not report_value["errors"], "unclean publication reader")
    plan_data = B.read(root / "plan.json")
    plan = B.parse(plan_data)
    B.need(B.sha(plan_data) == freeze["planSHA"], "publication plan changed")
    planned_ids = [item["occurrence"] for item in plan["items"]]
    B.need(len(planned_ids) == len(set(planned_ids)) == 3 and tuple(planned_ids) == invocation.planned and
           decision["starts"] == decision["begins"] == decision["prefix"] == planned_ids
           and [s["occurrence"] for s in decision["dispositions"]] == planned_ids
           and all(s["disposition"] == "provisional" for s in decision["dispositions"]) and
           [e["item"]["occurrence"] for e in decision["events"] if e["event"] in ("start", "ready")] ==
           [item for occurrence in planned_ids for item in (occurrence, occurrence)],
           "publication has omitted, reordered or duplicate occurrence")
    comparisons = decision["comparisons"]
    B.need(len(comparisons) == 8 and all(pair["fileEqual"] is True and pair["rowEqual"] is True and
                                       pair["fileExit"] == pair["rowExit"] == 0 for pair in comparisons),
           "publication requires all eight independent double matches")
    sealed = {fact["path"]: fact for fact in seal["files"]}
    return plan, decision, comparisons[2:], sealed


def contents(freeze, plan, decision, pairs, sealed):
    launch = plan["launch"]
    workers = [p for p in decision["processes"] if p["launch"] == launch]
    B.need(len(workers) == 1 and workers[0]["helper"]["status"] == "0", "unclosed publication worker")
    pid = workers[0]["helper"]["pid"]
    originals = []
    for item in plan["items"]:
        number = item["ordinal"]
        occurrence = item["occurrence"]
        sides = [p for p in pairs if p["ordinal"] == number]
        B.need([p["side"] for p in sides] == ["A", "B"] and all(p["state"] == item["state"] for p in sides) and
               sides[0]["left"] == sides[1]["left"], "missing or contradictory independent side")
        left = sides[0]["left"]
        B.need(left["occurrence"] == occurrence and left["state"] == item["state"], "wrong published stage source")
        png = original(left["png"], sealed[left["png"]])
        row = original(left["row"], left["rowFact"])
        result_path = str(Path(left["out"]) / "results.tsv")
        results = original(result_path, sealed[result_path])
        wanted, verdict = B.result_row(results, item["state"], "Tests/Snapshots/" + item["state"] + ".png" in freeze["config"]["references"])
        B.need(row == wanted and verdict == left["verdict"], "source result row or reference verdict changed")
        for side in sides:
            control = side["right"]
            B.need(original(control["png"], sealed[control["png"]]) == png and
                   original(control["row"], control["rowFact"]) == row, "original comparison changed before publication")
        own_events = [event for event in decision["events"] if event["item"] is not None and
                      event["item"]["occurrence"] == occurrence]
        cleanup = [event["data"]["observations"] for event in own_events if event["event"] == "phase" and
                   event["data"]["hook"] == "cleanup"]
        B.need(len(cleanup) == 1 and cleanup[0]["survivors"] == cleanup[0]["retiredBodies"] == 0 and
               own_events[0]["event"] == "start" and own_events[-1]["event"] == "ready", "unbound release at publication")
        entry = {"key": {"run": freeze["run"], "launch": launch, "generation": plan["generation"],
                         "attempt": plan["attempt"], "ordinal": number, "occurrence": occurrence},
                 "slot": plan["slot"], "pid": pid, "state": item["state"], "theme": plan["theme"], "batch": plan["batch"],
                 "prefix": own_events[0]["item"]["prefix"], "planSHA": freeze["planSHA"], "context": freeze["context"],
                 "controls": [{"side": p["side"], "original": p["right"]["paths"]["png"], "row": p["right"]["rowFact"]} for p in sides],
                 "cleanup": cleanup[0], "sample": own_events[-1]["data"]["sample"], "referenceVerdict": verdict,
                 "png": {"path": occurrence + "/original.png", "length": len(png), "sha256": B.sha(png)},
                 "row": {"path": occurrence + "/result.tsv", "length": len(row), "sha256": B.sha(row)}}
        originals.append((entry, png, row))
    return originals


def check_prepared(preparation, manifest, originals):
    B.need(B.read(preparation / "manifest.json") == B.frame(manifest) and len(originals) == 3, "manifest readback differs")
    expected = {"manifest.json"}
    for entry, png, row in originals:
        ident = entry["key"]["occurrence"]
        expected.add(ident)
        folder = preparation / ident
        B.need(set(os.listdir(folder)) == {"original.png", "result.tsv"} and
               B.read(folder / "original.png") == png and B.read(folder / "result.tsv") == row,
               "prepared entry readback differs")
    B.need(set(os.listdir(preparation)) == expected, "extra or missing prepared result entries")


def write_original(path, data, freeze, hook):
    with B.directory(path.parent) as parent:
        fd = os.open(path.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=parent)
        primary = None
        try:
            count = hook("write-entry", freeze, (fd, data)) if hook is not None else None
            if count is None:
                count = os.write(fd, data)
            B.need(count == len(data), "short prepared original write")
            if hook is not None:
                hook("before-entry-close", freeze, fd)
        except BaseException as exc:
            primary = exc
            raise
        finally:
            try:
                os.close(fd)
            except OSError as exc:
                if primary is not None:
                    raise B.Invalid(str(primary) + "; prepared original close: " + str(exc)) from primary
                raise
    B.need(B.read(path) == data, "prepared original readback differs")


def publish(freeze, bindings, hook=None, invocation=None):
    B.need(freeze["intent"] == "coordinator", "diagnostic conversion to publication refused")
    B.need(freeze["config"]["offline"] or hook is None, "live publication cannot accept injected hooks")
    outer = Path(freeze["outer"])
    destination = outer / "result"
    B.need(not os.path.lexists(destination), "result path already exists")
    plan, decision, pairs, sealed = validated(freeze, bindings, invocation)
    originals = contents(freeze, plan, decision, pairs, sealed)
    preparation = B.private_dir(outer / ("prepare-" + B.ident()))
    manifest = {"version": 1, "intent": "coordinator", "run": freeze["run"], "context": freeze["context"],
                "proof": bindings["decision"], "entries": [entry for entry, _, _ in originals]}
    for entry, png, row in originals:
        folder = B.private_dir(preparation / entry["key"]["occurrence"])
        if hook is not None:
            hook("before-entry-write", freeze, folder)
        write_original(folder / "original.png", png, freeze, hook)
        write_original(folder / "result.tsv", row, freeze, hook)
    write_original(preparation / "manifest.json", B.frame(manifest), freeze, hook)
    check_prepared(preparation, manifest, originals)
    if hook is not None:
        hook("prepared", freeze, preparation)
    plan_again, decision_again, pairs_again, sealed_again = validated(freeze, bindings, invocation)
    B.need(contents(freeze, plan_again, decision_again, pairs_again, sealed_again) == originals,
           "publication sources changed before final authorization")
    check_prepared(preparation, manifest, originals)
    target_state = {"state": "complete", "path": str(destination), "committed": 3, "manifest": str(destination / "manifest.json")}
    blocked_signals = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
    published = False
    with B.directory(outer) as parent:
        staged = B.directory_fact(preparation)
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, blocked_signals)
        try:
            invocation.authorize(freeze)
            B.need(not signal.sigpending().intersection(blocked_signals), "cancelled before publication")
            try:
                exclusive_rename(parent, preparation.name, destination.name)
            except OSError as exc:
                if exc.errno in (errno.EEXIST, errno.ENOTEMPTY):
                    raise B.Invalid("result path already exists at publication boundary") from exc
                if os.path.lexists(destination) or not os.path.lexists(preparation):
                    raise PublicationUnknown("uncertain exclusive rename outcome: " + str(exc)) from exc
                raise
            published = True
        finally:
            try:
                signal.pthread_sigmask(signal.SIG_SETMASK, previous)
            except Exception as exc:
                if not published:
                    raise
                target_state["error"] = "interrupted after result publication: " + str(exc)
        try:
            final = B.directory_fact(destination)
            B.need((staged["device"], staged["inode"]) == (final["device"], final["inode"]),
                   "observable result differs from atomic rename")
            check_prepared(destination, manifest, originals)
        except (B.Invalid, OSError, ValueError) as exc:
            raise PublicationUnknown(str(exc)) from exc
    return target_state
